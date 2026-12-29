package cmd

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/spf13/cobra"

	"github.com/exfly/bmc/pkg/errors"
)

const (
	defaultDataRoot       = "/var/lib/bmc"
	statusRunning         = "running"
	statusExited          = "exited"
	statusAbsent          = "absent"
	statusStopped         = "stopped"
	stopCommand           = "stop"
	runtimePollInterval   = 20 * time.Millisecond
	runtimeConfirmTimeout = 5 * time.Second
	runtimeCommandTimeout = 15 * time.Second
	finishTimeout         = 10 * time.Second
	defaultStopTimeout    = 10
	privateFileMode       = 0600
)

type containerMetadata struct {
	Version  int    `json:"version"`
	ID       string `json:"id"`
	Status   string `json:"status"`
	ExitCode int    `json:"exitCode"`
}

func validContainerID(id string) bool {
	raw, err := hex.DecodeString(id)
	return err == nil && len(raw) == 16 && id == strings.ToLower(id)
}

func privateDirectory(path string) error {
	info, err := os.Lstat(path)
	if err != nil {
		return errors.Wrap(err)
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !info.IsDir() || info.Mode().Perm() != 0700 || !ok || int64(stat.Uid) != int64(os.Geteuid()) {
		return errors.Wrap(errors.Errorf("%s must be a private directory owned by the current user (0700)", path))
	}
	return nil
}

func lockFile(path string, nonblock bool) (*os.File, error) {
	fd, err := syscall.Open(path, syscall.O_CREAT|syscall.O_RDWR|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, privateFileMode)
	if err != nil {
		return nil, errors.Wrap(err)
	}
	file := os.NewFile(uintptr(fd), path)
	mode := syscall.LOCK_EX
	if nonblock {
		mode |= syscall.LOCK_NB
	}
	if err = syscall.Flock(fd, mode); err != nil {
		_ = file.Close()
		return nil, errors.Wrap(err)
	}
	return file, nil
}

func lockDataRoot(root string) (*os.File, error) {
	if !filepath.IsAbs(root) {
		return nil, errors.Wrap(errors.Errorf("--data-root must be absolute"))
	}
	if err := os.MkdirAll(root, 0700); err != nil {
		return nil, errors.Wrap(err)
	}
	if err := privateDirectory(root); err != nil {
		return nil, errors.Wrap(err)
	}
	return lockFile(filepath.Join(root, ".lock"), false)
}

func readMetadata(root, id string) (containerMetadata, error) {
	var metadata containerMetadata
	if !validContainerID(id) {
		return metadata, errors.Wrap(errors.Errorf("invalid container ID %q", id))
	}
	bundle := filepath.Join(root, id)
	if err := privateDirectory(bundle); err != nil {
		return metadata, errors.Wrap(err)
	}
	raw, err := os.ReadFile(filepath.Join(bundle, "metadata.json"))
	if err != nil {
		return metadata, errors.Wrap(err)
	}
	if err = json.Unmarshal(raw, &metadata); err != nil {
		return metadata, errors.Wrap(err)
	}
	if metadata.Version != 1 || metadata.ID != id ||
		(metadata.Status != statusRunning && metadata.Status != statusExited) {
		return metadata, errors.Wrap(errors.Errorf("invalid metadata for container %s", id))
	}
	return metadata, nil
}

func writeMetadata(bundle string, metadata containerMetadata) error {
	raw, err := json.Marshal(metadata)
	if err != nil {
		return errors.Wrap(err)
	}
	temp, err := os.CreateTemp(bundle, ".metadata-")
	if err != nil {
		return errors.Wrap(err)
	}
	defer os.Remove(temp.Name())
	_, err = temp.Write(raw)
	if err == nil {
		err = temp.Sync()
	}
	closeErr := temp.Close()
	if err != nil {
		return errors.Wrap(err)
	}
	if closeErr != nil {
		return errors.Wrap(closeErr)
	}
	return errors.Wrap(os.Rename(temp.Name(), filepath.Join(bundle, "metadata.json")))
}

func runnerActive(bundle string) (bool, error) {
	file, err := lockFile(filepath.Join(bundle, ".lease"), true)
	if errors.Is(err, syscall.EWOULDBLOCK) {
		return true, nil
	}
	if err != nil {
		return false, errors.Wrap(err)
	}
	return false, errors.Wrap(file.Close())
}

func trustedRuntime(deps runDependencies, dir string) (string, error) {
	extract := deps.runtime
	if extract == nil {
		extract = extractRuntime
	}
	bin, err := extract(dir)
	if err == nil && !filepath.IsAbs(bin) {
		err = errors.Wrap(errors.Errorf("runtime path must be absolute"))
	}
	return bin, errors.Wrap(err)
}

func runtimeCommand(ctx context.Context, bin, bundle string, args ...string) ([]byte, error) {
	// #nosec G204 -- bin 来自私有 bundle 内的嵌入 runc，参数通过 argv 传递，不使用 shell。
	command := exec.CommandContext(ctx, bin, append([]string{"--root", filepath.Join(bundle, "state")}, args...)...)
	output, err := command.CombinedOutput()
	if err != nil {
		return output, errors.Wrap(errors.Errorf("runc %s: %w: %s", args[0], err, strings.TrimSpace(string(output))))
	}
	return output, nil
}

// 空状态目录只在 runc 明确报告不存在时视为已删除，其他错误保留 bundle。
func containerState(ctx context.Context, bin, bundle string) (string, error) {
	stateDir := filepath.Join(bundle, "state")
	if info, err := os.Lstat(stateDir); err == nil && !info.IsDir() {
		return "", errors.Wrap(errors.Errorf("invalid runtime state directory"))
	}
	raw, err := runtimeCommand(ctx, bin, bundle, "state", filepath.Base(bundle))
	if err != nil {
		var status *exec.ExitError
		_, statErr := os.Lstat(filepath.Join(stateDir, filepath.Base(bundle)))
		if errors.As(err, &status) && status.ExitCode() == 1 && os.IsNotExist(statErr) &&
			strings.Contains(string(raw), "does not exist") {
			return statusAbsent, nil
		}
		return "", errors.Wrap(err)
	}
	var state struct {
		ID     string `json:"id"`
		Status string `json:"status"`
	}
	if err = json.Unmarshal(raw, &state); err != nil {
		return "", errors.Wrap(errors.Errorf("invalid runc state: %w", err))
	}
	if state.ID != filepath.Base(bundle) {
		return "", errors.Wrap(errors.Errorf("runc state ID mismatch"))
	}
	switch state.Status {
	case statusRunning, "created", "paused", statusStopped:
		return state.Status, nil
	}
	return "", errors.Wrap(errors.Errorf("unknown runc status %q", state.Status))
}

func waitStopped(ctx context.Context, bin, bundle string, timeout time.Duration) (bool, error) {
	deadline := time.Now().Add(timeout)
	for {
		state, err := containerState(ctx, bin, bundle)
		if err != nil {
			return false, errors.Wrap(err)
		}
		if state == statusStopped || state == statusAbsent {
			return true, nil
		}
		if !time.Now().Before(deadline) {
			return false, nil
		}
		select {
		case <-ctx.Done():
			return false, errors.Wrap(ctx.Err())
		case <-time.After(runtimePollInterval):
		}
	}
}

func signalContainer(ctx context.Context, bin, bundle, signal string) error {
	if _, err := runtimeCommand(ctx, bin, bundle, "kill", filepath.Base(bundle), signal); err != nil {
		if stopped, stateErr := waitStopped(ctx, bin, bundle, 0); stateErr != nil || !stopped {
			return errors.Wrap(err)
		}
	}
	return nil
}

func stopContainer(ctx context.Context, bin, bundle string, timeout time.Duration) error {
	stopped, err := waitContainerStarted(ctx, bin, bundle)
	if err != nil || stopped {
		return errors.Wrap(err)
	}
	if errInner := signalContainer(ctx, bin, bundle, "TERM"); errInner != nil {
		return errInner
	}
	stopped, err = waitStopped(ctx, bin, bundle, timeout)
	if err != nil || stopped {
		return errors.Wrap(err)
	}
	if err = signalContainer(ctx, bin, bundle, "KILL"); err != nil {
		return errors.Wrap(err)
	}
	stopped, err = waitStopped(ctx, bin, bundle, runtimeConfirmTimeout)
	if err != nil {
		return errors.Wrap(err)
	}
	if !stopped {
		return errors.Wrap(errors.Errorf("runtime did not confirm container stopped"))
	}
	return nil
}

func removeContainer(ctx context.Context, bin, bundle string) error {
	active, err := runnerActive(bundle)
	if err != nil {
		return errors.Wrap(err)
	}
	if active {
		return errors.Wrap(errors.Errorf("container is active"))
	}
	state, err := containerState(ctx, bin, bundle)
	if err != nil {
		return errors.Wrap(err)
	}
	if state != statusStopped && state != statusAbsent {
		return errors.Wrap(errors.Errorf("container is active"))
	}
	if state != statusAbsent {
		if _, err = runtimeCommand(ctx, bin, bundle, "delete", filepath.Base(bundle)); err != nil {
			return errors.Wrap(err)
		}
		state, err = containerState(ctx, bin, bundle)
		if err != nil {
			return errors.Wrap(err)
		}
		if state != statusAbsent {
			return errors.Wrap(errors.Errorf("runtime did not confirm container deleted"))
		}
	}
	return errors.Wrap(os.RemoveAll(bundle))
}

func newLifecycleCommand(name string, deps runDependencies) *cobra.Command {
	var root string
	var all, quiet bool
	var timeout int
	command := &cobra.Command{Use: name, SilenceUsage: true, Args: cobra.MinimumNArgs(1)}
	if name == "ps" {
		command.Args = cobra.NoArgs
	}
	command.Flags().StringVar(&root, "data-root", defaultDataRoot, "Private container data directory")
	if name == "ps" {
		command.Flags().BoolVarP(&all, "all", "a", false, "Include exited containers")
		command.Flags().BoolVarP(&quiet, "quiet", "q", false, "Only print IDs")
	}
	if name == stopCommand {
		command.Flags().IntVarP(&timeout, "time", "t", defaultStopTimeout, "Seconds before sending KILL")
	}
	command.RunE = func(cmd *cobra.Command, args []string) error {
		if timeout < 0 {
			return errors.Wrap(errors.Errorf("stop timeout must be non-negative"))
		}
		lock, err := lockDataRoot(root)
		if err != nil {
			return errors.Wrap(err)
		}
		defer lock.Close()
		temp, err := os.MkdirTemp(root, ".runtime-")
		if err != nil {
			return errors.Wrap(err)
		}
		defer os.RemoveAll(temp)
		bin, err := trustedRuntime(deps, temp)
		if err != nil {
			return errors.Wrap(err)
		}
		if name == "ps" {
			return listContainers(cmd, root, bin, all, quiet)
		}
		for _, id := range args {
			if err = executeLifecycle(cmd, root, bin, name, id, timeout); err != nil {
				return errors.Wrap(err)
			}
		}
		return nil
	}
	return command
}

func newContainer(root string) (string, *os.File, error) {
	var random [16]byte
	if _, err := rand.Read(random[:]); err != nil {
		return "", nil, errors.Wrap(err)
	}
	bundle := filepath.Join(root, hex.EncodeToString(random[:]))
	if err := os.Mkdir(bundle, 0700); err != nil {
		return "", nil, errors.Wrap(err)
	}
	lease, err := lockFile(filepath.Join(bundle, ".lease"), false)
	if err != nil {
		return bundle, nil, errors.Wrap(err)
	}
	return bundle, lease, nil
}

func finishContainer(root, bundle, bin string, autoRemove bool, runErr error) error {
	lock, err := lockDataRoot(root)
	if err != nil {
		return errors.Wrap(err)
	}
	defer lock.Close()
	metadata, err := readMetadata(root, filepath.Base(bundle))
	if errors.Is(err, os.ErrNotExist) {
		return errors.Wrap(runErr)
	} // 并发 rm 已完成。
	if err != nil {
		return errors.Wrap(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), finishTimeout)
	defer cancel()
	state, err := containerState(ctx, bin, bundle)
	if err != nil {
		return errors.Wrap(err)
	}
	if state != statusAbsent && state != statusStopped {
		if err = signalContainer(ctx, bin, bundle, "KILL"); err != nil {
			return errors.Wrap(err)
		}
		stopped, errInner := waitStopped(ctx, bin, bundle, runtimeConfirmTimeout)
		if errInner != nil {
			return errInner
		}
		if !stopped {
			return errors.Wrap(errors.Errorf("runtime did not confirm container stopped"))
		}
	}
	metadata.Status = statusExited
	metadata.ExitCode = exitCode(runErr)
	if err = writeMetadata(bundle, metadata); err != nil {
		return errors.Wrap(err)
	}
	if autoRemove {
		if err = removeContainer(ctx, bin, bundle); err != nil {
			return errors.Wrap(err)
		}
	}
	return errors.Wrap(runErr)
}

func listContainers(cmd *cobra.Command, root, bin string, all, quiet bool) error {
	ctx, cancel := context.WithTimeout(cmd.Context(), runtimeCommandTimeout)
	defer cancel()
	entries, err := os.ReadDir(root)
	if err != nil {
		return errors.Wrap(err)
	}
	if !quiet {
		fmt.Fprintln(cmd.OutOrStdout(), "CONTAINER ID\tSTATUS")
	}
	for _, entry := range entries {
		if !validContainerID(entry.Name()) {
			continue
		}
		if errInner := printContainer(ctx, cmd, root, bin, entry.Name(), all, quiet); errInner != nil {
			return errInner
		}
	}
	return nil
}

func printContainer(ctx context.Context, cmd *cobra.Command, root, bin, id string, all, quiet bool) error {
	metadata, err := readMetadata(root, id)
	if err != nil {
		return errors.Wrap(err)
	}
	bundle := filepath.Join(root, metadata.ID)
	active, err := runnerActive(bundle)
	if err != nil {
		return errors.Wrap(err)
	}
	if info, statErr := os.Lstat(filepath.Join(bundle, "state")); statErr == nil && !info.IsDir() {
		return errors.Wrap(errors.Errorf("invalid runtime state directory"))
	}
	state := statusRunning
	// 活跃租约和 running metadata 已发布，但 runc 尚未写入 state.json 时只展示运行中。
	_, stateErr := os.Lstat(filepath.Join(bundle, "state", id, "state.json"))
	if !active || metadata.Status != statusRunning || !os.IsNotExist(stateErr) {
		state, err = containerState(ctx, bin, bundle)
		if err != nil {
			return errors.Wrap(err)
		}
	}
	status := statusExited
	if active || (state != statusAbsent && state != statusStopped) {
		status = statusRunning
	}
	if !all && status == statusExited {
		return nil
	}
	if quiet {
		fmt.Fprintln(cmd.OutOrStdout(), metadata.ID)
	} else {
		fmt.Fprintf(cmd.OutOrStdout(), "%s\t%s\n", metadata.ID, status)
	}
	return nil
}

func waitContainerStarted(ctx context.Context, bin, bundle string) (bool, error) {
	// run 发布 metadata 后才启动 runc；启动窗口内等状态出现，不向裸 PID 发信号。
	deadline := time.Now().Add(runtimeConfirmTimeout)
	for {
		state, err := containerState(ctx, bin, bundle)
		if err != nil {
			return false, errors.Wrap(err)
		}
		active, err := runnerActive(bundle)
		if err != nil {
			return false, errors.Wrap(err)
		}
		if state != statusAbsent || !active {
			if state == statusAbsent || state == statusStopped {
				return true, nil
			}
			break
		}
		if time.Now().After(deadline) {
			return false, errors.Wrap(errors.Errorf("container is still starting; retry stop"))
		}
		select {
		case <-ctx.Done():
			return false, errors.Wrap(ctx.Err())
		case <-time.After(runtimePollInterval):
		}
	}
	return false, nil
}

func executeLifecycle(cmd *cobra.Command, root, bin, name, id string, timeout int) error {
	if _, err := readMetadata(root, id); err != nil {
		return errors.Wrap(errors.Errorf("container %s: %w", id, err))
	}
	bundle := filepath.Join(root, id)
	ctx, cancel := context.WithTimeout(cmd.Context(), time.Duration(timeout)*time.Second+runtimeCommandTimeout)
	var err error
	if name == stopCommand {
		err = stopContainer(ctx, bin, bundle, time.Duration(timeout)*time.Second)
	} else {
		err = removeContainer(ctx, bin, bundle)
	}
	cancel()
	if err != nil {
		return errors.Wrap(errors.Errorf("container %s: %w", id, err))
	}
	fmt.Fprintln(cmd.OutOrStdout(), id)
	return nil
}

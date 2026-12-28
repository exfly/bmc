package cmd

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/samber/oops"
	"github.com/spf13/cobra"
)

const defaultDataRoot = "/var/lib/bmc"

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
		return err
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !info.IsDir() || info.Mode().Perm() != 0700 || !ok || stat.Uid != uint32(os.Geteuid()) {
		return oops.Errorf("%s must be a private directory owned by the current user (0700)", path)
	}
	return nil
}

func lockFile(path string, nonblock bool) (*os.File, error) {
	fd, err := syscall.Open(path, syscall.O_CREAT|syscall.O_RDWR|syscall.O_NOFOLLOW|syscall.O_CLOEXEC, 0600)
	if err != nil {
		return nil, err
	}
	file := os.NewFile(uintptr(fd), path)
	mode := syscall.LOCK_EX
	if nonblock {
		mode |= syscall.LOCK_NB
	}
	if err = syscall.Flock(fd, mode); err != nil {
		file.Close()
		return nil, err
	}
	return file, nil
}

func lockDataRoot(root string) (*os.File, error) {
	if !filepath.IsAbs(root) {
		return nil, oops.Errorf("--data-root must be absolute")
	}
	if err := os.MkdirAll(root, 0700); err != nil {
		return nil, err
	}
	if err := privateDirectory(root); err != nil {
		return nil, err
	}
	return lockFile(filepath.Join(root, ".lock"), false)
}

func readMetadata(root, id string) (containerMetadata, error) {
	var metadata containerMetadata
	if !validContainerID(id) {
		return metadata, oops.Errorf("invalid container ID %q", id)
	}
	bundle := filepath.Join(root, id)
	if err := privateDirectory(bundle); err != nil {
		return metadata, err
	}
	raw, err := os.ReadFile(filepath.Join(bundle, "metadata.json"))
	if err != nil {
		return metadata, err
	}
	if err = json.Unmarshal(raw, &metadata); err != nil {
		return metadata, err
	}
	if metadata.Version != 1 || metadata.ID != id || (metadata.Status != "running" && metadata.Status != "exited") {
		return metadata, oops.Errorf("invalid metadata for container %s", id)
	}
	return metadata, nil
}

func writeMetadata(bundle string, metadata containerMetadata) error {
	raw, err := json.Marshal(metadata)
	if err != nil {
		return err
	}
	temp, err := os.CreateTemp(bundle, ".metadata-")
	if err != nil {
		return err
	}
	defer os.Remove(temp.Name())
	_, err = temp.Write(raw)
	if err == nil {
		err = temp.Sync()
	}
	closeErr := temp.Close()
	if err != nil {
		return err
	}
	if closeErr != nil {
		return closeErr
	}
	return os.Rename(temp.Name(), filepath.Join(bundle, "metadata.json"))
}

func runnerActive(bundle string) (bool, error) {
	file, err := lockFile(filepath.Join(bundle, ".lease"), true)
	if errors.Is(err, syscall.EWOULDBLOCK) {
		return true, nil
	}
	if err != nil {
		return false, err
	}
	return false, file.Close()
}

func trustedRuntime(deps runDependencies, dir string) (string, error) {
	extract := deps.runtime
	if extract == nil {
		extract = extractRuntime
	}
	bin, err := extract(dir)
	if err == nil && !filepath.IsAbs(bin) {
		err = oops.Errorf("runtime path must be absolute")
	}
	return bin, err
}

func runtimeCommand(ctx context.Context, bin, bundle string, args ...string) ([]byte, error) {
	command := exec.CommandContext(ctx, bin, append([]string{"--root", filepath.Join(bundle, "state")}, args...)...)
	output, err := command.CombinedOutput()
	if err != nil {
		return output, oops.Errorf("runc %s: %w: %s", args[0], err, strings.TrimSpace(string(output)))
	}
	return output, nil
}

// 空状态目录只在 runc 明确报告不存在时视为已删除，其他错误保留 bundle。
func containerState(ctx context.Context, bin, bundle string) (string, error) {
	stateDir := filepath.Join(bundle, "state")
	if info, err := os.Lstat(stateDir); err == nil && !info.IsDir() {
		return "", oops.Errorf("invalid runtime state directory")
	}
	raw, err := runtimeCommand(ctx, bin, bundle, "state", filepath.Base(bundle))
	if err != nil {
		var status *exec.ExitError
		_, statErr := os.Lstat(filepath.Join(stateDir, filepath.Base(bundle)))
		if errors.As(err, &status) && status.ExitCode() == 1 && os.IsNotExist(statErr) && strings.Contains(string(raw), "does not exist") {
			return "absent", nil
		}
		return "", err
	}
	var state struct {
		ID     string `json:"id"`
		Status string `json:"status"`
	}
	if err = json.Unmarshal(raw, &state); err != nil {
		return "", oops.Errorf("invalid runc state: %w", err)
	}
	if state.ID != filepath.Base(bundle) {
		return "", oops.Errorf("runc state ID mismatch")
	}
	switch state.Status {
	case "running", "created", "paused", "stopped":
		return state.Status, nil
	}
	return "", oops.Errorf("unknown runc status %q", state.Status)
}

func waitStopped(ctx context.Context, bin, bundle string, timeout time.Duration) (bool, error) {
	deadline := time.Now().Add(timeout)
	for {
		state, err := containerState(ctx, bin, bundle)
		if err != nil {
			return false, err
		}
		if state == "stopped" || state == "absent" {
			return true, nil
		}
		if !time.Now().Before(deadline) {
			return false, nil
		}
		select {
		case <-ctx.Done():
			return false, ctx.Err()
		case <-time.After(20 * time.Millisecond):
		}
	}
}

func signalContainer(ctx context.Context, bin, bundle, signal string) error {
	if _, err := runtimeCommand(ctx, bin, bundle, "kill", filepath.Base(bundle), signal); err != nil {
		if stopped, stateErr := waitStopped(ctx, bin, bundle, 0); stateErr != nil || !stopped {
			return err
		}
	}
	return nil
}

func stopContainer(ctx context.Context, bin, bundle string, timeout time.Duration) error {
	// run 发布 metadata 后才启动 runc；启动窗口内等状态出现，不向裸 PID 发信号。
	deadline := time.Now().Add(5 * time.Second)
	for {
		state, err := containerState(ctx, bin, bundle)
		if err != nil {
			return err
		}
		active, err := runnerActive(bundle)
		if err != nil {
			return err
		}
		if state != "absent" || !active {
			if state == "absent" || state == "stopped" {
				return nil
			}
			break
		}
		if time.Now().After(deadline) {
			return oops.Errorf("container is still starting; retry stop")
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(20 * time.Millisecond):
		}
	}
	if err := signalContainer(ctx, bin, bundle, "TERM"); err != nil {
		return err
	}
	stopped, err := waitStopped(ctx, bin, bundle, timeout)
	if err != nil || stopped {
		return err
	}
	if err = signalContainer(ctx, bin, bundle, "KILL"); err != nil {
		return err
	}
	stopped, err = waitStopped(ctx, bin, bundle, 5*time.Second)
	if err != nil {
		return err
	}
	if !stopped {
		return oops.Errorf("runtime did not confirm container stopped")
	}
	return nil
}

func removeContainer(ctx context.Context, bin, bundle string) error {
	active, err := runnerActive(bundle)
	if err != nil {
		return err
	}
	if active {
		return oops.Errorf("container is active")
	}
	state, err := containerState(ctx, bin, bundle)
	if err != nil {
		return err
	}
	if state != "stopped" && state != "absent" {
		return oops.Errorf("container is active")
	}
	if state != "absent" {
		if _, err = runtimeCommand(ctx, bin, bundle, "delete", filepath.Base(bundle)); err != nil {
			return err
		}
		state, err = containerState(ctx, bin, bundle)
		if err != nil {
			return err
		}
		if state != "absent" {
			return oops.Errorf("runtime did not confirm container deleted")
		}
	}
	return os.RemoveAll(bundle)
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
	if name == "stop" {
		command.Flags().IntVarP(&timeout, "time", "t", 10, "Seconds before sending KILL")
	}
	command.RunE = func(cmd *cobra.Command, args []string) error {
		if timeout < 0 {
			return oops.Errorf("stop timeout must be non-negative")
		}
		lock, err := lockDataRoot(root)
		if err != nil {
			return err
		}
		defer lock.Close()
		temp, err := os.MkdirTemp(root, ".runtime-")
		if err != nil {
			return err
		}
		defer os.RemoveAll(temp)
		bin, err := trustedRuntime(deps, temp)
		if err != nil {
			return err
		}
		if name == "ps" {
			ctx, cancel := context.WithTimeout(cmd.Context(), 15*time.Second)
			defer cancel()
			entries, err := os.ReadDir(root)
			if err != nil {
				return err
			}
			if !quiet {
				fmt.Fprintln(cmd.OutOrStdout(), "CONTAINER ID\tSTATUS")
			}
			for _, entry := range entries {
				if !validContainerID(entry.Name()) {
					continue
				}
				metadata, err := readMetadata(root, entry.Name())
				if err != nil {
					return err
				}
				bundle := filepath.Join(root, metadata.ID)
				active, err := runnerActive(bundle)
				if err != nil {
					return err
				}
				state, err := containerState(ctx, bin, bundle)
				if err != nil {
					return err
				}
				status := "exited"
				if active || (state != "absent" && state != "stopped") {
					status = "running"
				}
				if !all && status == "exited" {
					continue
				}
				if quiet {
					fmt.Fprintln(cmd.OutOrStdout(), metadata.ID)
				} else {
					fmt.Fprintf(cmd.OutOrStdout(), "%s\t%s\n", metadata.ID, status)
				}
			}
			return nil
		}
		for _, id := range args {
			if _, err := readMetadata(root, id); err != nil {
				return oops.Errorf("container %s: %w", id, err)
			}
			bundle := filepath.Join(root, id)
			ctx, cancel := context.WithTimeout(cmd.Context(), time.Duration(timeout)*time.Second+15*time.Second)
			if name == "stop" {
				err = stopContainer(ctx, bin, bundle, time.Duration(timeout)*time.Second)
			} else {
				err = removeContainer(ctx, bin, bundle)
			}
			cancel()
			if err != nil {
				return oops.Errorf("container %s: %w", id, err)
			}
			fmt.Fprintln(cmd.OutOrStdout(), id)
		}
		return nil
	}
	return command
}

func newContainer(root string) (string, *os.File, error) {
	var random [16]byte
	if _, err := rand.Read(random[:]); err != nil {
		return "", nil, err
	}
	bundle := filepath.Join(root, hex.EncodeToString(random[:]))
	if err := os.Mkdir(bundle, 0700); err != nil {
		return "", nil, err
	}
	lease, err := lockFile(filepath.Join(bundle, ".lease"), false)
	if err != nil {
		return bundle, nil, err
	}
	return bundle, lease, nil
}

func finishContainer(root, bundle, bin string, autoRemove bool, runErr error) error {
	lock, err := lockDataRoot(root)
	if err != nil {
		return err
	}
	defer lock.Close()
	metadata, err := readMetadata(root, filepath.Base(bundle))
	if os.IsNotExist(err) {
		return runErr
	} // 并发 rm 已完成。
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	state, err := containerState(ctx, bin, bundle)
	if err != nil {
		return err
	}
	if state != "absent" && state != "stopped" {
		if err = signalContainer(ctx, bin, bundle, "KILL"); err != nil {
			return err
		}
		stopped, err := waitStopped(ctx, bin, bundle, 5*time.Second)
		if err != nil {
			return err
		}
		if !stopped {
			return oops.Errorf("runtime did not confirm container stopped")
		}
	}
	metadata.Status = "exited"
	metadata.ExitCode = exitCode(runErr)
	if err = writeMetadata(bundle, metadata); err != nil {
		return err
	}
	if autoRemove {
		if err = removeContainer(ctx, bin, bundle); err != nil {
			return err
		}
	}
	return runErr
}

func init() {
	for _, name := range []string{"ps", "stop", "rm"} {
		rootCmd.AddCommand(newLifecycleCommand(name, runDependencies{}))
	}
}

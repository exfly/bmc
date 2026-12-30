package cmd

import (
	"io/fs"
	"os"
	"path/filepath"
	"runtime"
	"syscall"

	"github.com/spf13/cobra"

	"github.com/exfly/bmc/pkg/errors"

	"github.com/exfly/bmc"
)

type runOptions struct {
	network, entrypoint, workdir, user string
	env, envFiles, mounts, volumes     []string
	interactive, terminal, readonly    bool
	entrypointSet                      bool
}

// 测试显式注入运行时；生产始终使用私有目录内的嵌入文件。
type runDependencies struct {
	platform string
	runtime  func(bundle string) (string, error)
}

func newRunCommand(deps runDependencies) *cobra.Command {
	options := runOptions{}
	var dataRoot string
	var autoRemove bool
	command := &cobra.Command{
		Use:          "run [OPTIONS] IMAGE.tar [COMMAND] [ARG...]",
		Short:        "Run a single Docker save image without dockerd (Linux only)",
		SilenceUsage: true,
		Args:         cobra.MinimumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			return executeRun(cmd, args, deps, options, dataRoot, autoRemove)
		},
	}
	flags := command.Flags()
	flags.StringVar(&dataRoot, "data-root", defaultDataRoot, "Private container data directory")
	flags.BoolVar(&autoRemove, "rm", false, "Remove container after exit")
	flags.SetInterspersed(false)
	flags.StringVar(&options.network, "network", "host", "Network mode (host only; no network isolation)")
	flags.StringVar(&options.entrypoint, "entrypoint", "", "Replace image entrypoint (empty clears it)")
	flags.StringVarP(&options.workdir, "workdir", "w", "", "Absolute working directory")
	flags.StringVarP(&options.user, "user", "u", "", "User or UID, optionally :group or :GID")
	flags.StringArrayVarP(&options.env, "env", "e", nil, "Set environment variable or inherit host value")
	flags.StringArrayVar(&options.envFiles, "env-file", nil, "Read environment variables from file")
	flags.StringArrayVar(&options.mounts, "mount", nil, "Bind mount: type=bind,src=/host,dst=/container[,readonly]")
	flags.StringArrayVarP(&options.volumes, "volume", "v", nil, "Bind mount: /host:/container[:ro|rw]")
	flags.BoolVarP(&options.interactive, "interactive", "i", false, "Keep stdin open")
	flags.BoolVarP(&options.terminal, "tty", "t", false, "Allocate a terminal")
	flags.BoolVar(&options.readonly, "read-only", false, "Mount root filesystem read-only")
	command.SetFlagErrorFunc(func(_ *cobra.Command, err error) error {
		return errors.Wrap(errors.Errorf(
			"%w; use bmc run [OPTIONS] IMAGE.tar [COMMAND] [ARG...]; legacy --from/-f, --to, --cmd, --build-rootfs and --terminal were removed; -t now means --tty",
			err,
		))
	})
	return command
}

func extractRuntime(bundle string) (string, error) {
	return extractRuntimeData(bundle, bmc.BinDataFs)
}

func extractRuntimeData(bundle string, data fs.ReadFileFS) (string, error) {
	raw, err := data.ReadFile("bin/runc")
	if err != nil {
		return "", errors.Wrap(errors.Errorf("read embedded runtime: %w", err))
	}
	filename := filepath.Join(bundle, "runc")
	// #nosec G306 -- 嵌入 runc 需要执行权限，仅允许当前用户读写和执行。
	err = os.WriteFile(filename, raw, 0700)
	return filename, errors.Wrap(err)
}

func CopyFile(dest, src string) error {
	raw, err := os.ReadFile(src)
	if err != nil {
		return errors.Wrap(err)
	}
	// #nosec G306 G703 -- 调用者负责选择可信路径；保留 CopyFile 的 0644 权限，不应用于保存私密数据。
	return errors.Wrap(os.WriteFile(dest, raw, 0644))
}

func executeRun(
	cmd *cobra.Command,
	args []string,
	deps runDependencies,
	options runOptions,
	dataRoot string,
	autoRemove bool,
) error {
	platform := deps.platform
	if platform == "" {
		platform = runtime.GOOS
	}
	if platform != "linux" {
		return errors.Wrap(errors.Errorf("bmc run requires Linux"))
	}
	if options.network != "host" {
		return errors.Wrap(errors.Errorf(
			"unsupported network mode %q: only host is supported (default)", options.network,
		))
	}
	if options.terminal && options.interactive && !stdinIsTerminal() {
		return errors.Wrap(errors.Errorf("--tty requires a terminal on stdin"))
	}
	options.entrypointSet = cmd.Flags().Changed("entrypoint")
	lock, err := lockDataRoot(dataRoot)
	if err != nil {
		return errors.Wrap(err)
	}
	defer lock.Close()
	bundle, lease, err := newContainer(dataRoot)
	if err != nil {
		return errors.Wrap(errors.Errorf("create private bundle: %w", err))
	}
	defer lease.Close()
	prepared := false
	defer func() {
		if !prepared {
			_ = os.RemoveAll(bundle)
		}
	}()
	image, err := loadImage(cmd.Context(), args[0], bundle)
	if err != nil {
		return errors.Wrap(err)
	}
	if err = writeSpec(bundle, image, options, args[1:]); err != nil {
		return errors.Wrap(err)
	}
	bin, err := trustedRuntime(deps, bundle)
	if err != nil {
		return errors.Wrap(err)
	}
	if err = writeMetadata(
		bundle,
		containerMetadata{Version: 1, ID: filepath.Base(bundle), Status: statusRunning},
	); err != nil {
		return errors.Wrap(err)
	}
	prepared = true
	_ = lock.Close()
	runErr := runRuntime(
		cmd.Context(),
		bundle,
		bin,
		options.interactive,
		options.terminal,
		cmd.OutOrStdout(),
		cmd.ErrOrStderr(),
		cmd.InOrStdin(),
		lease,
	)
	// Wait 已返回；显式解锁，避免并发 fork 尚未 exec 的副本延长租约。
	if err = syscall.Flock(int(lease.Fd()), syscall.LOCK_UN); err != nil {
		return errors.Wrap(errors.Join(runErr, err))
	}
	_ = lease.Close()
	return finishContainer(dataRoot, bundle, bin, autoRemove, runErr)
}

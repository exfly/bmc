package cmd

import (
	"fmt"
	"os"
	"os/exec"
	"syscall"

	"github.com/exfly/bmc/pkg/errors"
)

const (
	commandNotFoundExitCode      = 127
	commandNotExecutableExitCode = 126
)

// 在挂载和用户切换完成后执行，保留内核 errno，不解析运行时错误文本。
func execContainer(args []string) int {
	if len(args) == 0 {
		printError(os.Stderr, errors.Wrap(errors.New("no container command specified")))
		return commandNotFoundExitCode
	}
	executable, err := exec.LookPath(args[0])
	if err == nil || errors.Is(err, exec.ErrDot) {
		// 容器命令由用户指定；挂载和用户切换后必须保留任意命令执行。
		err = syscall.Exec(executable, args, os.Environ()) //nolint:gosec // G702: 容器启动器按用户要求执行任意容器命令。
	}
	printError(os.Stderr, errors.Wrap(fmt.Errorf("exec %q: %w", args[0], err)))
	if errors.Is(err, exec.ErrNotFound) || errors.Is(err, os.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) {
		return commandNotFoundExitCode
	}
	return commandNotExecutableExitCode
}

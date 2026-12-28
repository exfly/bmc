package cmd

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"syscall"
)

// 在挂载和用户切换完成后执行，保留内核 errno，不解析运行时错误文本。
func execContainer(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "no container command specified")
		return 127
	}
	executable, err := exec.LookPath(args[0])
	if err == nil || errors.Is(err, exec.ErrDot) {
		err = syscall.Exec(executable, args, os.Environ())
	}
	fmt.Fprintf(os.Stderr, "exec %q: %v\n", args[0], err)
	if errors.Is(err, exec.ErrNotFound) || errors.Is(err, os.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) {
		return 127
	}
	return 126
}

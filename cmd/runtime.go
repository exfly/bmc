package cmd

import (
	"context"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"syscall"

	"github.com/creack/pty"
	"golang.org/x/term"

	"github.com/exfly/bmc/pkg/errors"
)

const (
	runtimeFailureExitCode = 125
	signalExitOffset       = 128
	runtimeSignalBuffer    = 16
)

type exitStatusError struct{ code int }

func (status *exitStatusError) Error() string {
	return fmt.Sprintf("container exited with status %d", status.code)
}
func exitCode(err error) int {
	if err == nil {
		return 0
	}
	var status *exitStatusError
	if errors.As(err, &status) {
		return status.code
	}
	return runtimeFailureExitCode
}
func stdinIsTerminal() bool { return term.IsTerminal(int(os.Stdin.Fd())) }

func runRuntime(
	ctx context.Context,
	bundle, bin string,
	interactive, terminal bool,
	stdout, stderr io.Writer,
	stdin io.Reader,
	lease ...*os.File,
) error {
	if err := ctx.Err(); err != nil {
		return errors.Wrap(err)
	}
	state := filepath.Join(bundle, "state")
	id := filepath.Base(bundle)
	pidFile := filepath.Join(bundle, "init.pid")
	// #nosec G702 -- bin 来自私有 bundle 内的嵌入 runc，参数通过 argv 传递，不使用 shell。
	command := exec.CommandContext(ctx, bin, "--root", state, "run", "--bundle", bundle, "--pid-file", pidFile, id)
	command.Dir = bundle
	// 只让前台 runc 继承租约，BMC 意外退出时也不能提前删除启动中的 bundle。
	command.ExtraFiles = lease
	// 终端信号只由 BMC 接收并转发；独立会话仍可读取继承的终端文件。
	command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	command.Stdout = stdout
	command.Stderr = stderr
	if interactive {
		command.Stdin = stdin
	}
	inputConsole, hostConsole, cleanup, err := configureRuntimeConsole(command, interactive, terminal)
	if err != nil {
		return errors.Wrap(err)
	}
	defer cleanup()
	signals := make(chan os.Signal, runtimeSignalBuffer)
	signal.Notify(
		signals,
		os.Interrupt,
		syscall.SIGTERM,
		syscall.SIGHUP,
		syscall.SIGQUIT,
		syscall.SIGUSR1,
		syscall.SIGUSR2,
		syscall.SIGWINCH,
	)
	defer signal.Stop(signals)
	if errInner := command.Start(); errInner != nil {
		return errors.Wrap(errors.Errorf("start trusted runtime: %w", errInner))
	}
	done := make(chan struct{})
	forwarded := make(chan struct{})
	go func() {
		defer close(forwarded)
		for {
			select {
			case sig := <-signals:
				if sig == syscall.SIGWINCH && inputConsole != nil && hostConsole != nil {
					_ = pty.InheritSize(hostConsole, inputConsole)
				}
				_ = command.Process.Signal(sig)
			case <-done:
				return
			}
		}
	}()
	err = command.Wait()
	close(done)
	<-forwarded
	if ctx.Err() != nil {
		return errors.Wrap(ctx.Err())
	}
	return runtimeExitResult(err, bundle)
}

func runtimeExitResult(err error, bundle string) error {
	if err == nil {
		return nil
	}
	var status *exec.ExitError
	if errors.As(err, &status) {
		root, openErr := os.OpenRoot(bundle)
		if openErr != nil {
			return errors.Wrap(errors.Errorf("container failed to start: %w", err))
		}
		defer root.Close()
		if _, statErr := root.Stat("init.pid"); statErr != nil {
			return errors.Wrap(errors.Errorf("container failed to start: %w", err))
		}
		code := status.ExitCode()
		if wait, ok := status.Sys().(syscall.WaitStatus); ok && wait.Signaled() {
			code = signalExitOffset + int(wait.Signal())
		}
		return errors.Wrap(&exitStatusError{code: code})
	}
	return errors.Wrap(errors.Errorf("wait for runtime: %w", err))
}

func configureRuntimeConsole(command *exec.Cmd, interactive, terminal bool) (*os.File, *os.File, func(), error) {
	cleanup := func() {}
	var inputConsole, hostConsole *os.File
	// -t 给 runc 独立的输入终端，不接收宿主按键；-it 才继承宿主输入。
	if terminal && !interactive {
		var file *os.File
		var err error
		inputConsole, file, err = pty.Open()
		if err != nil {
			return nil, nil, nil, errors.Wrap(errors.Errorf("allocate terminal: %w", err))
		}
		cleanup = func() { _ = inputConsole.Close(); _ = file.Close() }
		command.Stdin = file
		for _, host := range []*os.File{os.Stdout, os.Stderr, os.Stdin} {
			if term.IsTerminal(int(host.Fd())) {
				hostConsole = host
				_ = pty.InheritSize(hostConsole, inputConsole)
				break
			}
		}
	}
	// 前台 runc 负责 PTY、窗口变化和终端恢复；必须继承真实终端文件。
	if terminal && interactive {
		saved, err := term.GetState(int(os.Stdin.Fd()))
		if err != nil {
			return nil, nil, nil, errors.Wrap(errors.Errorf("read terminal state: %w", err))
		}
		cleanup = func() {
			if restoreErr := term.Restore(int(os.Stdin.Fd()), saved); restoreErr != nil {
				printError(command.Stderr, errors.Wrap(fmt.Errorf("restore terminal: %w", restoreErr)))
			}
		}
		command.Stdin = os.Stdin
	}
	return inputConsole, hostConsole, cleanup, nil
}

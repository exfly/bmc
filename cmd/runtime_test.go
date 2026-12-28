package cmd

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"syscall"
	"testing"
	"time"

	"github.com/creack/pty"
	"github.com/stretchr/testify/require"
	"golang.org/x/term"
)

func TestRuntimeSignalsOnce(t *testing.T) {
	switch os.Getenv("BMC_SIGNAL_ONCE_ROLE") {
	case "runtime":
		for _, arg := range os.Args {
			if arg == "delete" {
				return
			}
		}
		require.Equal(t, os.Getenv("BMC_SIGNAL_ONCE_TERMINAL") == "true", stdinIsTerminal())
		if os.Getenv("BMC_SIGNAL_ONCE_INTERACTIVE") == "true" {
			input := make([]byte, len("input\n"))
			_, err := io.ReadFull(os.Stdin, input)
			require.NoError(t, err)
			require.Equal(t, "input\n", string(input))
		}
		signals := make(chan os.Signal, 16)
		signal.Notify(signals, syscall.SIGINT, syscall.SIGQUIT)
		defer signal.Stop(signals)
		group, err := syscall.Getpgid(0)
		require.NoError(t, err)
		require.NoError(t, os.WriteFile(os.Getenv("BMC_SIGNAL_ONCE_READY"), []byte(fmt.Sprint(group)), 0600))
		select {
		case <-signals:
		case <-time.After(3 * time.Second):
			require.FailNow(t, "runtime did not receive signal")
		}
		count := 1
		timer := time.NewTimer(150 * time.Millisecond)
		defer timer.Stop()
		for {
			select {
			case <-signals:
				count++
			case <-timer.C:
				require.NoError(t, os.WriteFile(os.Getenv("BMC_SIGNAL_ONCE_COUNT"), []byte(fmt.Sprint(count)), 0600))
				return
			}
		}
	case "bmc":
		err := runRuntime(context.Background(), os.Getenv("BMC_SIGNAL_ONCE_BUNDLE"), os.Getenv("BMC_SIGNAL_ONCE_BIN"), os.Getenv("BMC_SIGNAL_ONCE_INTERACTIVE") == "true", os.Getenv("BMC_SIGNAL_ONCE_TERMINAL") == "true", os.Stdout, os.Stderr, os.Stdin)
		os.Exit(exitCode(err))
	}
	for _, mode := range []struct{ interactive, terminal bool }{{}, {interactive: true}, {terminal: true}, {interactive: true, terminal: true}} {
		for _, delivery := range []struct {
			direct bool
			signal syscall.Signal
		}{{false, syscall.SIGINT}, {false, syscall.SIGQUIT}, {true, syscall.SIGINT}, {true, syscall.SIGQUIT}} {
			t.Run(fmt.Sprintf("i=%t/t=%t/direct=%t/signal=%s", mode.interactive, mode.terminal, delivery.direct, delivery.signal), func(t *testing.T) {
				dir := t.TempDir()
				bin := filepath.Join(dir, "runtime")
				ready, count := filepath.Join(dir, "ready"), filepath.Join(dir, "count")
				writeTestFile(t, bin, []byte("#!/bin/sh\nBMC_SIGNAL_ONCE_ROLE=runtime exec \"$BMC_SIGNAL_ONCE_TEST_BIN\" -test.run=^TestRuntimeSignalsOnce$ -- \"$@\"\n"))
				require.NoError(t, os.Chmod(bin, 0700))
				ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
				defer cancel()
				command := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestRuntimeSignalsOnce$")
				command.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
				command.Env = append(os.Environ(), "BMC_SIGNAL_ONCE_ROLE=bmc", "BMC_SIGNAL_ONCE_BIN="+bin, "BMC_SIGNAL_ONCE_TEST_BIN="+os.Args[0], "BMC_SIGNAL_ONCE_BUNDLE="+t.TempDir(), "BMC_SIGNAL_ONCE_READY="+ready, "BMC_SIGNAL_ONCE_COUNT="+count, fmt.Sprint("BMC_SIGNAL_ONCE_INTERACTIVE=", mode.interactive), fmt.Sprint("BMC_SIGNAL_ONCE_TERMINAL=", mode.terminal))
				if mode.terminal {
					master, slave, err := pty.Open()
					require.NoError(t, err)
					defer master.Close()
					defer slave.Close()
					// 读取终端回显，避免 Darwin 在子进程退出时等待输出排空。
					go func() { _, _ = io.Copy(io.Discard, master) }()
					command.Stdin = slave
					if mode.interactive {
						_, err := io.WriteString(master, "input\n")
						require.NoError(t, err)
					}
				} else if mode.interactive {
					command.Stdin = bytes.NewBufferString("input\n")
				}
				var output bytes.Buffer
				command.Stdout, command.Stderr = &output, &output
				require.NoError(t, command.Start())
				t.Cleanup(func() { _ = command.Process.Kill(); _ = command.Wait() })
				require.Eventually(t, func() bool { _, err := os.Stat(ready); return err == nil }, 5*time.Second, 10*time.Millisecond)
				target := -command.Process.Pid
				if delivery.direct {
					target = command.Process.Pid
				}
				require.NoError(t, syscall.Kill(target, delivery.signal))
				require.NoError(t, command.Wait(), output.String())
				got, err := os.ReadFile(count)
				require.NoError(t, err)
				require.Equal(t, "1", string(got), "signal must reach runtime exactly once")
				group, err := os.ReadFile(ready)
				require.NoError(t, err)
				require.NotEqual(t, fmt.Sprint(command.Process.Pid), string(group), "runtime must not share BMC's foreground process group")
			})
		}
	}
}

func TestRuntimeExitAndEnvironment(t *testing.T) {
	bundle := t.TempDir()
	bin := filepath.Join(t.TempDir(), "runtime")
	writeTestFile(t, bin, []byte("#!/bin/sh\n[ \"$3\" = delete ] && exit 0\nprintf '1' > \"$7\"\nprintf '%s' \"$BMC_SAFE_SENTINEL\"\nexit 7\n"))
	require.NoError(t, os.Chmod(bin, 0700))
	t.Setenv("BMC_SAFE_SENTINEL", "kept")
	before := os.Getenv("PATH")
	var output bytes.Buffer
	err := runRuntime(context.Background(), bundle, bin, false, false, &output, &output, nil)
	var status *exitStatus
	require.ErrorAs(t, err, &status)
	require.Equal(t, 7, status.code)
	require.Equal(t, "kept", output.String())
	require.Equal(t, before, os.Getenv("PATH"))
	require.Equal(t, 7, exitCode(err))
	require.Equal(t, 0, exitCode(nil))
	require.Equal(t, 125, exitCode(errors.New("start failed")))
}

func TestRuntimeStartFailure(t *testing.T) {
	err := runRuntime(context.Background(), t.TempDir(), "/not/a/runtime", false, false, os.Stdout, os.Stderr, nil)
	require.Error(t, err)
	require.Equal(t, 125, exitCode(err))
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	require.ErrorIs(t, runRuntime(ctx, t.TempDir(), "/usr/bin/true", false, false, os.Stdout, os.Stderr, nil), context.Canceled)
}

func TestRuntimeStreamsAndSignalExit(t *testing.T) {
	bundle := t.TempDir()
	bin := filepath.Join(t.TempDir(), "runtime")
	writeTestFile(t, bin, []byte("#!/bin/sh\n[ \"$3\" = delete ] && exit 0\nprintf '1' > \"$7\"\nkill -TERM $$\n"))
	require.NoError(t, os.Chmod(bin, 0700))
	err := runRuntime(context.Background(), bundle, bin, true, false, os.Stdout, os.Stderr, nil)
	require.Equal(t, 143, exitCode(err))
	require.NoError(t, runRuntime(context.Background(), bundle, "/usr/bin/true", true, false, os.Stdout, os.Stderr, nil))
	if stdinIsTerminal() {
		require.NoError(t, runRuntime(context.Background(), bundle, "/usr/bin/true", false, true, os.Stdout, os.Stderr, nil))
	}
}

func TestRuntimeFailureBeforeContainerStarts(t *testing.T) {
	bin := filepath.Join(t.TempDir(), "runtime")
	writeTestFile(t, bin, []byte("#!/bin/sh\nexit 1\n"))
	require.NoError(t, os.Chmod(bin, 0700))
	require.Equal(t, 125, exitCode(runRuntime(context.Background(), t.TempDir(), bin, false, false, os.Stdout, os.Stderr, nil)))
}

func TestRuntimeCancellation(t *testing.T) {
	bin := filepath.Join(t.TempDir(), "runtime")
	writeTestFile(t, bin, []byte("#!/bin/sh\n[ \"$3\" = delete ] && exit 0\nexec /bin/sleep 10\n"))
	require.NoError(t, os.Chmod(bin, 0700))
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	require.ErrorIs(t, runRuntime(ctx, t.TempDir(), bin, false, false, os.Stdout, os.Stderr, nil), context.DeadlineExceeded)
}

func TestRuntimeForwardsSignals(t *testing.T) {
	if os.Getenv("BMC_SIGNAL_HELPER") == "1" {
		bin := os.Getenv("BMC_SIGNAL_RUNTIME")
		err := runRuntime(context.Background(), os.Getenv("BMC_SIGNAL_BUNDLE"), bin, false, false, os.Stdout, os.Stderr, nil)
		os.Exit(exitCode(err))
	}
	dir := t.TempDir()
	bin := filepath.Join(dir, "runtime")
	ready := filepath.Join(dir, "ready")
	writeTestFile(t, bin, []byte("#!/bin/sh\n[ \"$3\" = delete ] && exit 0\nprintf '1' > \"$7\"\ntrap 'exit 23' USR1\nprintf ready > \"$BMC_SIGNAL_READY\"\nfor i in 1 2 3; do /bin/sleep 1; done\n"))
	require.NoError(t, os.Chmod(bin, 0700))
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestRuntimeForwardsSignals$")
	command.Env = append(os.Environ(), "BMC_SIGNAL_HELPER=1", "BMC_SIGNAL_RUNTIME="+bin, "BMC_SIGNAL_BUNDLE="+t.TempDir(), "BMC_SIGNAL_READY="+ready)
	require.NoError(t, command.Start())
	for deadline := time.Now().Add(3 * time.Second); ; {
		if _, err := os.Stat(ready); err == nil {
			break
		}
		if time.Now().After(deadline) {
			_ = command.Process.Kill()
			_, _ = command.Process.Wait()
			require.FailNow(t, "runtime did not become ready")
		}
		time.Sleep(10 * time.Millisecond)
	}
	require.NoError(t, command.Process.Signal(syscall.SIGUSR1))
	var status *exec.ExitError
	require.ErrorAs(t, command.Wait(), &status)
	require.Equal(t, 23, status.ExitCode())
}

func TestRuntimeTTYRequiresConsole(t *testing.T) {
	if stdinIsTerminal() {
		t.Skip("requires non-terminal test stdin")
	}
	require.NoError(t, runRuntime(context.Background(), t.TempDir(), "/usr/bin/true", false, true, os.Stdout, os.Stderr, nil))
	require.Error(t, runRuntime(context.Background(), t.TempDir(), "/usr/bin/true", true, true, os.Stdout, os.Stderr, nil))
}

func TestRuntimeTerminalInputAndResize(t *testing.T) {
	master, slave, err := pty.Open()
	require.NoError(t, err)
	t.Cleanup(func() { _ = master.Close(); _ = slave.Close() })
	before := os.Stdin
	os.Stdin = slave
	t.Cleanup(func() { os.Stdin = before })
	for _, interactive := range []bool{false, true} {
		require.NoError(t, runRuntime(context.Background(), t.TempDir(), "/usr/bin/true", interactive, true, os.Stdout, os.Stderr, nil))
	}
	bundle := t.TempDir()
	bin := filepath.Join(t.TempDir(), "runtime")
	ready := filepath.Join(t.TempDir(), "ready")
	writeTestFile(t, bin, []byte("#!/bin/sh\n[ \"$3\" = delete ] && exit 0\nprintf '1' > \"$7\"\nprintf ready > \"$BMC_RESIZE_READY\"\nexec /bin/sleep 1\n"))
	require.NoError(t, os.Chmod(bin, 0700))
	t.Setenv("BMC_RESIZE_READY", ready)
	done := make(chan error, 1)
	go func() {
		done <- runRuntime(context.Background(), bundle, bin, false, true, os.Stdout, os.Stderr, nil)
	}()
	require.Eventually(t, func() bool { _, err := os.Stat(ready); return err == nil }, time.Second, 10*time.Millisecond)
	require.NoError(t, syscall.Kill(os.Getpid(), syscall.SIGWINCH))
	require.NoError(t, <-done)
}

func TestRuntimeTTYWithoutPython(t *testing.T) {
	bin := t.TempDir()
	python := filepath.Join(bin, "python3")
	writeTestFile(t, python, []byte("#!/bin/sh\nprintf 'unexpected Python dependency' >&2\nexit 1\n"))
	require.NoError(t, os.Chmod(python, 0700))
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestRuntimeTTYWithPseudoTerminal$")
	command.Env = append(os.Environ(), "PATH="+bin, "BMC_TTY_HELPER=0")
	output, err := command.CombinedOutput()
	require.NoError(t, err, string(output))
}

func TestRuntimeTTYWithPseudoTerminal(t *testing.T) {
	if os.Getenv("BMC_TTY_HELPER") == "1" {
		require.True(t, stdinIsTerminal())
		before, err := term.GetState(int(os.Stdin.Fd()))
		require.NoError(t, err)
		for _, interactive := range []bool{false, true} {
			require.NoError(t, runRuntime(context.Background(), t.TempDir(), "/usr/bin/true", interactive, true, os.Stdout, os.Stderr, nil))
			after, err := term.GetState(int(os.Stdin.Fd()))
			require.NoError(t, err)
			require.Equal(t, before, after)
		}
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestRuntimeTTYWithPseudoTerminal$")
	command.Env = append(os.Environ(), "BMC_TTY_HELPER=1")
	console, err := pty.Start(command)
	require.NoError(t, err)
	defer console.Close()
	output, err := io.ReadAll(console)
	// Linux 在 PTY 从端关闭后返回 EIO，其他平台可能返回 EOF。
	require.True(t, err == nil || errors.Is(err, syscall.EIO), "read PTY: %v", err)
	require.NoError(t, command.Wait(), string(output))
}

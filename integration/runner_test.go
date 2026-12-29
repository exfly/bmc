//go:build linux && integration

package integration_test

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"golang.org/x/sys/unix"
)

type suite struct {
	binary, image, dataRoot string
	cleanupFailed           *atomic.Bool
}

type lockedBuffer struct {
	mutex  sync.Mutex
	buffer bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mutex.Lock()
	defer b.mutex.Unlock()
	return b.buffer.Write(p)
}

func (b *lockedBuffer) text() string {
	b.mutex.Lock()
	defer b.mutex.Unlock()
	return b.buffer.String()
}

type result struct {
	code           int
	stdout, stderr string
}

func (r result) checkCode(t *testing.T, want int) {
	t.Helper()
	require.Equal(t, want, r.code, "exit = %d, want %d\nstdout: %s\nstderr: %s", r.code, want, r.stdout, r.stderr)
}

func (r result) check(t *testing.T, code int, stdout string) {
	t.Helper()
	r.checkCode(t, code)
	require.Equal(t, stdout, r.stdout, "stdout = %q, want %q; stderr: %s", r.stdout, stdout, r.stderr)
}

type running struct {
	cmd            *exec.Cmd
	ctx            context.Context
	stdout, stderr lockedBuffer
	done           chan struct{}
	readDone       chan struct{}
	err            error
}

func (s suite) removeDirectory(directory string, readFile func(string) ([]byte, error)) error {
	if s.cleanupFailed != nil && s.cleanupFailed.Load() {
		return fmt.Errorf(
			"preserve temporary directory %q after cleanup failure; recovery: %q ps --data-root %q -aq; %q stop --data-root %q -t 0 ID; %q rm --data-root %q ID",
			directory,
			s.binary,
			s.dataRoot,
			s.binary,
			s.dataRoot,
			s.binary,
			s.dataRoot,
		)
	}
	return removeIntegrationDirectory(directory, readFile)
}

func (s suite) cleanupContainers(remove bool) (cleanupErr error) {
	defer func() {
		if cleanupErr != nil && s.cleanupFailed != nil {
			s.cleanupFailed.Store(true)
		}
	}()
	if _, err := os.Stat(s.dataRoot); os.IsNotExist(err) {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	list, err := exec.CommandContext(ctx, s.binary, "ps", "--data-root", s.dataRoot, "-aq").Output()
	if err != nil {
		return fmt.Errorf("cleanup ps: %w", err)
	}
	var failures []error
	for id := range strings.FieldsSeq(string(list)) {
		args := []string{"stop", "--data-root", s.dataRoot, "-t", "0", id}
		if remove {
			args = []string{"rm", "--data-root", s.dataRoot, id}
		}
		if output, errInner := exec.CommandContext(ctx, s.binary, args...).CombinedOutput(); errInner != nil {
			failures = append(failures, fmt.Errorf("cleanup %q: %w: %s", args, errInner, output))
		}
	}
	return errors.Join(failures...)
}

func (s suite) start(t *testing.T, options []string, terminal *os.File, args ...string) *running {
	t.Helper()
	return s.startIO(t, options, terminal, true, args...)
}

func (s suite) startIO(t *testing.T, options []string, stdin *os.File, terminal bool, args ...string) *running {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	root := s.dataRoot
	if root == "" {
		root = filepath.Join(t.TempDir(), "data")
	}
	s.dataRoot = root
	argv := integrationRunArguments(root, s.image, options, args)
	p := &running{ctx: ctx, cmd: exec.CommandContext(ctx, s.binary, argv...), done: make(chan struct{})}
	p.cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	p.cmd.WaitDelay = 7 * time.Second
	p.cmd.Cancel = func() error {
		// 先让 BMC 转发信号并清理容器，WaitDelay 到期后才强制结束。
		err := syscall.Kill(-p.cmd.Process.Pid, syscall.SIGTERM)
		if errors.Is(err, syscall.ESRCH) {
			return os.ErrProcessDone
		}
		return err
	}
	if !terminal || stdin == nil {
		p.cmd.Stdout, p.cmd.Stderr = &p.stdout, &p.stderr
		if stdin != nil {
			p.cmd.Stdin = stdin
		}
	} else {
		p.cmd.Stdin, p.cmd.Stdout, p.cmd.Stderr = stdin, stdin, stdin
	}
	t.Cleanup(func() {
		if err := s.cleanupContainers(false); err != nil {
			t.Errorf("stop before cleanup: %v", err)
		}
		cancel()
		<-p.done
		if err := s.cleanupContainers(true); err != nil {
			t.Errorf("remove before cleanup: %v", err)
		}
		if p.readDone != nil {
			<-p.readDone
		}
	})
	if err := p.cmd.Start(); err != nil {
		close(p.done)
		require.FailNowf(t, "command failed to start", "start %q: %v", argv, err)
	}
	go func() {
		p.err = p.cmd.Wait()
		// 清理与启动进程同组、但未随父进程退出的子进程。
		_ = syscall.Kill(-p.cmd.Process.Pid, syscall.SIGKILL)
		close(p.done)
	}()
	return p
}

func (s suite) run(t *testing.T, options []string, input string, args ...string) result {
	t.Helper()
	// 用文件提供 stdin，避免 exec 的输入复制 goroutine 在失败时阻塞。
	stdin, err := os.CreateTemp(t.TempDir(), "stdin")
	require.NoError(t, err)
	t.Cleanup(func() { stdin.Close() })
	{
		_, errInner := io.WriteString(stdin, input)
		require.NoError(t, errInner)
	}
	{
		_, errInner := stdin.Seek(0, 0)
		require.NoError(t, errInner)
	}
	return s.startIO(t, options, stdin, false, args...).wait(t)
}

func (p *running) wait(t *testing.T) result {
	t.Helper()
	<-p.done
	if p.readDone != nil {
		<-p.readDone
	}
	require.NoError(
		t,
		p.ctx.Err(),
		"command timed out: %v\nstdout: %s\nstderr: %s",
		p.ctx.Err(),
		p.stdout.text(),
		p.stderr.text(),
	)
	if p.err != nil {
		var exit *exec.ExitError
		require.ErrorAs(t, p.err, &exit, "wait: %v", p.err)
	}
	return result{p.cmd.ProcessState.ExitCode(), p.stdout.text(), p.stderr.text()}
}

func (p *running) await(t *testing.T, want string) {
	t.Helper()
	ticker := time.NewTicker(10 * time.Millisecond)
	defer ticker.Stop()
	for {
		if strings.Contains(p.stdout.text(), want) {
			return
		}
		select {
		case <-p.ctx.Done():
			require.FailNowf(
				t,
				"command timed out",
				"waiting for %q: %v; output: %s",
				want,
				p.ctx.Err(),
				p.stdout.text(),
			)
		case <-p.done:
			require.FailNowf(
				t,
				"command exited early",
				"exited before %q; stdout: %s; stderr: %s",
				want,
				p.stdout.text(),
				p.stderr.text(),
			)
		case <-ticker.C:
		}
	}
}

func (p *running) readTerminal(t *testing.T, master *os.File) {
	t.Helper()
	p.readDone = make(chan struct{})
	go func() {
		defer close(p.readDone)
		p.copyTerminal(master)
	}()
}

func (p *running) copyTerminal(master *os.File) {
	buffer := make([]byte, 8192)
	for {
		fds := []unix.PollFd{{Fd: int32(master.Fd()), Events: unix.POLLIN}}
		n, err := unix.Poll(fds, 50)
		if errors.Is(err, syscall.EINTR) {
			continue
		}
		if err != nil {
			return
		}
		if n > 0 {
			count, errInner := master.Read(buffer)
			if count > 0 {
				_, _ = p.stdout.Write(buffer[:count])
			}
			if errInner != nil {
				return
			}
			continue
		}
		select {
		case <-p.done:
			return
		case <-p.ctx.Done():
			return
		default:
		}
	}
}

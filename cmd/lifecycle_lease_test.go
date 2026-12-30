package cmd_test

import (
	"context"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/exfly/bmc/cmd"
	"github.com/exfly/bmc/pkg/errors"

	"github.com/stretchr/testify/require"
)

func TestLifecycleLockFilesCloseOnExec(t *testing.T) {
	t.Parallel()
	lock, err := cmd.LockFile(filepath.Join(t.TempDir(), "lock"), false)
	require.NoError(t, err)
	defer lock.Close()
	flags, _, errno := syscall.Syscall(syscall.SYS_FCNTL, lock.Fd(), syscall.F_GETFD, 0)
	require.Zero(t, errno)
	require.NotZero(t, flags&syscall.FD_CLOEXEC, "only the run lease may be deliberately inherited")
}

func TestLifecycleRuntimeKeepsLeaseAfterBMCExit(t *testing.T) {
	if os.Getenv("BMC_LEASE_HELPER") == "1" {
		lease, err := cmd.LockFile(os.Getenv("BMC_LEASE_FILE"), false)
		require.NoError(t, err)
		err = cmd.RunRuntime(
			context.Background(),
			os.Getenv("BMC_LEASE_BUNDLE"),
			os.Getenv("BMC_LEASE_BIN"),
			false,
			false,
			io.Discard,
			io.Discard,
			nil,
			lease,
		)
		require.NoError(t, err)
		_ = lease.Close()
		return
	}
	t.Parallel()
	root, bundle, _ := stoppedFixture(t)
	require.NoError(t, os.RemoveAll(filepath.Join(bundle, "state")))
	directory := t.TempDir()
	ready := filepath.Join(directory, "ready")
	release := filepath.Join(directory, "release")
	finished := filepath.Join(directory, "finished")
	bin := fixedRuntime(t, `if [ "$3" = run ]; then
 echo $$ > '`+ready+`'
 while [ ! -f '`+release+`' ]; do sleep 0.02; done
 touch '`+finished+`'
 exit 0
fi
echo 'container does not exist' >&2
exit 1
`)
	runtimeExited := func() bool {
		pid, err := os.ReadFile(ready)
		if err != nil || strings.TrimSpace(string(pid)) == "" {
			return false
		}
		stat, err := exec.Command("ps", "-o", "stat=", "-p", strings.TrimSpace(string(pid))).CombinedOutput()
		if err != nil {
			var exit *exec.ExitError
			if errors.As(err, &exit) && exit.ExitCode() == 1 && len(strings.TrimSpace(string(stat))) == 0 {
				return true
			}
			t.Logf("check runtime process state: %v: %s", err, stat)
			return false
		}
		return strings.HasPrefix(strings.TrimSpace(string(stat)), "Z")
	}
	require.False(t, runtimeExited(), "missing PID file must not mean runtime exited")
	for _, pid := range []string{"", "invalid-pid"} {
		require.NoError(t, os.WriteFile(ready, []byte(pid), 0600))
		require.False(t, runtimeExited(), "invalid PID %q must not mean runtime exited", pid)
	}
	require.NoError(t, os.Remove(ready))
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	process := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestLifecycleRuntimeKeepsLeaseAfterBMCExit$")
	process.Env = append(
		os.Environ(),
		"BMC_LEASE_HELPER=1",
		"BMC_LEASE_FILE="+filepath.Join(bundle, ".lease"),
		"BMC_LEASE_BUNDLE="+bundle,
		"BMC_LEASE_BIN="+bin,
	)
	require.NoError(t, process.Start())
	t.Cleanup(func() {
		_ = os.WriteFile(release, nil, 0600)
		_ = process.Process.Kill()
		_ = process.Wait()
		require.Eventually(
			t,
			runtimeExited,
			3*time.Second,
			10*time.Millisecond,
		)
	})
	require.Eventually(
		t,
		func() bool { _, err := os.Stat(ready); return err == nil },
		3*time.Second,
		10*time.Millisecond,
	)
	require.NoError(t, process.Process.Kill())
	require.Error(t, process.Wait())
	require.NoFileExists(t, finished)
	require.False(t, runtimeExited(), "runtime waiting for release must not be treated as exited")
	// BMC 已退出，但 runc 仍在启动。运行时持有租约，不能提前清理 bundle。
	deps := cmd.RunDependencies{Runtime: func(string) (string, error) { return bin, nil }}
	_, err := lifecycleCLI(t, deps, root, "rm", filepath.Base(bundle))
	require.ErrorContains(t, err, "active")
	require.NoError(t, os.WriteFile(release, nil, 0600))
	// 不轮询获取 lease，避免检查本身短暂持锁；等待孤儿进程退出或变为僵尸。
	require.Eventually(t, runtimeExited, 3*time.Second, 10*time.Millisecond)
	require.FileExists(t, finished, "runtime must finish before removal")
	_, err = lifecycleCLI(t, deps, root, "rm", filepath.Base(bundle))
	require.NoError(t, err)
}

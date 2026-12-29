package cmd_test

import (
	"context"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"testing"
	"time"

	"github.com/exfly/bmc/cmd"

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
 touch '`+ready+`'
 while [ ! -f '`+release+`' ]; do sleep 0.02; done
 touch '`+finished+`'
 exit 0
fi
echo 'container does not exist' >&2
exit 1
`)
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
			func() bool { _, err := os.Stat(finished); return err == nil },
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
	// BMC 已退出，但 runc 仍在启动。运行时持有租约，不能提前清理 bundle。
	deps := cmd.RunDependencies{Runtime: func(string) (string, error) { return bin, nil }}
	_, err := lifecycleCLI(t, deps, root, "rm", filepath.Base(bundle))
	require.ErrorContains(t, err, "active")
	require.NoError(t, os.WriteFile(release, nil, 0600))
	require.Eventually(
		t,
		func() bool { active, errInner := cmd.RunnerActive(bundle); return errInner == nil && !active },
		3*time.Second,
		10*time.Millisecond,
	)
	_, err = lifecycleCLI(t, deps, root, "rm", filepath.Base(bundle))
	require.NoError(t, err)
}

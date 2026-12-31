package cmd_test

import (
	"context"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/exfly/bmc/cmd"
	"github.com/exfly/bmc/pkg/errors"

	"github.com/stretchr/testify/require"
	"golang.org/x/sys/unix"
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

func TestLifecycleRunReleasesInheritedLeaseAfterWait(t *testing.T) {
	t.Parallel()
	if runtime.GOOS != "linux" {
		t.Skip("requires Linux /proc/self/fd")
	}
	for _, autoRemove := range []bool{false, true} {
		for _, code := range []int{0, 7} {
			t.Run(strconv.FormatBool(autoRemove)+"/"+strconv.Itoa(code), func(t *testing.T) {
				t.Parallel()
				root := testDataRoot(t)
				archive := dockerArchive(t, `{"Cmd":["/bin/echo"]}`)
				bin := fixedRuntime(t, `if [ "$3" = run ]; then touch init.pid; exit `+strconv.Itoa(code)+`; fi
 echo 'container does not exist' >&2
 exit 1
`)
				var bundle string
				command := cmd.NewRunCommand(cmd.RunDependencies{
					Platform: "linux",
					Runtime: func(path string) (string, error) {
						bundle = path
						inheritRunLease(t, bundle)
						require.ErrorContains(t, cmd.RemoveContainer(context.Background(), bin, bundle), "active")
						return bin, nil
					},
				})
				require.NoError(t, command.Flags().Set("data-root", root))
				command.SetOut(io.Discard)
				command.SetErr(io.Discard)
				command.SetArgs([]string{"--rm=" + strconv.FormatBool(autoRemove), archive})
				err := command.Execute()
				if code == 0 {
					require.NoError(t, err)
				} else {
					require.Equal(t, code, cmd.ExitCode(err), "%v", err)
				}
				if autoRemove {
					require.NoDirExists(t, bundle)
					return
				}
				active, err := cmd.RunnerActive(bundle)
				require.NoError(t, err)
				require.False(t, active, "completed run must release the lock despite the inherited descriptor")
				metadata, err := cmd.ReadMetadata(root, filepath.Base(bundle))
				require.NoError(t, err)
				require.Equal(t, "exited", metadata.Status)
				require.Equal(t, code, metadata.ExitCode)
				require.NoError(t, cmd.RemoveContainer(context.Background(), bin, bundle))
			})
		}
	}
}

//nolint:paralleltest // 扫描并替换进程文件描述符，不能与其他测试并行。
func TestLifecycleRunReportsLeaseUnlockFailure(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("requires Linux /proc/self/fd")
	}
	// 此测试只在 Linux 执行；O_PATH 描述符有效，但不允许 flock。
	const linuxOPath = 0x200000
	reader, err := os.OpenFile(t.TempDir(), linuxOPath, 0)
	require.NoError(t, err)
	t.Cleanup(func() { require.NoError(t, reader.Close()) })
	unlockErr := unix.Flock(int(reader.Fd()), unix.LOCK_UN)
	require.Error(t, unlockErr)
	bin := fixedRuntime(t, "touch init.pid\nexit 7\n")
	command := cmd.NewRunCommand(cmd.RunDependencies{
		Platform: "linux",
		Runtime: func(bundle string) (string, error) {
			entries, readErr := os.ReadDir("/proc/self/fd")
			require.NoError(t, readErr)
			for _, entry := range entries {
				target, linkErr := os.Readlink(filepath.Join("/proc/self/fd", entry.Name()))
				if linkErr != nil || target != filepath.Join(bundle, ".lease") {
					continue
				}
				fd, parseErr := strconv.Atoi(entry.Name())
				require.NoError(t, parseErr)
				// 用不能 flock 的有效描述符模拟解锁失败，避免关闭后被复用的裸 fd。
				require.NoError(t, unix.Dup2(int(reader.Fd()), fd))
				unix.CloseOnExec(fd)
				return bin, nil
			}
			t.Fatal("run lease was not opened")
			return "", nil
		},
	})
	require.NoError(t, command.Flags().Set("data-root", testDataRoot(t)))
	command.SetOut(io.Discard)
	command.SetErr(io.Discard)
	command.SetArgs([]string{dockerArchive(t, `{"Cmd":["/bin/echo"]}`)})
	err = command.Execute()
	require.ErrorIs(t, err, unlockErr)
	require.Equal(t, 7, cmd.ExitCode(err), "%v", err)
}

func inheritRunLease(t *testing.T, bundle string) {
	t.Helper()
	entries, err := os.ReadDir("/proc/self/fd")
	require.NoError(t, err)
	for _, entry := range entries {
		target, linkErr := os.Readlink(filepath.Join("/proc/self/fd", entry.Name()))
		if linkErr != nil || target != filepath.Join(bundle, ".lease") {
			continue
		}
		fd, parseErr := strconv.Atoi(entry.Name())
		require.NoError(t, parseErr)
		// 复制同一个 open-file-description，固定 fork 后、exec 关闭 CLOEXEC 前的窗口。
		inherited, dupErr := unix.FcntlInt(uintptr(fd), unix.F_DUPFD_CLOEXEC, 0)
		require.NoError(t, dupErr)
		t.Cleanup(func() { require.NoError(t, unix.Close(inherited)) })
		return
	}
	t.Fatal("run must hold its lease before starting the runtime")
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

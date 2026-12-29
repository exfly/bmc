package cmd_test

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/exfly/bmc/cmd"

	"github.com/stretchr/testify/require"
)

func stoppedFixture(t *testing.T) (string, string, string) {
	t.Helper()
	root := testDataRoot(t)
	bundle, lease, err := cmd.NewContainer(root)
	require.NoError(t, err)
	require.NoError(t, lease.Close())
	require.NoError(
		t,
		cmd.WriteMetadata(bundle, cmd.ContainerMetadata{Version: 1, ID: filepath.Base(bundle), Status: "exited"}),
	)
	state := filepath.Join(bundle, "state", filepath.Base(bundle))
	require.NoError(t, os.MkdirAll(state, 0700))
	require.NoError(t, os.WriteFile(filepath.Join(state, "status"), []byte("stopped"), 0600))
	return root, bundle, lifecycleRuntime(t)
}

func fixtureFile(t *testing.T, bundle, name, value string) {
	t.Helper()
	require.NoError(t, os.WriteFile(filepath.Join(bundle, name), []byte(value), 0600))
}

func fixedRuntime(t *testing.T, body string) string {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "runc")
	writeTestFile(t, bin, []byte("#!/bin/sh\n"+body))
	require.NoError(t, os.Chmod(bin, 0700))
	return bin
}

func TestLifecycleFailuresKeepBundleAndBindSources(t *testing.T) {
	t.Parallel()

	for _, failure := range []string{"state-fail", "delete-fail"} {
		t.Run(failure, func(t *testing.T) {
			t.Parallel()

			root, bundle, bin := stoppedFixture(t)
			source := t.TempDir()
			fixtureFile(t, source, "keep", "source")
			require.NoError(t, os.Symlink(source, filepath.Join(bundle, "rootfs")))
			fixtureFile(t, bundle, failure, "")
			deps := cmd.RunDependencies{Runtime: func(string) (string, error) { return bin, nil }}
			_, err := lifecycleCLI(t, deps, root, "rm", filepath.Base(bundle))
			require.Error(t, err)
			_, err = os.Stat(bundle)
			require.NoError(t, err)
			require.NoError(t, os.Remove(filepath.Join(bundle, failure)))
			_, err = lifecycleCLI(t, deps, root, "rm", filepath.Base(bundle))
			require.NoError(t, err)
			content, err := os.ReadFile(filepath.Join(source, "keep"))
			require.NoError(t, err)
			require.Equal(t, "source", string(content))
		})
	}
}

func TestLifecycleStateValidation(t *testing.T) {
	t.Parallel()

	root, bundle, _ := stoppedFixture(t)
	for _, raw := range []string{"not json", `{"id":"other","status":"stopped"}`, `{"id":"` + filepath.Base(bundle) + `","status":"unknown"}`} {
		bin := fixedRuntime(t, "printf '%s' '"+raw+"'\n")
		_, err := cmd.ContainerState(context.Background(), bin, bundle)
		require.Error(t, err)
	}
	require.NoError(t, os.RemoveAll(filepath.Join(bundle, "state")))
	fixtureFile(t, bundle, "state", "")
	_, err := cmd.ContainerState(context.Background(), "/not/a/runtime", bundle)
	require.ErrorContains(t, err, "state directory")
	for _, raw := range []string{"broken", `{}`, `{"version":1,"id":"` + filepath.Base(bundle) + `","status":"invalid"}`} {
		fixtureFile(t, bundle, "metadata.json", raw)
		_, errInner := cmd.ReadMetadata(root, filepath.Base(bundle))
		require.Error(t, errInner)
	}
	_, err = cmd.LockDataRoot("relative")
	require.Error(t, err)
	_, err = cmd.LockFile(filepath.Join(root, "missing", "lock"), false)
	require.Error(t, err)
	require.NoError(t, os.Symlink(t.TempDir(), filepath.Join(bundle, ".bad")))
	require.NoError(t, os.Remove(filepath.Join(bundle, ".lease")))
	require.NoError(t, os.Symlink(t.TempDir(), filepath.Join(bundle, ".lease")))
	_, err = cmd.RunnerActive(bundle)
	require.Error(t, err)
	require.Error(t, cmd.RemoveContainer(context.Background(), "/not/a/runtime", bundle))
	require.Error(t, cmd.StopContainer(context.Background(), "/not/a/runtime", bundle, 0))
	require.Error(t, cmd.WriteMetadata(filepath.Join(root, "missing"), cmd.ContainerMetadata{}))
}

func TestLifecycleRuntimeErrorsAndStopRaces(t *testing.T) {
	t.Parallel()

	_, bundle, bin := stoppedFixture(t)
	stateFile := filepath.Join(bundle, "state", filepath.Base(bundle), "status")
	require.NoError(t, os.WriteFile(stateFile, []byte("running"), 0600))
	// 状态存在但没有前台 BMC，仍然拒绝删除，不依赖 lease 判断存活。
	require.ErrorContains(t, cmd.RemoveContainer(context.Background(), bin, bundle), "active")
	fixtureFile(t, bundle, "state-fail", "")
	require.Error(t, cmd.StopContainer(context.Background(), bin, bundle, 0))
	_, err := cmd.WaitStopped(context.Background(), bin, bundle, 0)
	require.Error(t, err)
	require.NoError(t, os.Remove(filepath.Join(bundle, "state-fail")))
	ctx, cancel := context.WithTimeout(context.Background(), 80*time.Millisecond)
	defer cancel()
	_, err = cmd.WaitStopped(ctx, bin, bundle, time.Second)
	require.Error(t, err)
	// kill 的失败只有在再次确认停止后才可忽略。
	for _, stopped := range []bool{false, true} {
		status := "running"
		if stopped {
			status = "stopped"
		}
		raceBin := fixedRuntime(t, `if [ "$3" = kill ]; then touch '`+filepath.Join(bundle, "killed")+`'; exit 1; fi
status=running
if [ -f '`+filepath.Join(bundle, "killed")+`' ]; then status=`+status+`; fi
printf '{"id":"`+filepath.Base(bundle)+`","status":"%s"}' "$status"
`)
		_ = os.Remove(filepath.Join(bundle, "killed"))
		errInner := cmd.StopContainer(context.Background(), raceBin, bundle, 0)
		if stopped {
			require.NoError(t, errInner)
		} else {
			require.Error(t, errInner)
		}
	}
	killFail := fixedRuntime(t, `if [ "$3" = kill ] && [ "$5" = KILL ]; then exit 1; fi
printf '{"id":"`+filepath.Base(bundle)+`","status":"running"}'
`)
	require.Error(t, cmd.StopContainer(context.Background(), killFail, bundle, 0))
}

func TestLifecycleKillFailureRechecksExitState(t *testing.T) {
	t.Parallel()

	for _, operation := range []string{"stop", "finish"} {
		for _, state := range []string{"stopped", "absent", "running", "invalid", "unavailable"} {
			t.Run(operation+"/"+state, func(t *testing.T) {
				t.Parallel()

				testLifecycleKillFailure(t, operation, state)
			})
		}
	}
}

func TestLifecycleStartupWaitAndCancellation(t *testing.T) {
	t.Parallel()

	root, bundle, bin := stoppedFixture(t)
	require.NoError(t, os.RemoveAll(filepath.Join(bundle, "state")))
	lease, err := cmd.LockFile(filepath.Join(bundle, ".lease"), false)
	require.NoError(t, err)
	defer lease.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 80*time.Millisecond)
	defer cancel()
	require.Error(t, cmd.StopContainer(ctx, bin, bundle, 0))
	// 启动结束前 stop 可以等待，run 释放 lease 无需获取全局锁。
	done := make(chan error, 1)
	go func() { done <- cmd.StopContainer(context.Background(), bin, bundle, 0) }()
	time.Sleep(40 * time.Millisecond)
	require.NoError(t, lease.Close())
	require.NoError(t, <-done)
	require.NoError(t, cmd.FinishContainer(root, bundle, bin, false, nil))
	require.NoError(t, cmd.RemoveContainer(context.Background(), bin, bundle))
	require.NoError(t, cmd.FinishContainer(root, bundle, bin, false, nil))
}

func TestLifecycleFinishErrorsAndInterruptedRuntime(t *testing.T) {
	t.Parallel()

	for _, scenario := range []string{"state failure", "running", "kill failure", "write failure", "remove failure", "invalid metadata", "invalid root"} {
		t.Run(scenario, func(t *testing.T) {
			t.Parallel()

			root, bundle, bin := stoppedFixture(t)
			switch scenario {
			case "state failure":
				fixtureFile(t, bundle, "state-fail", "")
			case "running", "kill failure":
				fixtureFile(t, filepath.Join(bundle, "state", filepath.Base(bundle)), "status", "running")
				if scenario == "kill failure" {
					bin = fixedRuntime(t, `if [ "$3" = kill ]; then exit 1; fi
printf '{"id":"`+filepath.Base(bundle)+`","status":"running"}'
`)
				}
			case "write failure":
				// runc 状态读取后让 metadata 目标变为目录，模拟更新失败。
				original := bin
				bin = fixedRuntime(t, `rm -f '`+filepath.Join(bundle, "metadata.json")+`'
mkdir '`+filepath.Join(bundle, "metadata.json")+`'
exec '`+original+`' "$@"
`)
			case "remove failure":
				fixtureFile(t, bundle, "delete-fail", "")
			case "invalid metadata":
				fixtureFile(t, bundle, "metadata.json", "broken")
			case "invalid root":
				root = "relative"
			}
			err := cmd.FinishContainer(root, bundle, bin, scenario == "remove failure", errors.New("interrupted"))
			require.Error(t, err)
			if scenario == "running" {
				require.EqualError(t, err, "interrupted")
				metadata, errInner := cmd.ReadMetadata(root, filepath.Base(bundle))
				require.NoError(t, errInner)
				require.Equal(t, 125, metadata.ExitCode)
			}
			_, err = os.Stat(bundle)
			require.NoError(t, err)
		})
	}
}

func TestLifecycleCLIErrorPaths(t *testing.T) {
	t.Parallel()

	root, bundle, bin := stoppedFixture(t)
	deps := cmd.RunDependencies{Runtime: func(string) (string, error) { return bin, nil }}
	fixtureFile(t, bundle, "state-fail", "")
	_, err := lifecycleCLI(t, deps, root, "ps")
	require.Error(t, err)
	_, err = lifecycleCLI(t, deps, root, "stop", filepath.Base(bundle))
	require.Error(t, err)
	require.NoError(t, os.Remove(filepath.Join(bundle, "state-fail")))
	fixtureFile(t, bundle, "metadata.json", "invalid")
	_, err = lifecycleCLI(t, deps, root, "ps")
	require.Error(t, err)
	deps.Runtime = func(string) (string, error) { return "", errors.New("extract failed") }
	_, err = lifecycleCLI(t, deps, root, "ps")
	require.ErrorContains(t, err, "extract failed")
	// 未停止时，即使 delete 返回成功但状态仍存在，也不能删除 bundle。
	fixtureFile(t, bundle, "metadata.json", `{"version":1,"id":"`+filepath.Base(bundle)+`","status":"exited"}`)
	noDelete := fixedRuntime(t, `printf '{"id":"`+filepath.Base(bundle)+`","status":"stopped"}'`)
	require.ErrorContains(t, cmd.RemoveContainer(context.Background(), noDelete, bundle), "confirm container deleted")
	require.NoError(t, os.Remove(filepath.Join(bundle, ".lease")))
	require.NoError(t, os.Symlink(t.TempDir(), filepath.Join(bundle, ".lease")))
	deps.Runtime = func(string) (string, error) { return bin, nil }
	_, err = lifecycleCLI(t, deps, root, "ps", "-aq")
	require.Error(t, err)
	require.Error(t, cmd.StopContainer(context.Background(), bin, bundle, 0))
}

func TestLifecycleDefaultTimeout(t *testing.T) {
	t.Parallel()

	flag := cmd.NewLifecycleCommand("stop", cmd.RunDependencies{}).Flags().Lookup("time")
	require.Equal(t, "10", flag.DefValue)
	require.True(t, cmd.ValidContainerID(strings.Repeat("a", 32)))
}

func testLifecycleKillFailure(t *testing.T, operation, state string) {
	t.Helper()
	root, bundle, original := stoppedFixture(t)
	id := filepath.Base(bundle)
	require.NoError(t, cmd.WriteMetadata(bundle, cmd.ContainerMetadata{Version: 1, ID: id, Status: "running"}))
	fixtureFile(t, filepath.Join(bundle, "state", id), "status", "running")
	bin := fixedRuntime(t, `bundle=${2%/state}
if [ "$3" = kill ]; then
 printf '%s\n' "$5" >> "$bundle/signals"
 if [ "$5" = TERM ]; then exit 0; fi
 touch "$bundle/killed"
 case '`+state+`' in
 stopped) printf stopped > "$2/$4/status";;
 absent) rm -rf "$2/$4";;
 esac
 echo 'kill failed during exit' >&2
 exit 1
fi
if [ "$3" = state ] && [ -f "$bundle/killed" ]; then
 case '`+state+`' in
 invalid) printf invalid; exit 0;;
 unavailable) echo 'state unavailable' >&2; exit 1;;
 esac
fi
exec '`+original+`' "$@"
`)
	var err error
	if operation == "stop" {
		deps := cmd.RunDependencies{Runtime: func(string) (string, error) { return bin, nil }}
		var out string
		out, err = lifecycleCLI(t, deps, root, "stop", "-t", "0", id)
		if state == "stopped" || state == "absent" {
			require.Equal(t, id+"\n", out)
		}
	} else {
		err = cmd.FinishContainer(root, bundle, bin, true, nil)
	}
	if state == "stopped" || state == "absent" {
		require.NoError(t, err)
		if operation == "finish" {
			_, err = os.Stat(bundle)
			require.True(t, os.IsNotExist(err))
		}
	} else {
		require.ErrorContains(t, err, "kill failed during exit")
		metadata, errInner := cmd.ReadMetadata(root, id)
		require.NoError(t, errInner)
		require.Equal(t, "running", metadata.Status)
	}
}

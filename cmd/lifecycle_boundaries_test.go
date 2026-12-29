package cmd_test

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/exfly/bmc/cmd"

	"github.com/stretchr/testify/require"
)

func TestLifecycleStopMustConfirmAfterKill(t *testing.T) {
	t.Parallel()

	for _, operation := range []string{"stop", "finish"} {
		for _, invalid := range []bool{false, true} {
			t.Run(operation+"/"+map[bool]string{true: "invalid", false: "still running"}[invalid], func(t *testing.T) {
				t.Parallel()

				root, bundle, _ := stoppedFixture(t)
				output := `printf '{"id":"` + filepath.Base(bundle) + `","status":"running"}'`
				if invalid {
					output = `if [ -f '` + filepath.Join(
						bundle,
						"killed",
					) + `' ]; then printf invalid; else ` + output + `; fi`
				}
				bin := fixedRuntime(
					t,
					`if [ "$3" = kill ] && [ "$5" = KILL ]; then touch '`+filepath.Join(bundle, "killed")+`'; exit 0; fi
`+output+"\n",
				)
				var err error
				if operation == "stop" {
					err = cmd.StopContainer(context.Background(), bin, bundle, 0)
				} else {
					err = cmd.FinishContainer(root, bundle, bin, true, nil)
				}
				require.Error(t, err)
				_, err = os.Stat(bundle)
				require.NoError(t, err)
			})
		}
	}
}

func TestLifecycleStartupTimeoutKeepsBundle(t *testing.T) {
	t.Parallel()

	_, bundle, bin := stoppedFixture(t)
	require.NoError(t, os.RemoveAll(filepath.Join(bundle, "state")))
	lease, err := cmd.LockFile(filepath.Join(bundle, ".lease"), false)
	require.NoError(t, err)
	defer lease.Close()
	require.ErrorContains(t, cmd.StopContainer(context.Background(), bin, bundle, 0), "starting")
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	require.Error(t, cmd.StopContainer(ctx, bin, bundle, 0))
}

func TestLifecyclePostDeleteStateFailureKeepsBundle(t *testing.T) {
	t.Parallel()

	_, bundle, _ := stoppedFixture(t)
	bin := fixedRuntime(t, `if [ "$3" = delete ]; then touch '`+filepath.Join(bundle, "deleted")+`'; exit 0; fi
if [ -f '`+filepath.Join(bundle, "deleted")+`' ]; then exit 1; fi
printf '{"id":"`+filepath.Base(bundle)+`","status":"stopped"}'
`)
	require.Error(t, cmd.RemoveContainer(context.Background(), bin, bundle))
	_, err := os.Stat(bundle)
	require.NoError(t, err)
}

func TestLifecyclePreparationFailures(t *testing.T) {
	t.Parallel()

	_, _, err := cmd.NewContainer(filepath.Join(t.TempDir(), "missing"))
	require.Error(t, err)
	var bundlePath string
	command := newTestRunCommand(
		t,
		cmd.RunDependencies{Platform: "linux", Runtime: func(bundle string) (string, error) {
			bundlePath = bundle
			require.NoError(t, os.Mkdir(filepath.Join(bundle, "metadata.json"), 0700))
			return successfulRuntime(t), nil
		}},
	)
	command.SetArgs([]string{dockerArchive(t, `{"Cmd":["echo"]}`)})
	require.Error(t, command.Execute())
	_, err = os.Stat(bundlePath)
	require.True(t, os.IsNotExist(err))
}

func TestLifecycleRootDisappearsBeforeRuntimeExtraction(t *testing.T) {
	t.Parallel()

	root := testDataRoot(t)
	lock, err := cmd.LockDataRoot(root)
	require.NoError(t, err)
	moved := root + "-moved"
	// 另一个命令已经检查目录，等待锁时目录被管理员移走。
	deps := lifecycleDeps(t, false)
	done := make(chan error, 1)
	go func() { _, errInner := lifecycleCLI(t, deps, root, "ps"); done <- errInner }()
	time.Sleep(100 * time.Millisecond)
	require.NoError(t, os.Rename(root, moved))
	defer os.RemoveAll(moved)
	require.NoError(t, lock.Close())
	require.Error(t, <-done)
}

func TestLifecycleRootDisappearsDuringCommand(t *testing.T) {
	t.Parallel()

	root := testDataRoot(t)
	bin := successfulRuntime(t)
	deps := cmd.RunDependencies{Runtime: func(string) (string, error) {
		require.NoError(t, os.RemoveAll(root))
		return bin, nil
	}}
	_, err := lifecycleCLI(t, deps, root, "ps")
	require.Error(t, err)
}

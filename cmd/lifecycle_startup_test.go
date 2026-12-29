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

func TestLifecyclePSDuringStatePublication(t *testing.T) {
	t.Parallel()

	root, bundle, _ := stoppedFixture(t)
	id := filepath.Base(bundle)
	require.NoError(t, cmd.WriteMetadata(bundle, cmd.ContainerMetadata{Version: 1, ID: id, Status: "running"}))
	lease, err := cmd.LockFile(filepath.Join(bundle, ".lease"), false)
	require.NoError(t, err)
	defer lease.Close()
	// 真 runc 先创建容器目录，随后才发布 state.json；此间 state 返回 exit 1。
	bin := fixedRuntime(t, "echo 'container does not exist' >&2\nexit 1\n")
	deps := cmd.RunDependencies{Runtime: func(string) (string, error) { return bin, nil }}
	for _, flags := range [][]string{{}, {"-a"}, {"-q"}, {"-aq"}} {
		out, psErr := lifecycleCLI(t, deps, root, "ps", flags...)
		require.NoError(t, psErr)
		require.Contains(t, out, id)
		if len(flags) == 0 || flags[0] == "-a" {
			require.Contains(t, out, "running")
		}
	}
	_, err = lifecycleCLI(t, deps, root, "rm", id)
	require.ErrorContains(t, err, "active")
	require.Error(t, cmd.StopContainer(context.Background(), bin, bundle, 0))
	require.Error(t, cmd.FinishContainer(root, bundle, bin, true, nil))
	metadata, err := cmd.ReadMetadata(root, id)
	require.NoError(t, err)
	require.Equal(t, "running", metadata.Status)
	// 租约释放后，缺失状态不能再当作启动中，也不能据此删除 bundle。
	require.NoError(t, lease.Close())
	require.Eventually(t, func() bool {
		active, leaseErr := cmd.RunnerActive(bundle)
		return leaseErr == nil && !active
	}, time.Second, 10*time.Millisecond)
	_, err = lifecycleCLI(t, deps, root, "ps", "-a")
	require.Error(t, err)
	_, err = lifecycleCLI(t, deps, root, "rm", id)
	require.Error(t, err)
	_, err = os.Stat(bundle)
	require.NoError(t, err)
}

func TestLifecyclePSRejectsStartupStateSymlinks(t *testing.T) {
	t.Parallel()

	for _, targetExists := range []bool{true, false} {
		name := "dangling target"
		if targetExists {
			name = "empty target"
		}
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			root, bundle, _ := stoppedFixture(t)
			id := filepath.Base(bundle)
			require.NoError(t, cmd.WriteMetadata(bundle, cmd.ContainerMetadata{Version: 1, ID: id, Status: "running"}))
			lease, err := cmd.LockFile(filepath.Join(bundle, ".lease"), false)
			require.NoError(t, err)
			defer lease.Close()
			target := filepath.Join(t.TempDir(), "state")
			if targetExists {
				require.NoError(t, os.Mkdir(target, 0700))
			}
			stateDir := filepath.Join(bundle, "state")
			require.NoError(t, os.RemoveAll(stateDir))
			require.NoError(t, os.Symlink(target, stateDir))
			bin := fixedRuntime(t, "echo 'container does not exist' >&2\nexit 1\n")
			deps := cmd.RunDependencies{Runtime: func(string) (string, error) { return bin, nil }}
			for _, flags := range [][]string{{}, {"-a"}, {"-q"}, {"-aq"}} {
				out, psErr := lifecycleCLI(t, deps, root, "ps", flags...)
				require.ErrorContains(t, psErr, "invalid runtime state directory")
				require.NotContains(t, out, id)
			}
			metadata, err := cmd.ReadMetadata(root, id)
			require.NoError(t, err)
			require.Equal(t, "running", metadata.Status)
			link, err := os.Readlink(stateDir)
			require.NoError(t, err)
			require.Equal(t, target, link)
		})
	}
}

func TestLifecyclePSAllowsStartupStateDirectories(t *testing.T) {
	t.Parallel()

	for _, scenario := range []string{"missing", "non-private directory"} {
		t.Run(scenario, func(t *testing.T) {
			t.Parallel()

			root, bundle, _ := stoppedFixture(t)
			id := filepath.Base(bundle)
			require.NoError(t, cmd.WriteMetadata(bundle, cmd.ContainerMetadata{Version: 1, ID: id, Status: "running"}))
			lease, err := cmd.LockFile(filepath.Join(bundle, ".lease"), false)
			require.NoError(t, err)
			defer lease.Close()
			stateDir := filepath.Join(bundle, "state")
			if scenario == "missing" {
				require.NoError(t, os.RemoveAll(stateDir))
			} else {
				require.NoError(t, os.Chmod(stateDir, 0755))
			}
			bin := fixedRuntime(t, "echo 'container does not exist' >&2\nexit 1\n")
			deps := cmd.RunDependencies{Runtime: func(string) (string, error) { return bin, nil }}
			out, err := lifecycleCLI(t, deps, root, "ps")
			require.NoError(t, err)
			require.Contains(t, out, id+"\trunning")
		})
	}
}

func TestLifecyclePSKeepsPublishedStateErrors(t *testing.T) {
	t.Parallel()

	for _, scenario := range []string{"runtime error", "invalid json", "unknown status", "exited metadata", "invalid state directory"} {
		t.Run(scenario, func(t *testing.T) {
			t.Parallel()
			root, bundle, _ := stoppedFixture(t)
			id := filepath.Base(bundle)
			status := "running"
			if scenario == "exited metadata" {
				status = "exited"
			} else {
				fixtureFile(t, filepath.Join(bundle, "state", id), "state.json", "{}")
			}
			require.NoError(t, cmd.WriteMetadata(bundle, cmd.ContainerMetadata{Version: 1, ID: id, Status: status}))
			lease, err := cmd.LockFile(filepath.Join(bundle, ".lease"), false)
			require.NoError(t, err)
			defer lease.Close()
			body := "echo 'state unavailable' >&2\nexit 1\n"
			switch scenario {
			case "invalid json":
				body = "printf invalid"
			case "unknown status":
				body = `printf '{"id":"` + id + `","status":"unknown"}'`
			case "invalid state directory":
				require.NoError(t, os.RemoveAll(filepath.Join(bundle, "state")))
				fixtureFile(t, bundle, "state", "")
			}
			bin := fixedRuntime(t, body)
			deps := cmd.RunDependencies{Runtime: func(string) (string, error) { return bin, nil }}
			_, err = lifecycleCLI(t, deps, root, "ps", "-a")
			require.Error(t, err)
			_, err = os.Stat(bundle)
			require.NoError(t, err)
		})
	}
}

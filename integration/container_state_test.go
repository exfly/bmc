//go:build linux && integration

package integration_test

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"syscall"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func TestContainerState(t *testing.T) {
	t.Parallel()

	t.Run("default_data_root_help", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		output, err := exec.Command(s.binary, "run", "--help").CombinedOutput()
		require.NoError(t, err)
		require.Contains(t, string(output), "/var/lib/bmc", "default missing: %s", output)
	})
	t.Run("id_unique_private_paths", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		for range 2 {
			s.run(t, nil, "", "/bin/true").checkCode(t, 0)
		}
		ids := s.ids(t)
		require.Len(t, ids, 2, "IDs = %v", ids)
		require.NotEqual(t, ids[1], ids[0], "IDs = %v", ids)
		for _, id := range ids {
			require.True(t, regexp.MustCompile(`^[0-9a-f]{32}$`).MatchString(id), "invalid ID %q", id)
			for _, item := range []struct {
				path string
				mode os.FileMode
			}{{s.dataRoot, 0700}, {filepath.Join(s.dataRoot, id), 0700}, {filepath.Join(s.dataRoot, id, "metadata.json"), 0600}, {filepath.Join(s.dataRoot, id, ".lease"), 0600}} {
				info, err := os.Stat(item.path)
				require.NoError(t, err)
				require.Equal(t, item.mode, info.Mode().Perm(), "%s mode = %o", item.path, info.Mode().Perm())
			}
		}
	})
	t.Run("running_to_exited_atomic_metadata", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		p := s.start(t, nil, nil, "/bin/sh", "-c", "trap 'exit 23' TERM; echo ready; while :; do sleep 1; done")
		p.await(t, "ready\n")
		id := s.onlyID(t)
		path := filepath.Join(s.dataRoot, id, "metadata.json")
		read := func() string {
			raw, err := os.ReadFile(path)
			require.NoError(t, err)
			var state struct {
				ID       string `json:"id"`
				Status   string `json:"status"`
				ExitCode int    `json:"exitCode"`
			}
			{
				errInner := json.Unmarshal(raw, &state)
				require.NoError(t, errInner, "partial metadata: %q, %v", raw, errInner)
			}
			require.Equal(t, id, state.ID, "metadata = %s", raw)
			require.False(t, state.Status != "running" && state.Status != "exited", "metadata = %s", raw)
			require.False(t, state.Status == "exited" && state.ExitCode != 23, "exit code = %d", state.ExitCode)
			return state.Status
		}
		require.Equal(t, "running", read(), "not running")
		ctx, cancel := context.WithTimeout(context.Background(), lifecycleTimeout)
		defer cancel()
		var stopped result
		done := make(chan error, 1)
		go func() {
			var err error
			stopped, err = s.lifecycleResult(ctx, "stop", id)
			done <- err
		}()
		ticker := time.NewTicker(time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case err := <-done:
				require.NoError(t, err)
				stopped.checkCode(t, 0)
				p.wait(t).checkCode(t, 23)
				require.Equal(t, "exited", read(), "not exited")
				return
			case <-ticker.C:
				read()
			case <-p.ctx.Done():
				require.FailNow(t, "metadata transition timed out")
			}
		}
	})
	t.Run("lease_lock_rejects_removal", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		s.run(t, nil, "", "/bin/true").checkCode(t, 0)
		id := s.onlyID(t)
		lease, err := os.OpenFile(filepath.Join(s.dataRoot, id, ".lease"), os.O_RDWR, 0)
		require.NoError(t, err)
		defer lease.Close()
		require.NoError(t, syscall.Flock(int(lease.Fd()), syscall.LOCK_EX|syscall.LOCK_NB))
		s.lifecycle(t, "rm", id).checkCode(t, 125)
		{
			_, errInner := os.Stat(filepath.Join(s.dataRoot, id, "metadata.json"))
			require.NoError(t, errInner)
		}
		require.NoError(t, syscall.Flock(int(lease.Fd()), syscall.LOCK_UN))
		s.lifecycle(t, "rm", id).checkCode(t, 0)
	})
}

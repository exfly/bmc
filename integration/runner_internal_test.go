//go:build linux && integration

package integration_test

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func TestRunnerCleanupContinuesAfterErrors(t *testing.T) {
	t.Parallel()

	if directory := os.Getenv("BMC_TEST_CLEANUP_ERRORS"); directory != "" {
		log := filepath.Join(directory, "commands")
		binary := writeFixture(
			t,
			directory,
			"bmc",
			"#!/bin/sh\necho \"$1\" >> '"+log+"'\ncase \"$1\" in\nrun) echo ready; exec sleep 10;;\nps) echo container-id;;\nstop|rm) exit 19;;\nesac\n",
			0755,
		)
		var p *running
		t.Cleanup(func() {
			if p.ctx.Err() == nil {
				t.Error("cleanup did not cancel context")
				return
			}
			for _, done := range []chan struct{}{p.done, p.readDone} {
				select {
				case <-done:
				default:
					t.Error("cleanup did not wait for process and terminal")
					return
				}
			}
			if err := os.WriteFile(filepath.Join(directory, "finished"), []byte("done"), 0600); err != nil {
				t.Error(err)
			}
		})
		p = (suite{binary: binary, dataRoot: directory}).start(t, nil, nil)
		p.await(t, "ready\n")
		p.readDone = make(chan struct{})
		go func() {
			<-p.done
			time.Sleep(50 * time.Millisecond)
			close(p.readDone)
		}()
		return
	}
	directory := t.TempDir()
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, os.Args[0], "-test.run=^TestRunnerCleanupContinuesAfterErrors$")
	command.Env = append(os.Environ(), "BMC_TEST_CLEANUP_ERRORS="+directory)
	output, err := command.CombinedOutput()
	require.Error(t, err, "cleanup errors did not fail child test")
	require.NoError(t, ctx.Err())
	for _, diagnostic := range []string{"stop before cleanup", "remove before cleanup"} {
		require.Contains(t, string(output), diagnostic, "missing %q: %s", diagnostic, output)
	}
	raw, err := os.ReadFile(filepath.Join(directory, "commands"))
	require.NoError(t, err)
	require.Equal(t, "run\nps\nstop\nps\nrm\n", string(raw), "cleanup commands = %q", raw)
	{
		_, errInner := os.Stat(filepath.Join(directory, "finished"))
		require.NoError(t, errInner, "cleanup did not finish: %v\n%s", errInner, output)
	}
}

func TestRunnerCleanup(t *testing.T) {
	t.Parallel()

	directory := t.TempDir()
	log := filepath.Join(directory, "commands")
	binary := writeFixture(
		t,
		directory,
		"bmc",
		"#!/bin/sh\necho \"$*\" >> '"+log+"'\ncase \"$1\" in ps) echo 0123456789abcdef0123456789abcdef;; esac\n",
		0755,
	)
	s := suite{binary: binary, dataRoot: directory}
	require.NoError(t, s.cleanupContainers(false))
	require.NoError(t, s.cleanupContainers(true))
	raw, err := os.ReadFile(log)
	require.NoError(t, err)
	want := "ps --data-root " + directory + " -aq\nstop --data-root " + directory + " -t 0 0123456789abcdef0123456789abcdef\nps --data-root " + directory + " -aq\nrm --data-root " + directory + " 0123456789abcdef0123456789abcdef\n"
	require.Equal(t, want, string(raw), "cleanup = %q, want %q", raw, want)
}

func TestRunnerCleanupErrors(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name, script string
		want         string
	}{{"list_failure", "exit 17", "cleanup ps"}, {"stop_failure", "case \"$1\" in ps) echo 0123456789abcdef0123456789abcdef;; stop) echo failed >&2; exit 19;; esac", "failed"}, {"missing_root", "exit 99", ""}} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			directory := t.TempDir()
			binary := writeFixture(t, directory, "bmc", "#!/bin/sh\n"+tc.script+"\n", 0755)
			root := directory
			if tc.name == "missing_root" {
				root = filepath.Join(directory, "missing")
			}
			err := (suite{binary: binary, dataRoot: root}).cleanupContainers(false)
			if tc.want == "" {
				require.NoError(t, err)
			} else {
				require.ErrorContains(t, err, tc.want, "error = %v, want %q", err, tc.want)
			}
		})
	}
}

func TestRunnerCleanupFailurePreservesDirectory(t *testing.T) {
	t.Parallel()

	for _, failure := range []string{"ps", "stop", "rm"} {
		t.Run(failure, func(t *testing.T) {
			t.Parallel()

			directory := t.TempDir()
			root := filepath.Join(directory, "data")
			require.NoError(t, os.Mkdir(root, 0700))
			marker := writeFixture(t, root, "state", "active namespace state", 0600)
			binary := writeFixture(
				t,
				directory,
				"bmc",
				"#!/bin/sh\ncase \"$1\" in "+failure+") exit 19;; ps) echo container-id;; esac\n",
				0755,
			)
			s := suite{binary: binary, dataRoot: root, cleanupFailed: new(atomic.Bool)}
			{
				err := s.cleanupContainers(failure == "rm")
				require.Error(t, err, "expected cleanup failure")
			}
			writeFixture(t, directory, "bmc", "#!/bin/sh\nexit 0\n", 0755)
			require.NoError(t, s.cleanupContainers(true))
			// 宿主 mountinfo 看不到独立 namespace 中仍然活跃的挂载。
			err := s.removeDirectory(directory, func(string) ([]byte, error) { return nil, nil })
			require.Error(t, err, "directory cleanup = %v", err)
			require.Contains(t, err.Error(), "preserve", "directory cleanup = %v", err)
			for _, command := range []string{"ps --data-root", "stop --data-root", "rm --data-root", root} {
				require.Contains(t, err.Error(), command, "missing recovery command %q: %v", command, err)
			}
			raw, err := os.ReadFile(marker)
			require.NoError(t, err, "state not preserved: %q, %v", raw, err)
			require.Equal(t, "active namespace state", string(raw), "state not preserved: %q, %v", raw, err)
		})
	}
}

func TestLifecycleResult(t *testing.T) {
	t.Parallel()

	directory := t.TempDir()
	for _, tc := range []struct {
		name, script string
		code         int
	}{
		{"success", "printf output; printf diagnostic >&2", 0},
		{"exit_status", "printf output; printf diagnostic >&2; exit 17", 17},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			binary := writeFixture(t, directory, tc.name, "#!/bin/sh\n"+tc.script+"\n", 0755)
			r, err := (suite{binary: binary}).lifecycleResult(context.Background(), "ps")
			require.NoError(t, err)
			r.check(t, tc.code, "output")
			require.Equal(t, "diagnostic", r.stderr, "stderr = %q", r.stderr)
		})
	}
	t.Run("timeout", func(t *testing.T) {
		t.Parallel()

		binary := writeFixture(t, directory, "slow", "#!/bin/sh\nexec sleep 10\n", 0755)
		ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
		defer cancel()
		_, err := (suite{binary: binary}).lifecycleResult(ctx, "ps")
		require.ErrorIs(t, err, context.DeadlineExceeded, "error = %v, want timeout", err)
		require.Contains(t, err.Error(), "timed out", "error = %v, want timeout", err)
	})
	t.Run("start_failure", func(t *testing.T) {
		t.Parallel()

		_, err := (suite{binary: filepath.Join(directory, "missing")}).lifecycleResult(context.Background(), "ps")
		require.Error(t, err, "error = %v, want start failure", err)
		require.Contains(t, err.Error(), "ps", "error = %v, want start failure", err)
	})
}

func TestRunnerCancellation(t *testing.T) {
	t.Parallel()

	directory := t.TempDir()
	marker := filepath.Join(directory, "terminated")
	binary := writeFixture(
		t,
		directory,
		"child",
		"#!/bin/sh\ntrap 'echo stopped > \""+marker+"\"; exit 0' TERM\necho ready\nwhile :; do sleep 1; done\n",
		0755,
	)
	p := (suite{binary: binary, image: "unused"}).start(t, nil, nil)
	p.await(t, "ready\n")
	require.NoError(t, p.cmd.Cancel())
	p.wait(t).checkCode(t, 0)
	{
		_, err := os.Stat(marker)
		require.NoError(t, err, "child did not finish cleanup: %v", err)
	}
}

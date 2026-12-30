package cmd_test

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/exfly/bmc/cmd"

	"github.com/stretchr/testify/require"
)

// 假运行时通过文件模拟 runc 状态，不发送宿主 PID 信号。
func lifecycleRuntime(t *testing.T) string {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "runc")
	writeTestFile(t, bin, []byte(`#!/bin/sh
root=$2
op=$3
id=$(basename "$(dirname "$root")")
case "$op" in
run)
 mkdir -p "$root/$id"
 printf 1 > "$7"
 printf running > "$root/$id/status"
 if [ -f "$root/../block" ]; then
  while [ "$(cat "$root/$id/status")" = running ]; do sleep 0.02; done
 fi
 printf stopped > "$root/$id/status"
 printf workload
 exit 7;;
state)
 if [ ! -d "$root/$id" ]; then echo 'container does not exist' >&2; exit 1; fi
 if [ -f "$root/../state-fail" ]; then echo 'state unavailable' >&2; exit 1; fi
 printf '{"id":"%s","status":"%s"}' "$id" "$(cat "$root/$id/status")";;
kill)
 printf '%s\n' "$5" >> "$root/../signals"
 if [ "$5" = KILL ] || [ ! -f "$root/../ignore-term" ]; then printf stopped > "$root/$id/status"; fi;;
delete)
 if [ -f "$root/../delete-fail" ]; then echo 'delete failed' >&2; exit 1; fi
 rm -rf "$root/$id";;
esac
`))
	require.NoError(t, os.Chmod(bin, 0700))
	return bin
}

func lifecycleDeps(t *testing.T, block bool) cmd.RunDependencies {
	bin := lifecycleRuntime(t)
	return cmd.RunDependencies{Platform: "linux", Runtime: func(bundle string) (string, error) {
		if block {
			require.NoError(t, os.WriteFile(filepath.Join(bundle, "block"), nil, 0600))
		}
		return bin, nil
	}}
}

func lifecycleCLI(t *testing.T, deps cmd.RunDependencies, root, name string, args ...string) (string, error) {
	t.Helper()
	command := cmd.NewLifecycleCommand(name, deps)
	var out bytes.Buffer
	command.SetOut(&out)
	command.SetErr(&bytes.Buffer{})
	command.SetArgs(append([]string{"--data-root", root}, args...))
	err := command.Execute()
	return out.String(), err
}

func testDataRoot(t *testing.T) string {
	t.Helper()
	root := filepath.Join(t.TempDir(), "data")
	require.NoError(t, os.Mkdir(root, 0700))
	return root
}

func TestLifecycleRetainRemoveAndAutoRemove(t *testing.T) {
	t.Parallel()

	for _, auto := range []bool{false, true} {
		t.Run(strconv.FormatBool(auto), func(t *testing.T) {
			t.Parallel()

			root := testDataRoot(t)
			deps := lifecycleDeps(t, false)
			command := cmd.NewRunCommand(deps)
			args := []string{"--data-root", root}
			if auto {
				args = append(args, "--rm")
			}
			command.SetArgs(append(args, dockerArchive(t, `{"Cmd":["echo"]}`)))
			var out bytes.Buffer
			command.SetOut(&out)
			command.SetErr(&bytes.Buffer{})
			runErr := command.Execute()
			require.Equal(t, 7, cmd.ExitCode(runErr), "%v", runErr)
			require.Equal(t, "workload", out.String())
			got, err := lifecycleCLI(t, deps, root, "ps", "-aq")
			require.NoError(t, err)
			if auto {
				require.Empty(t, got)
				return
			}
			id := strings.TrimSpace(got)
			require.Len(t, id, 32)
			got, err = lifecycleCLI(t, deps, root, "ps", "-q")
			require.NoError(t, err)
			require.Empty(t, got)
			got, err = lifecycleCLI(t, deps, root, "ps", "-a")
			require.NoError(t, err)
			require.Contains(t, got, "exited")
			_, err = lifecycleCLI(t, deps, root, "stop", id)
			require.NoError(t, err)
			_, err = lifecycleCLI(t, deps, root, "rm", id)
			require.NoError(t, err)
			_, err = os.Stat(filepath.Join(root, id))
			require.True(t, os.IsNotExist(err))
		})
	}
}

func TestLifecycleStopAndConcurrentRemove(t *testing.T) {
	t.Parallel()

	for _, force := range []bool{false, true} {
		t.Run(strconv.FormatBool(force), func(t *testing.T) {
			t.Parallel()

			root := testDataRoot(t)
			deps := lifecycleDeps(t, true)
			original := deps.Runtime
			deps.Runtime = func(bundle string) (string, error) {
				bin, err := original(bundle)
				if force {
					require.NoError(t, os.WriteFile(filepath.Join(bundle, "ignore-term"), nil, 0600))
				}
				return bin, err
			}
			command := cmd.NewRunCommand(deps)
			command.SetOut(&bytes.Buffer{})
			command.SetErr(&bytes.Buffer{})
			command.SetArgs([]string{"--data-root", root, dockerArchive(t, `{"Cmd":["echo"]}`)})
			done := make(chan error, 1)
			go func() { done <- command.ExecuteContext(context.Background()) }()
			var id string
			require.Eventually(t, func() bool {
				entries, _ := os.ReadDir(root)
				for _, entry := range entries {
					if len(entry.Name()) == 32 {
						id = entry.Name()
						_, err := os.Stat(filepath.Join(root, id, "state", id, "status"))
						return err == nil
					}
				}
				return false
			}, 3*time.Second, 10*time.Millisecond)
			got, err := lifecycleCLI(t, deps, root, "ps", "-q")
			require.NoError(t, err)
			require.Equal(t, id+"\n", got)
			_, err = lifecycleCLI(t, deps, root, "rm", id)
			require.ErrorContains(t, err, "active")
			_, err = lifecycleCLI(t, deps, root, "stop", "-t", "0", id)
			require.NoError(t, err)
			require.Equal(t, 7, cmd.ExitCode(<-done))
			signals, err := os.ReadFile(filepath.Join(root, id, "signals"))
			require.NoError(t, err)
			require.True(t, strings.HasPrefix(string(signals), "TERM\n"))
			if force {
				require.Equal(t, "TERM\nKILL\n", string(signals))
			}
			_, err = lifecycleCLI(t, deps, root, "rm", id)
			require.NoError(t, err)
		})
	}
}

func TestLifecycleStopEachIDGetsFullTimeout(t *testing.T) {
	t.Parallel()

	synctest.Test(t, func(t *testing.T) {
		root := testDataRoot(t)
		var ids []string
		for range 3 {
			bundle, lease, err := cmd.NewContainer(root)
			require.NoError(t, err)
			require.NoError(t, lease.Close())
			id := filepath.Base(bundle)
			ids = append(ids, id)
			require.NoError(t, cmd.WriteMetadata(bundle, cmd.ContainerMetadata{Version: 1, ID: id, Status: "running"}))
		}
		bin := fixedRuntime(t, `bundle=${2%/state}
case "$3" in
kill)
 touch "$bundle/$5"
 if [ "$5" = KILL ]; then touch "$bundle/stopped"; fi;;
state)
 status=running
 if [ -f "$bundle/stopped" ]; then status=stopped; fi
 printf '{"id":"%s","status":"%s"}' "$4" "$status";;
esac
`)
		deps := cmd.RunDependencies{Runtime: func(string) (string, error) { return bin, nil }}
		done := make(chan error, 1)
		defer func() { <-done }()
		var out string
		start := time.Now()
		go func() {
			var err error
			out, err = lifecycleCLI(t, deps, root, "stop", append([]string{"-t", "8"}, ids...)...)
			done <- err
			close(done)
		}()
		for _, id := range ids {
			synctest.Wait()
			require.FileExists(t, filepath.Join(root, id, "TERM"))
			require.NoFileExists(t, filepath.Join(root, id, "KILL"))
			time.Sleep(8*time.Second - time.Nanosecond)
			synctest.Wait()
			require.NoFileExists(t, filepath.Join(root, id, "KILL"), "container %s lost TERM wait time", id)
			time.Sleep(time.Nanosecond)
			synctest.Wait()
			require.FileExists(t, filepath.Join(root, id, "KILL"))
			require.FileExists(t, filepath.Join(root, id, "stopped"))
		}
		require.NoError(t, <-done)
		require.Equal(t, strings.Join(ids, "\n")+"\n", out)
		require.Equal(t, 24*time.Second, time.Since(start))
	})
}

func TestLifecycleRejectsUnknownAndUnsafeData(t *testing.T) {
	t.Parallel()

	root := testDataRoot(t)
	deps := lifecycleDeps(t, false)
	for _, id := range []string{"../outside", "unknown", strings.Repeat("a", 32)} {
		_, err := lifecycleCLI(t, deps, root, "rm", id)
		require.Error(t, err)
	}
	unknown := filepath.Join(root, strings.Repeat("b", 32))
	require.NoError(t, os.Mkdir(unknown, 0700))
	require.NoError(t, os.WriteFile(filepath.Join(unknown, "keep"), nil, 0600))
	_, err := lifecycleCLI(t, deps, root, "rm", filepath.Base(unknown))
	require.Error(t, err)
	_, err = os.Stat(filepath.Join(unknown, "keep"))
	require.NoError(t, err)
	target := t.TempDir()
	link := filepath.Join(t.TempDir(), "link")
	require.NoError(t, os.Symlink(target, link))
	_, err = lifecycleCLI(t, deps, link, "ps")
	require.Error(t, err)
	_, err = lifecycleCLI(t, deps, root, "stop", "-t", "-1", strings.Repeat("a", 32))
	require.Error(t, err)
}

package cmd_test

import (
	"bytes"
	"context"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/exfly/bmc/cmd"

	"github.com/stretchr/testify/require"
)

func TestFileExistsStatError(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "loop")
	require.NoError(t, os.Symlink(path, path))
	require.False(t, cmd.FileExists(path))
}

func TestFileExists(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	path := filepath.Join(dir, "file")
	require.False(t, cmd.FileExists(path))
	require.False(t, cmd.FileExists(dir))
	require.NoError(t, os.WriteFile(path, nil, 0600))
	require.True(t, cmd.FileExists(path))
}

func TestExecCommands(t *testing.T) {
	var logs bytes.Buffer
	oldLog := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&logs, nil)))
	t.Cleanup(func() { slog.SetDefault(oldLog) })
	t.Setenv("DEBUG", "exec_cmd")
	t.Setenv("BMC_TEST_LOG_SENTINEL", "safe-test-marker")
	t.Cleanup(func() {
		require.NotContains(t, logs.String(), "BMC_TEST_LOG_SENTINEL")
		require.NotContains(t, logs.String(), "safe-test-marker")
	})
	ctx := context.Background()
	t.Setenv("BMC_TEST_VALUE", "kept")
	out, err := cmd.ExecCmd(ctx, "/bin/sh", "-c", `printf '%s:%s' "$BMC_TEST_VALUE" "$1"`, "test", "a b")
	require.NoError(t, err)
	require.Equal(t, "kept:a b", out)
	require.Contains(t, logs.String(), "level=INFO")
	require.Contains(t, logs.String(), "[DEBUG] /bin/sh -c")
	out, err = cmd.ExecCmd(ctx, "/bin/sh", "-c", "exit 7")
	require.Error(t, err)
	require.Empty(t, out)
	_, err = cmd.ExecCmd(ctx, filepath.Join(t.TempDir(), "missing"))
	require.Error(t, err)
	cancelled, cancel := context.WithCancel(ctx)
	cancel()
	_, err = cmd.ExecCmd(cancelled, "/bin/sh", "-c", "exit 0")
	require.ErrorIs(t, err, context.Canceled)
	dir := t.TempDir()
	require.NoError(
		t,
		cmd.ExecCmdInteract(ctx, dir, "/bin/sh", "-c", `printf '%s' "$BMC_TEST_VALUE" > value; pwd > cwd`),
	)
	require.Contains(t, logs.String(), "> value; pwd > cwd")
	value, err := os.ReadFile(filepath.Join(dir, "value"))
	require.NoError(t, err)
	require.Equal(t, "kept", string(value))
	cwd, err := os.ReadFile(filepath.Join(dir, "cwd"))
	require.NoError(t, err)
	actual, err := filepath.EvalSymlinks(strings.TrimSpace(string(cwd)))
	require.NoError(t, err)
	expected, err := filepath.EvalSymlinks(dir)
	require.NoError(t, err)
	require.Equal(t, expected, actual)
	require.Error(t, cmd.ExecCmdInteract(ctx, dir, "/bin/sh", "-c", "exit 9"))
	require.Error(t, cmd.ExecCmdInteract(ctx, filepath.Join(dir, "missing"), "/bin/sh"))
	require.ErrorIs(t, cmd.ExecCmdInteract(cancelled, dir, "/bin/sh"), context.Canceled)
}

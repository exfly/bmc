package cmd_test

import (
	"bytes"
	"context"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"github.com/exfly/bmc/cmd"

	"github.com/samber/oops"
	"github.com/spf13/cobra"
	"github.com/stretchr/testify/require"
)

func TestOopsCreatedErrors(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name    string
		call    func() error
		message string
	}{
		{"mount", func() error { _, err := cmd.StringToMount("type=tmpfs"); return err }, "only bind mounts are supported"},
		{"run", func() error {
			command := cmd.NewRunCommand(cmd.RunDependencies{Platform: "unsupported"})
			return command.RunE(command, []string{"image.tar"})
		}, "bmc run requires Linux"},
		{"lifecycle", func() error { _, err := cmd.LockDataRoot("relative"); return err }, "--data-root must be absolute"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			err := tc.call()
			require.EqualError(t, err, tc.message)
			var detailed oops.OopsError
			require.ErrorAs(t, err, &detailed)
		})
	}
}

func TestOopsWrappedCauses(t *testing.T) {
	t.Parallel()

	missing := filepath.Join(t.TempDir(), "missing")
	for _, tc := range []struct {
		name string
		call func() error
	}{
		{"exec", func() error { _, err := cmd.ExecCmd(context.Background(), missing); return err }},
		{"interactive", func() error { return cmd.ExecCmdInteract(context.Background(), t.TempDir(), missing) }},
		{"image", func() error { _, err := cmd.LoadImage(context.Background(), missing, t.TempDir()); return err }},
		{"runtime", func() error {
			return cmd.RunRuntime(context.Background(), t.TempDir(), missing, false, false, &bytes.Buffer{}, &bytes.Buffer{}, nil)
		}},
		{"env", func() error { _, err := cmd.MergeEnv(nil, []string{missing}, nil); return err }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			err := tc.call()
			var detailed oops.OopsError
			require.ErrorAs(t, err, &detailed)
			require.Error(t, errors.Unwrap(detailed))
			require.ErrorIs(t, err, os.ErrNotExist)
			var pathErr *os.PathError
			require.ErrorAs(t, err, &pathErr)
			require.Equal(t, missing, pathErr.Path)
			require.ErrorIs(t, err, pathErr)
		})
	}
	bin := fixedRuntime(t, "exit 23")
	_, err := cmd.RuntimeCommand(context.Background(), bin, t.TempDir(), "state", "test")
	var detailed oops.OopsError
	require.ErrorAs(t, err, &detailed)
	var status *exec.ExitError
	require.ErrorAs(t, err, &status)
	require.Equal(t, 23, status.ExitCode())
	require.ErrorIs(t, err, status)
	require.EqualError(t, err, "runc state: exit status 23: ")
}

func TestOopsCLIPrintsErrorOnce(t *testing.T) {
	t.Parallel()

	root := &cobra.Command{Use: "bmc"}
	root.AddCommand(cmd.NewRunCommand(cmd.RunDependencies{Platform: "unsupported"}))
	var output bytes.Buffer
	root.SetOut(&output)
	root.SetErr(&output)
	root.SetArgs([]string{"run", "image.tar"})
	err := root.Execute()
	var detailed oops.OopsError
	require.ErrorAs(t, err, &detailed)
	require.Equal(t, 125, cmd.ExitCode(err))
	require.Equal(t, "Error: bmc run requires Linux\n", output.String())
	require.Equal(t, 1, strings.Count(output.String(), err.Error()))
}

func TestOopsExitCodesAndConcurrentRemoval(t *testing.T) {
	t.Parallel()

	for _, code := range []int{7, 125, 126, 127, 143} {
		t.Run(strconv.Itoa(code), func(t *testing.T) {
			t.Parallel()

			status := cmd.NewExitStatusError(code)
			err := oops.Errorf("workload: %w", status)
			require.Equal(t, code, cmd.ExitCode(err))
			var got *cmd.ExitStatusError
			require.ErrorAs(t, err, &got)
			require.Same(t, status, got)
			require.ErrorIs(t, err, status)
			root, bundle, bin := stoppedFixture(t)
			require.NoError(t, os.RemoveAll(bundle))
			_, missing := cmd.ReadMetadata(root, filepath.Base(bundle))
			require.ErrorIs(t, missing, os.ErrNotExist)
			require.ErrorIs(t, cmd.FinishContainer(root, bundle, bin, true, err), err)
		})
	}
}

func TestOopsCleanupErrorTakesPriority(t *testing.T) {
	t.Parallel()

	root, bundle, bin := stoppedFixture(t)
	fixtureFile(t, bundle, "state-fail", "")
	workload := cmd.NewExitStatusError(7)
	err := cmd.FinishContainer(root, bundle, bin, true, workload)
	var detailed oops.OopsError
	require.ErrorAs(t, err, &detailed)
	require.NotErrorIs(t, err, workload)
	require.ErrorContains(t, err, "state unavailable")
	require.Equal(t, 125, cmd.ExitCode(err))
	_, statErr := os.Stat(bundle)
	require.NoError(t, statErr)
}

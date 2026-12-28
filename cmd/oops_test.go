package cmd

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/samber/oops"
	"github.com/spf13/cobra"
	"github.com/stretchr/testify/require"
)

func TestOopsCreatedErrors(t *testing.T) {
	for _, tc := range []struct {
		name    string
		call    func() error
		message string
	}{
		{"mount", func() error { _, err := stringToMount("type=tmpfs"); return err }, "only bind mounts are supported"},
		{"run", func() error {
			command := newRunCommand(runDependencies{platform: "unsupported"})
			return command.RunE(command, []string{"image.tar"})
		}, "bmc run requires Linux"},
		{"lifecycle", func() error { _, err := lockDataRoot("relative"); return err }, "--data-root must be absolute"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := tc.call()
			require.EqualError(t, err, tc.message)
			var detailed oops.OopsError
			require.ErrorAs(t, err, &detailed)
		})
	}
}

func TestOopsWrappedCauses(t *testing.T) {
	missing := filepath.Join(t.TempDir(), "missing")
	for _, tc := range []struct {
		name string
		call func() error
	}{
		{"exec", func() error { _, err := execCmd(context.Background(), missing); return err }},
		{"interactive", func() error { return execCmdInteract(context.Background(), t.TempDir(), missing) }},
		{"image", func() error { _, err := loadImage(context.Background(), missing, t.TempDir()); return err }},
		{"runtime", func() error {
			return runRuntime(context.Background(), t.TempDir(), missing, false, false, &bytes.Buffer{}, &bytes.Buffer{}, nil)
		}},
		{"env", func() error { _, err := mergeEnv(nil, []string{missing}, nil); return err }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := tc.call()
			var detailed oops.OopsError
			require.ErrorAs(t, err, &detailed)
			require.NotNil(t, errors.Unwrap(detailed))
			require.ErrorIs(t, err, os.ErrNotExist)
			var pathErr *os.PathError
			require.ErrorAs(t, err, &pathErr)
			require.Equal(t, missing, pathErr.Path)
			require.ErrorIs(t, err, pathErr)
		})
	}
	bin := fixedRuntime(t, "exit 23")
	_, err := runtimeCommand(context.Background(), bin, t.TempDir(), "state", "test")
	var detailed oops.OopsError
	require.ErrorAs(t, err, &detailed)
	var status *exec.ExitError
	require.ErrorAs(t, err, &status)
	require.Equal(t, 23, status.ExitCode())
	require.ErrorIs(t, err, status)
	require.EqualError(t, err, "runc state: exit status 23: ")
}

func TestOopsCLIPrintsErrorOnce(t *testing.T) {
	root := &cobra.Command{Use: "bmc"}
	root.AddCommand(newRunCommand(runDependencies{platform: "unsupported"}))
	var output bytes.Buffer
	root.SetOut(&output)
	root.SetErr(&output)
	root.SetArgs([]string{"run", "image.tar"})
	err := root.Execute()
	var detailed oops.OopsError
	require.ErrorAs(t, err, &detailed)
	require.Equal(t, 125, exitCode(err))
	require.Equal(t, "Error: bmc run requires Linux\n", output.String())
	require.Equal(t, 1, strings.Count(output.String(), err.Error()))
}

func TestOopsExitCodesAndConcurrentRemoval(t *testing.T) {
	for _, code := range []int{7, 125, 126, 127, 143} {
		t.Run(fmt.Sprint(code), func(t *testing.T) {
			status := &exitStatus{code: code}
			err := oops.Errorf("workload: %w", status)
			require.Equal(t, code, exitCode(err))
			var got *exitStatus
			require.ErrorAs(t, err, &got)
			require.Same(t, status, got)
			require.ErrorIs(t, err, status)
			root, bundle, bin := stoppedFixture(t)
			require.NoError(t, os.RemoveAll(bundle))
			_, missing := readMetadata(root, filepath.Base(bundle))
			require.True(t, os.IsNotExist(missing))
			require.ErrorIs(t, finishContainer(root, bundle, bin, true, err), err)
		})
	}
}

func TestOopsCleanupErrorTakesPriority(t *testing.T) {
	root, bundle, bin := stoppedFixture(t)
	fixtureFile(t, bundle, "state-fail", "")
	workload := &exitStatus{code: 7}
	err := finishContainer(root, bundle, bin, true, workload)
	var detailed oops.OopsError
	require.ErrorAs(t, err, &detailed)
	require.NotErrorIs(t, err, workload)
	require.ErrorContains(t, err, "state unavailable")
	require.Equal(t, 125, exitCode(err))
	_, statErr := os.Stat(bundle)
	require.NoError(t, statErr)
}

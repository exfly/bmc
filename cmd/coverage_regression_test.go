package cmd_test

import (
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"testing"

	"github.com/stretchr/testify/require"
	"golang.org/x/term"

	"github.com/exfly/bmc/cmd"
)

func TestSpecConsoleFailureDoesNotWriteConfig(t *testing.T) {
	t.Parallel()

	if term.IsTerminal(int(os.Stdin.Fd())) {
		t.Skip("requires non-terminal stdin")
	}
	bundle, image := specFixture(t)
	err := cmd.WriteSpec(bundle, image, cmd.RunOptions{Interactive: true, Terminal: true}, nil)
	require.ErrorContains(t, err, "read terminal size")
	require.NoFileExists(t, filepath.Join(bundle, "config.json"))
}

func TestRuntimeMissingBundleIsStartupFailure(t *testing.T) {
	t.Parallel()

	bundle := t.TempDir()
	bin := fixedRuntime(t, "rmdir -- \"$PWD\" || exit 2\nexit 7\n")
	err := cmd.RunRuntime(t.Context(), bundle, bin, false, false, io.Discard, io.Discard, nil)
	require.ErrorContains(t, err, "container failed to start")
	var status *exec.ExitError
	require.ErrorAs(t, err, &status)
	require.Equal(t, 7, status.ExitCode())
	require.Equal(t, 125, cmd.ExitCode(err))
	require.NoDirExists(t, bundle)
}

func TestRuntimeOutputFailureIsNotContainerExit(t *testing.T) {
	t.Parallel()

	output, err := os.Open(os.DevNull)
	require.NoError(t, err)
	t.Cleanup(func() { _ = output.Close() })
	bin := fixedRuntime(t, "printf 'output'\n")
	err = cmd.RunRuntime(t.Context(), t.TempDir(), bin, false, false, struct{ io.Writer }{output}, io.Discard, nil)
	require.ErrorContains(t, err, "wait for runtime")
	require.ErrorIs(t, err, syscall.EBADF)
	require.Equal(t, 125, cmd.ExitCode(err))
}

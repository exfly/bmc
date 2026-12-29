package cmd

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/exfly/bmc/pkg/errors"

	"github.com/creack/pty"
	"github.com/stretchr/testify/require"
)

func TestPrintError(t *testing.T) {
	t.Parallel()
	for _, err := range []error{errors.New("plain message"), errors.Wrap(errors.New("safe message"))} {
		var output bytes.Buffer
		printError(&output, err)
		require.Contains(t, output.String(), err.Error()+"\n")
		require.NotContains(t, output.String(), "private-context-marker")
	}
}

func TestRuntimeRestoreWarning(t *testing.T) {
	if os.Getenv("BMC_RESTORE_HELPER") == "1" {
		var output bytes.Buffer
		command := exec.CommandContext(t.Context(), "/usr/bin/true")
		command.Stderr = &output
		_, _, cleanup, err := configureRuntimeConsole(command, true, true)
		require.NoError(t, err)
		require.NoError(t, os.Stdin.Close())
		cleanup()
		require.Contains(t, output.String(), "restore terminal:")
		require.Contains(t, output.String(), "cmd/runtime.go:")
		return
	}
	t.Parallel()
	master, slave, err := pty.Open()
	require.NoError(t, err)
	t.Cleanup(func() { _ = master.Close(); _ = slave.Close() })
	command := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestRuntimeRestoreWarning$")
	command.Stdin = slave
	command.Env = append(os.Environ(), "BMC_RESTORE_HELPER=1")
	output, err := command.CombinedOutput()
	require.NoError(t, err, string(output))
}

func TestRuntimeExitResult(t *testing.T) {
	t.Parallel()
	for _, state := range []string{"missing", "present", "outside symlink"} {
		t.Run(state, func(t *testing.T) {
			t.Parallel()
			bundle := t.TempDir()
			switch state {
			case "present":
				require.NoError(t, os.WriteFile(filepath.Join(bundle, "init.pid"), []byte("123"), 0600))
			case "outside symlink":
				outside := filepath.Join(t.TempDir(), "pid")
				require.NoError(t, os.WriteFile(outside, []byte("123"), 0600))
				require.NoError(t, os.Symlink(outside, filepath.Join(bundle, "init.pid")))
			}
			processErr := exec.CommandContext(t.Context(), "/bin/sh", "-c", "exit 7").Run()
			require.Error(t, processErr)
			result := runtimeExitResult(processErr, bundle)
			if state == "present" {
				require.Equal(t, 7, exitCode(result))
				return
			}
			require.ErrorContains(t, result, "container failed to start")
		})
	}
}

package cmd

import (
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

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

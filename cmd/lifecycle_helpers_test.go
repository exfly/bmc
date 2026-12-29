package cmd_test

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/exfly/bmc/cmd"

	"github.com/spf13/cobra"
	"github.com/stretchr/testify/require"
)

func newTestRunCommand(t *testing.T, deps cmd.RunDependencies) *cobra.Command {
	t.Helper()
	command := cmd.NewRunCommand(deps)
	require.NoError(t, command.Flags().Set("data-root", testDataRoot(t)))
	return command
}

func successfulRuntime(t *testing.T) string {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "runtime")
	writeTestFile(
		t,
		bin,
		[]byte("#!/bin/sh\nif [ \"$3\" = state ]; then echo 'container does not exist' >&2; exit 1; fi\nexit 0\n"),
	)
	require.NoError(t, os.Chmod(bin, 0700))
	return bin
}

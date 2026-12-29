package main_test

import (
	"os/exec"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestMainHelp(t *testing.T) {
	t.Parallel()
	command := exec.CommandContext(t.Context(), "go", "run", ".", "--help")
	output, err := command.CombinedOutput()
	require.NoError(t, err, string(output))
	require.Contains(t, string(output), "Usage:")
}

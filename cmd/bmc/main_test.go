package main

import (
	"os"
	"os/exec"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestMain(m *testing.M) {
	if os.Getenv("BMC_TEST_MAIN_HELP") == "1" {
		main()
		return
	}
	os.Exit(m.Run())
}

func TestMainHelp(t *testing.T) {
	t.Parallel()
	command := exec.CommandContext(t.Context(), os.Args[0], "--help")
	command.Env = append(os.Environ(), "BMC_TEST_MAIN_HELP=1")
	output, err := command.CombinedOutput()
	require.NoError(t, err, string(output))
	require.Contains(t, string(output), "Usage:")
	require.Contains(t, string(output), "bmc [command]")
}

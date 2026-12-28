package cmd

import (
	"bytes"
	"log"
	"os"
	"os/exec"
	"testing"

	"github.com/exfly/bmc"
	"github.com/stretchr/testify/require"
)

func TestRootPreRun(t *testing.T) {
	var output bytes.Buffer
	old := log.Writer()
	log.SetOutput(&output)
	t.Cleanup(func() { log.SetOutput(old) })
	require.NoError(t, rootCmd.PersistentPreRunE(rootCmd, nil))
	require.Contains(t, output.String(), bmc.Version)
	require.Equal(t, bmc.Version, rootCmd.Version)
}

func TestExecute(t *testing.T) {
	var output bytes.Buffer
	rootCmd.SetOut(&output)
	rootCmd.SetArgs([]string{"--help"})
	t.Cleanup(func() { rootCmd.SetOut(nil); rootCmd.SetArgs(nil) })
	Execute()
	require.Contains(t, output.String(), "bmc [command]")
	require.Contains(t, output.String(), "run")
}

func TestExecuteFailure(t *testing.T) {
	if os.Getenv("BMC_TEST_EXECUTE_FAILURE") == "1" {
		rootCmd.SetArgs([]string{"unknown-command"})
		Execute()
		return
	}
	process := exec.Command(os.Args[0], "-test.run=^TestExecuteFailure$")
	process.Env = append(os.Environ(), "BMC_TEST_EXECUTE_FAILURE=1")
	output, err := process.CombinedOutput()
	var exit *exec.ExitError
	require.ErrorAs(t, err, &exit)
	require.Equal(t, 1, exit.ExitCode())
	require.Contains(t, string(output), "unknown command")
}

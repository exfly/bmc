package cmd

import (
	"bytes"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/exfly/bmc"
	"github.com/spf13/cobra"
	"github.com/stretchr/testify/require"
)

func TestRootPreRun(t *testing.T) {
	var output bytes.Buffer
	old := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&output, nil)))
	t.Cleanup(func() { slog.SetDefault(old) })
	t.Setenv("BMC_TEST_LOG_SENTINEL", "safe-test-marker")
	require.NoError(t, rootCmd.PersistentPreRunE(rootCmd, nil))
	require.Contains(t, output.String(), "level=INFO")
	require.Contains(t, output.String(), bmc.Version)
	require.NotContains(t, output.String(), "BMC_TEST_LOG_SENTINEL")
	require.NotContains(t, output.String(), "safe-test-marker")
	require.Equal(t, bmc.Version, rootCmd.Version)
}

func TestRootPreRunStderr(t *testing.T) {
	if os.Getenv("BMC_TEST_ROOT_STDERR") == "1" {
		require.NoError(t, rootCmd.PersistentPreRunE(rootCmd, nil))
		return
	}
	t.Setenv("BMC_TEST_ROOT_STDERR", "1")
	process := exec.Command(os.Args[0], "-test.run=^TestRootPreRunStderr$")
	var stderr bytes.Buffer
	process.Stderr = &stderr
	stdout, err := process.Output()
	require.NoError(t, err)
	require.NotContains(t, string(stdout), bmc.Version)
	require.Contains(t, stderr.String(), "INFO "+bmc.Version)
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

func TestContainerExec(t *testing.T) {
	if os.Getenv("BMC_EXEC_HELPER") == "1" {
		os.Args = append([]string{"/.bmc-exec-test"}, os.Args[3:]...)
		Execute()
		return
	}
	directory := t.TempDir()
	blocked := filepath.Join(directory, "blocked")
	writeTestFile(t, blocked, []byte("fixture"))
	format := filepath.Join(directory, "format")
	writeTestFile(t, format, []byte("not executable\n"))
	require.NoError(t, os.Chmod(format, 0755))
	for _, tc := range []struct {
		name string
		args []string
		code int
	}{
		{"missing", []string{"/not/a/command"}, 127},
		{"path missing", []string{"bmc-no-such-command"}, 127},
		{"permission", []string{blocked}, 126},
		{"directory", []string{directory}, 126},
		{"format", []string{format}, 126},
		{"empty", nil, 127},
		{"argv", []string{"/bin/sh", "-c", `test "$1" = 'a b' && test "$2" = '' && exit 7`, "argv", "a b", ""}, 7},
	} {
		t.Run(tc.name, func(t *testing.T) {
			process := exec.Command(os.Args[0], append([]string{"-test.run=^TestContainerExec$", "--"}, tc.args...)...)
			process.Env = append(os.Environ(), "BMC_EXEC_HELPER=1")
			output, err := process.CombinedOutput()
			var status *exec.ExitError
			require.ErrorAs(t, err, &status, string(output))
			require.Equal(t, tc.code, status.ExitCode(), string(output))
		})
	}
}

func TestExecuteFailure(t *testing.T) {
	if mode := os.Getenv("BMC_TEST_EXECUTE_FAILURE"); mode != "" {
		if mode == "container" {
			rootCmd.AddCommand(&cobra.Command{Use: "exit-test", RunE: func(*cobra.Command, []string) error { return &exitStatus{code: 7} }})
			rootCmd.SetArgs([]string{"exit-test"})
		} else {
			rootCmd.SetArgs([]string{"unknown-command"})
		}
		Execute()
		return
	}
	for _, test := range []struct {
		mode    string
		code    int
		message string
	}{
		{"container", 7, "status 7"}, {"cli", 125, "unknown command"},
	} {
		t.Run(test.mode, func(t *testing.T) {
			process := exec.Command(os.Args[0], "-test.run=^TestExecuteFailure$")
			process.Env = append(os.Environ(), "BMC_TEST_EXECUTE_FAILURE="+test.mode)
			output, err := process.CombinedOutput()
			var exit *exec.ExitError
			require.ErrorAs(t, err, &exit)
			require.Equal(t, test.code, exit.ExitCode())
			require.Contains(t, string(output), test.message)
		})
	}
}

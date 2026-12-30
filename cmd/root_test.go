package cmd_test

import (
	"bytes"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/exfly/bmc/cmd"

	"github.com/spf13/cobra"
	"github.com/stretchr/testify/require"

	"github.com/exfly/bmc"
)

func TestRootPreRun(t *testing.T) {
	t.Parallel()
	var output bytes.Buffer
	rootCmd := cmd.NewRootCommand(slog.New(slog.NewTextHandler(&output, nil)))
	require.NoError(t, rootCmd.PersistentPreRunE(rootCmd, nil))
	require.Contains(t, output.String(), "level=INFO")
	require.Contains(t, output.String(), bmc.Version)
	require.Equal(t, bmc.Version, rootCmd.Version)
}

func TestRootPreRunStderr(t *testing.T) {
	t.Parallel()
	if os.Getenv("BMC_TEST_ROOT_STDERR") == "1" {
		require.Equal(t, "safe-test-marker", os.Getenv("BMC_TEST_LOG_SENTINEL"))
		rootCmd := cmd.NewRootCommand(slog.Default())
		require.NoError(t, rootCmd.PersistentPreRunE(rootCmd, nil))
		return
	}
	process := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestRootPreRunStderr$")
	process.Env = append(os.Environ(), "BMC_TEST_ROOT_STDERR=1", "BMC_TEST_LOG_SENTINEL=safe-test-marker")
	var stderr bytes.Buffer
	process.Stderr = &stderr
	stdout, err := process.Output()
	require.NoError(t, err)
	require.NotContains(t, string(stdout), bmc.Version)
	require.Contains(t, stderr.String(), "INFO "+bmc.Version)
	require.NotContains(t, string(stdout), "BMC_TEST_LOG_SENTINEL")
	require.NotContains(t, string(stdout), "safe-test-marker")
	require.NotContains(t, stderr.String(), "BMC_TEST_LOG_SENTINEL")
	require.NotContains(t, stderr.String(), "safe-test-marker")
}

func TestExecute(t *testing.T) {
	t.Parallel()
	var output bytes.Buffer
	rootCmd := cmd.NewRootCommand(slog.Default())
	rootCmd.SetOut(&output)
	rootCmd.SetArgs([]string{"--help"})
	cmd.ExecuteCommand(rootCmd)
	require.Contains(t, output.String(), "bmc [command]")
	require.Contains(t, output.String(), "run")
}

func TestMain(m *testing.M) {
	if os.Getenv("BMC_EXEC_HELPER") == "1" {
		cmd.Execute()
		return
	}
	os.Exit(m.Run())
}

func TestContainerExec(t *testing.T) {
	t.Parallel()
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
			t.Parallel()
			process := exec.CommandContext(t.Context(), os.Args[0])
			process.Args = append([]string{"/.bmc-exec-test"}, tc.args...)
			process.Env = append(os.Environ(), "BMC_EXEC_HELPER=1")
			output, err := process.CombinedOutput()
			var status *exec.ExitError
			require.ErrorAs(t, err, &status, string(output))
			require.Equal(t, tc.code, status.ExitCode(), string(output))
			if tc.name != "argv" {
				require.Contains(t, string(output), "cmd/exec.go:")
				require.Contains(t, string(output), "execContainer")
			}
		})
	}
}

func TestExecuteFailure(t *testing.T) {
	t.Parallel()
	if mode := os.Getenv("BMC_TEST_EXECUTE_FAILURE"); mode != "" {
		rootCmd := cmd.NewRootCommand(slog.Default())
		switch mode {
		case "container":
			rootCmd.AddCommand(
				&cobra.Command{
					Use:  "exit-test",
					RunE: func(*cobra.Command, []string) error { return cmd.NewExitStatusError(7) },
				},
			)
			rootCmd.SetArgs([]string{"exit-test"})
		case "business":
			rootCmd = &cobra.Command{Use: "bmc"}
			rootCmd.AddCommand(cmd.NewRunCommand(cmd.RunDependencies{Platform: "linux"}))
			rootCmd.SetArgs([]string{
				"run", "--data-root", os.Getenv("BMC_TEST_DATA_ROOT"), "/missing-image.tar", "private-argument-marker",
			})
		default:
			rootCmd.SetArgs([]string{"unknown-command"})
		}
		cmd.ExecuteCommand(rootCmd)
		return
	}
	for _, test := range []struct {
		mode    string
		code    int
		message string
	}{
		{"container", 7, "status 7"}, {"cli", 125, "unknown command"},
		{"business", 125, "open Docker save archive"},
	} {
		t.Run(test.mode, func(t *testing.T) {
			t.Parallel()
			process := exec.CommandContext(t.Context(), os.Args[0], "-test.run=^TestExecuteFailure$")
			process.Env = append(os.Environ(),
				"BMC_TEST_EXECUTE_FAILURE="+test.mode, "BMC_TEST_SECRET=private-environment-marker",
				"BMC_TEST_DATA_ROOT="+filepath.Join(t.TempDir(), "data"),
			)
			output, err := process.CombinedOutput()
			var exit *exec.ExitError
			require.ErrorAs(t, err, &exit)
			require.Equal(t, test.code, exit.ExitCode())
			require.Contains(t, string(output), test.message)
			require.Contains(t, string(output), "cmd/root.go:")
			require.Contains(t, string(output), "execute()")
			require.NotContains(t, string(output), "private-environment-marker")
			require.NotContains(t, string(output), "private-argument-marker")
			if test.mode == "business" {
				require.Contains(t, string(output), "cmd/image.go:")
				require.Contains(t, string(output), "loadImage()")
			}
		})
	}
}

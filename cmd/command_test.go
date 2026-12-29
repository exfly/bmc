package cmd_test

import (
	"context"
	"embed"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"github.com/exfly/bmc/cmd"

	"github.com/stretchr/testify/require"

	"github.com/exfly/bmc"
)

func TestExtractRuntime(t *testing.T) {
	t.Parallel()

	bundle := t.TempDir()
	bin, err := cmd.ExtractRuntime(bundle)
	require.NoError(t, err)
	require.True(t, filepath.IsAbs(bin))
	raw, err := os.ReadFile(bin)
	require.NoError(t, err)
	expected, err := bmc.BinDataFs.ReadFile("bin/runc")
	require.NoError(t, err)
	require.Equal(t, expected, raw)
	info, err := os.Stat(bin)
	require.NoError(t, err)
	require.Equal(t, os.FileMode(0700), info.Mode().Perm())
	_, err = cmd.ExtractRuntime(filepath.Join(bundle, "missing"))
	require.Error(t, err)
}

func TestExtractRuntimeMissingEmbeddedFile(t *testing.T) {
	t.Parallel()
	bin, err := cmd.ExtractRuntimeData(t.TempDir(), embed.FS{})
	require.EqualError(t, err, "read embedded runtime: open bin/runc: file does not exist")
	require.Empty(t, bin)
}

func TestWriteSpecMissingEmbeddedFile(t *testing.T) {
	t.Parallel()
	_, err := cmd.ReadSpecConfig(embed.FS{})
	require.EqualError(t, err, "open config.json: file does not exist")
}

func TestRunRuntimeInjectionErrors(t *testing.T) {
	t.Parallel()

	archive := dockerArchive(t, `{"Cmd":["echo"]}`)
	command := newTestRunCommand(
		t,
		cmd.RunDependencies{
			Platform: "linux",
			Runtime:  func(_ string) (string, error) { return "relative-runc", nil },
		},
	)
	command.SetArgs([]string{"--network=host", archive})
	require.ErrorContains(t, command.Execute(), "absolute")
	command = newTestRunCommand(t, cmd.RunDependencies{Platform: "linux"})
	command.SetArgs([]string{"--network=host", filepath.Join(t.TempDir(), "missing")})
	require.Error(t, command.ExecuteContext(context.Background()))
}

func TestRunBoundaryErrors(t *testing.T) {
	t.Parallel()

	archive := dockerArchive(t, `{"Cmd":["echo"]}`)
	for _, name := range []string{"default platform", "tty without terminal", "temporary directory", "runtime extraction", "runtime failure"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			deps := cmd.RunDependencies{Platform: "linux"}
			args := []string{"--network=host", archive}
			switch name {
			case "default platform":
				deps.Platform = ""
				if runtime.GOOS == "linux" {
					args = append([]string{"--data-root", archive}, args...)
				}
			case "tty without terminal":
				if cmd.StdinIsTerminal() {
					t.Skip("requires non-terminal test stdin")
				}
				args = []string{"--network=host", "-it", archive}
			case "temporary directory":
				args = append([]string{"--data-root", archive}, args...)
			case "runtime extraction":
			case "runtime failure":
				deps.Runtime = func(string) (string, error) { return "", errors.New("runtime unavailable") }
			}
			command := newTestRunCommand(t, deps)
			command.SetArgs(args)
			err := command.Execute()
			require.Error(t, err)
		})
	}
}

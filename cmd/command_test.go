package cmd

import (
	"context"
	"embed"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"github.com/exfly/bmc"
	"github.com/stretchr/testify/require"
)

func TestExtractRuntime(t *testing.T) {
	bundle := t.TempDir()
	bin, err := extractRuntime(bundle)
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
	_, err = extractRuntime(filepath.Join(bundle, "missing"))
	require.Error(t, err)
}

func TestExtractRuntimeMissingEmbeddedFile(t *testing.T) {
	original := bmc.BinDataFs
	t.Cleanup(func() { bmc.BinDataFs = original })
	bmc.BinDataFs = embed.FS{}

	bin, err := extractRuntime(t.TempDir())
	require.EqualError(t, err, "read embedded runtime: open bin/runc: file does not exist")
	require.Empty(t, bin)
}

func TestWriteSpecMissingEmbeddedFile(t *testing.T) {
	original := bmc.BinDataFs
	t.Cleanup(func() { bmc.BinDataFs = original })
	bmc.BinDataFs = embed.FS{}

	bundle, image := specFixture(t)
	require.EqualError(t, writeSpec(bundle, image, runOptions{}, nil), "open config.json: file does not exist")
}

func TestRunRuntimeInjectionErrors(t *testing.T) {
	archive := dockerArchive(t, `{"Cmd":["echo"]}`)
	command := newTestRunCommand(t, runDependencies{platform: "linux", runtime: func(bundle string) (string, error) { return "relative-runc", nil }})
	command.SetArgs([]string{"--network=host", archive})
	require.ErrorContains(t, command.Execute(), "absolute")
	command = newTestRunCommand(t, runDependencies{platform: "linux"})
	command.SetArgs([]string{"--network=host", filepath.Join(t.TempDir(), "missing")})
	require.Error(t, command.ExecuteContext(context.Background()))
}

func TestRunBoundaryErrors(t *testing.T) {
	archive := dockerArchive(t, `{"Cmd":["echo"]}`)
	for _, name := range []string{"default platform", "tty without terminal", "temporary directory", "runtime extraction", "runtime failure"} {
		t.Run(name, func(t *testing.T) {
			deps := runDependencies{platform: "linux"}
			args := []string{"--network=host", archive}
			switch name {
			case "default platform":
				deps.platform = ""
				if runtime.GOOS == "linux" {
					args = append([]string{"--data-root", archive}, args...)
				}
			case "tty without terminal":
				if stdinIsTerminal() {
					t.Skip("requires non-terminal test stdin")
				}
				args = []string{"--network=host", "-it", archive}
			case "temporary directory":
				args = append([]string{"--data-root", archive}, args...)
			case "runtime extraction":
			case "runtime failure":
				deps.runtime = func(string) (string, error) { return "", errors.New("runtime unavailable") }
			}
			command := newTestRunCommand(t, deps)
			command.SetArgs(args)
			err := command.Execute()
			if name == "runtime extraction" {
				require.Error(t, err)
			} else {
				require.Error(t, err)
			}
		})
	}
}

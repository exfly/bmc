package cmd

import (
	"context"
	"io"
	"log"
	"os"
	"path/filepath"
	"testing"

	"github.com/exfly/bmc"
	"github.com/spf13/cobra"
	"github.com/stretchr/testify/require"
)

func runSettings(t *testing.T) {
	t.Helper()
	oldFrom, oldTo, oldRootfs, oldID, oldRaw, oldTerminal, oldMounts := runFromTar, runToDir, runRootfs, runContainerID, runRawCmd, runTerminal, runMounts
	oldLog := log.Writer()
	log.SetOutput(io.Discard)
	t.Setenv("PATH", os.Getenv("PATH"))
	runToDir, runRootfs, runContainerID, runRawCmd, runTerminal, runMounts = t.TempDir(), false, "test-container", "sh -c echo", false, nil
	t.Cleanup(func() {
		runFromTar, runToDir, runRootfs, runContainerID, runRawCmd, runTerminal, runMounts = oldFrom, oldTo, oldRootfs, oldID, oldRaw, oldTerminal, oldMounts
		log.SetOutput(oldLog)
	})
}

func callRun(ctx context.Context) error {
	command := &cobra.Command{}
	command.SetContext(ctx)
	return runCmd.RunE(command, nil)
}

func fakeRuntime(t *testing.T, script string) {
	t.Helper()
	path := filepath.Join(runToDir, "runc")
	writeTestFile(t, path, []byte("#!/bin/sh\n"+script+"\n"))
	require.NoError(t, os.Chmod(path, 0700))
}

func imageArchive(t *testing.T) string {
	t.Helper()
	_, from, _ := rootfsFixture(t)
	files := map[string]string{}
	for _, name := range []string{"manifest.json", "image.json", "layer.tar"} {
		raw, err := os.ReadFile(filepath.Join(from, name))
		require.NoError(t, err)
		files[name] = string(raw)
	}
	path := filepath.Join(t.TempDir(), "image.tar")
	writeTestTar(t, path, files)
	return path
}

func TestRunExistingRuntime(t *testing.T) {
	runSettings(t)
	fakeRuntime(t, `printf '%s\n' "$@" > invocation`)
	require.NoError(t, callRun(context.Background()))
	raw, err := os.ReadFile(filepath.Join(runToDir, "invocation"))
	require.NoError(t, err)
	require.Equal(t, "run\ntest-container\n", string(raw))
	require.Equal(t, runToDir, os.Getenv("PATH"))
	_, err = os.Stat(filepath.Join(runToDir, "origin"))
	require.True(t, os.IsNotExist(err))
}

func TestRunBuildRootfs(t *testing.T) {
	runSettings(t)
	runFromTar, runRootfs, runTerminal, runMounts = imageArchive(t), true, true, []string{"type=bind,src=/host,target=/app"}
	fakeRuntime(t, "exit 0")
	require.NoError(t, callRun(context.Background()))
	raw, err := os.ReadFile(filepath.Join(runToDir, "config.json"))
	require.NoError(t, err)
	require.Contains(t, string(raw), `"terminal":true`)
	require.Contains(t, string(raw), `"source":"/host"`)
}

func TestRunExtractRuntimeWithoutExecuting(t *testing.T) {
	runSettings(t)
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	require.ErrorIs(t, callRun(ctx), context.Canceled)
	raw, err := os.ReadFile(filepath.Join(runToDir, "runc"))
	require.NoError(t, err)
	expected, err := bmc.BinDataFs.ReadFile("bin/runc")
	require.NoError(t, err)
	require.Equal(t, expected, raw)
	info, err := os.Stat(filepath.Join(runToDir, "runc"))
	require.NoError(t, err)
	require.Equal(t, os.FileMode(0711), info.Mode().Perm())
}

func TestRunErrors(t *testing.T) {
	for _, name := range []string{"archive", "mount", "rootfs", "runtime write", "runtime exit"} {
		t.Run(name, func(t *testing.T) {
			runSettings(t)
			switch name {
			case "archive":
				runRootfs, runFromTar = true, filepath.Join(t.TempDir(), "missing.tar")
			case "mount":
				runRootfs, runFromTar, runMounts = true, imageArchive(t), []string{"source"}
			case "rootfs":
				runRootfs = true
				runFromTar = filepath.Join(t.TempDir(), "invalid-image.tar")
				writeTestTar(t, runFromTar, map[string]string{"manifest.json": "{"})
			case "runtime write":
				runToDir = filepath.Join(runToDir, "missing")
			case "runtime exit":
				fakeRuntime(t, "exit 7")
			}
			require.Error(t, callRun(context.Background()))
		})
	}
}

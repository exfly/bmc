package cmd_test

import (
	"context"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"github.com/exfly/bmc/cmd"

	spec "github.com/opencontainers/runtime-spec/specs-go"
	"github.com/stretchr/testify/require"
)

func TestRunStopsFlagsAtImage(t *testing.T) {
	t.Parallel()

	command := newTestRunCommand(t, cmd.RunDependencies{})
	require.NoError(t, command.ParseFlags([]string{"image.tar", "--cmd", "child", "", "--help"}))
	require.Equal(t, []string{"image.tar", "--cmd", "child", "", "--help"}, command.Flags().Args())
}

func testRun(t *testing.T, archive string, args ...string) (spec.Spec, error) {
	t.Helper()
	var result spec.Spec
	bin := successfulRuntime(t)
	deps := cmd.RunDependencies{Platform: "linux", Runtime: func(bundle string) (string, error) {
		info, err := os.Stat(bundle)
		require.NoError(t, err)
		require.Equal(t, os.FileMode(0700), info.Mode().Perm())
		raw, err := os.ReadFile(filepath.Join(bundle, "config.json"))
		require.NoError(t, err)
		require.NoError(t, json.Unmarshal(raw, &result))
		t.Cleanup(func() { _, errInner := os.Stat(bundle); require.True(t, os.IsNotExist(errInner)) })
		return bin, nil
	}}
	command := newTestRunCommand(t, deps)
	command.SetOut(io.Discard)
	command.SetErr(io.Discard)
	command.SetArgs(append([]string{"--rm"}, append(args, archive)...))
	return resultAfterExecute(command.ExecuteContext(context.Background()), &result)
}

func resultAfterExecute(err error, result *spec.Spec) (spec.Spec, error) { return *result, err }

func TestRunImageDefaultsAndOverrides(t *testing.T) {
	t.Parallel()

	archive := dockerArchive(
		t,
		`{"Entrypoint":["/bin/echo","prefix"],"Cmd":["default"],"Env":["VALUE=image","KEEP=yes"],"WorkingDir":"/app","User":"123:456"}`,
	)
	got, err := testRun(t, archive, "--network=host")
	require.NoError(t, err)
	require.Equal(t, []string{"/bin/echo", "prefix", "default"}, got.Process.Args[1:])
	require.Equal(t, "/app", got.Process.Cwd)
	require.EqualValues(t, 123, got.Process.User.UID)
	require.EqualValues(t, 456, got.Process.User.GID)
	require.Contains(t, got.Process.Env, "KEEP=yes")
	require.False(t, got.Process.Terminal)
	envFile := filepath.Join(t.TempDir(), "env")
	writeTestFile(t, envFile, []byte("# comment\nVALUE=file\nEMPTY=\n"))
	got, err = testRun(
		t,
		archive,
		"--network=host",
		"--entrypoint=/bin/echo",
		"--workdir=/tmp",
		"--user=7:8",
		"--env-file",
		envFile,
		"--env=VALUE=cli",
		"--read-only",
	)
	require.NoError(t, err)
	require.Equal(t, []string{"/bin/echo"}, got.Process.Args[1:])
	require.Contains(t, got.Process.Env, "VALUE=cli")
	require.Contains(t, got.Process.Env, "EMPTY=")
	require.Equal(t, "/tmp", got.Process.Cwd)
	require.EqualValues(t, 7, got.Process.User.UID)
	require.True(t, got.Root.Readonly)
}

func TestRunCommandKeepsArgv(t *testing.T) {
	t.Parallel()

	archive := dockerArchive(t, `{"Entrypoint":["/bin/echo"],"Cmd":["default"]}`)
	var got spec.Spec
	bin := successfulRuntime(t)
	command := newTestRunCommand(
		t,
		cmd.RunDependencies{Platform: "linux", Runtime: func(bundle string) (string, error) {
			raw, err := os.ReadFile(filepath.Join(bundle, "config.json"))
			require.NoError(t, err)
			require.NoError(t, json.Unmarshal(raw, &got))
			return bin, nil
		}},
	)
	command.SetArgs([]string{"--network=host", archive, "a b", "", "--env=child", "--help"})
	require.NoError(t, command.Execute())
	require.Equal(t, []string{"/bin/echo", "a b", "", "--env=child", "--help"}, got.Process.Args[1:])
	second := newTestRunCommand(t, cmd.RunDependencies{})
	require.False(t, second.Flags().Changed("network"))
	require.False(t, second.Flags().Changed("env"))
}

func TestRunHostNetwork(t *testing.T) {
	t.Parallel()

	archive := dockerArchive(t, `{"Cmd":["/bin/echo"]}`)
	for _, args := range [][]string{nil, {"--network=host"}} {
		name := "default"
		if len(args) > 0 {
			name = args[0]
		}
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			got, err := testRun(t, archive, args...)
			require.NoError(t, err)
			require.NotNil(t, got.Linux)
			for _, namespace := range got.Linux.Namespaces {
				require.NotEqual(t, spec.NetworkNamespace, namespace.Type)
			}
		})
	}
}

func TestRunRejectsUnsupportedNetwork(t *testing.T) {
	t.Parallel()

	archive := dockerArchive(t, `{"Cmd":["/bin/echo"]}`)
	for _, mode := range []string{"", "bridge", "none", "container:other", "invalid"} {
		t.Run(mode, func(t *testing.T) {
			t.Parallel()

			_, err := testRun(t, archive, "--network="+mode)
			require.EqualError(t, err, `unsupported network mode "`+mode+`": only host is supported (default)`)
		})
	}
}

func TestRunNetworkHelp(t *testing.T) {
	t.Parallel()

	flag := newTestRunCommand(t, cmd.RunDependencies{}).Flags().Lookup("network")
	require.Equal(t, "host", flag.DefValue)
	require.Equal(t, "Network mode (host only; no network isolation)", flag.Usage)
}

func TestRunRejectsUnsupported(t *testing.T) {
	t.Parallel()

	archive := dockerArchive(t, `{"Cmd":["/bin/echo"]}`)
	for _, args := range [][]string{{"--from=old"}, {"--cmd=sh"}, {"--build-rootfs"}, {"--to=/tmp"}, {"--terminal"}, {"--workdir=relative"}, {"--env==bad"}, {"--env-file=/not/a/file"}, {"--mount=type=tmpfs,target=/app"}, {"--volume=named:/app"}} {
		t.Run(args[0], func(t *testing.T) {
			t.Parallel()

			args = append([]string{"--network=host"}, args...)
			_, err := testRun(t, archive, args...)
			require.Error(t, err)
		})
	}
	command := newTestRunCommand(t, cmd.RunDependencies{Platform: runtime.GOOS})
	command.SetArgs([]string{"--network=host"})
	require.Error(t, command.Execute())
	err := testRunPlatform(t, archive, "darwin")
	require.EqualError(t, err, "bmc run requires Linux")
}

func testRunPlatform(t *testing.T, archive, platform string) error {
	t.Helper()
	command := newTestRunCommand(t, cmd.RunDependencies{Platform: platform})
	command.SetArgs([]string{"--network=host", archive})
	return command.Execute()
}

func TestRunMounts(t *testing.T) {
	t.Parallel()

	archive := dockerArchive(t, `{"Cmd":["/bin/echo"]}`)
	source := t.TempDir()
	got, err := testRun(t, archive, "--network=host", "--mount=type=bind,src="+source+",dst=/data,readonly")
	require.NoError(t, err)
	require.Contains(
		t,
		got.Mounts,
		spec.Mount{Type: "bind", Source: source, Destination: "/data", Options: []string{"rbind", "ro"}},
	)
	missing := filepath.Join(t.TempDir(), "new")
	_, err = testRun(t, archive, "--network=host", "--mount=type=bind,src="+missing+",dst=/data")
	require.Error(t, err)
	_, err = os.Stat(missing)
	require.True(t, os.IsNotExist(err))
	_, err = testRun(t, archive, "--network=host", "-v", missing+":/data:ro")
	require.NoError(t, err)
	info, err := os.Stat(missing)
	require.NoError(t, err)
	require.True(t, info.IsDir())
}

func TestRunDefersCommandResolutionToContainer(t *testing.T) {
	t.Parallel()

	for _, executable := range []string{"/missing", "/app/value"} {
		archive := dockerArchive(t, `{"Cmd":["`+executable+`"]}`)
		got, err := testRun(t, archive, "--network=host")
		require.NoError(t, err)
		require.Equal(t, []string{executable}, got.Process.Args[1:])
		require.Equal(t, "/", filepath.Dir(got.Process.Args[0]))
		require.Contains(t, filepath.Base(got.Process.Args[0]), ".bmc-exec-")
		self, err := os.Executable()
		require.NoError(t, err)
		require.Contains(
			t,
			got.Mounts,
			spec.Mount{Type: "bind", Source: self, Destination: got.Process.Args[0], Options: []string{"bind", "ro"}},
		)
	}
}

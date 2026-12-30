package cmd_test

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/exfly/bmc/cmd"

	"github.com/creack/pty"
	spec "github.com/opencontainers/runtime-spec/specs-go"
	"github.com/stretchr/testify/require"
)

func TestSpecConsoleSize(t *testing.T) {
	t.Parallel()

	master, slave, err := pty.Open()
	require.NoError(t, err)
	t.Cleanup(func() { _ = master.Close(); _ = slave.Close() })
	require.NoError(t, pty.Setsize(slave, &pty.Winsize{Rows: 37, Cols: 91}))
	otherMaster, otherSlave, err := pty.Open()
	require.NoError(t, err)
	t.Cleanup(func() { _ = otherMaster.Close(); _ = otherSlave.Close() })
	require.NoError(t, pty.Setsize(otherSlave, &pty.Winsize{Rows: 43, Cols: 107}))
	file, err := os.OpenFile(os.DevNull, os.O_RDWR, 0)
	require.NoError(t, err)
	t.Cleanup(func() { _ = file.Close() })
	for _, tc := range []struct {
		name                  string
		terminal, interactive bool
		in, out, errOut       *os.File
		want                  *spec.Box
		wantError             bool
	}{
		{name: "interactive stdin", terminal: true, interactive: true, in: slave, out: otherSlave, errOut: otherSlave, want: &spec.Box{Height: 37, Width: 91}},
		{name: "tty stdout", terminal: true, in: otherSlave, out: slave, errOut: otherSlave, want: &spec.Box{Height: 37, Width: 91}},
		{name: "tty stderr", terminal: true, in: otherSlave, out: file, errOut: slave, want: &spec.Box{Height: 37, Width: 91}},
		{name: "tty stdin fallback", terminal: true, in: slave, out: file, errOut: file, want: &spec.Box{Height: 37, Width: 91}},
		{name: "no tty requested", in: slave, out: slave, errOut: slave},
		{name: "no host terminal", terminal: true, in: file, out: file, errOut: file},
		{name: "read failure", terminal: true, interactive: true, in: file, out: slave, errOut: slave, wantError: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			var process spec.Process
			errInner := cmd.SetConsoleSize(
				&process,
				cmd.RunOptions{Terminal: tc.terminal, Interactive: tc.interactive},
				tc.in,
				tc.out,
				tc.errOut,
			)
			if tc.wantError {
				require.ErrorContains(t, errInner, "read terminal size")
				return
			}
			require.NoError(t, errInner)
			require.Equal(t, tc.terminal, process.Terminal)
			require.Equal(t, tc.want, process.ConsoleSize)
		})
	}
}

func TestSpecMountTargets(t *testing.T) {
	t.Parallel()

	for _, flag := range []string{"mount", "volume"} {
		for _, name := range []string{"absolute root alias", "relative root alias", "alias", "duplicate alias", "nested", "parent last", "network files", "network alias", "launcher alias", "link loop", "previous alias", "previous root alias", "previous link loop"} {
			t.Run(flag+"/"+name, func(t *testing.T) {
				t.Parallel()

				bundle, image := specFixture(t)
				rootfs := filepath.Join(bundle, "rootfs")
				targets := []string{"/alias"}
				link, target := "alias", "/data"
				switch name {
				case "absolute root alias":
					target = "/"
				case "relative root alias":
					target = "."
				case "duplicate alias":
					targets = []string{"/data", "/alias"}
				case "nested":
					targets = []string{"/data", "/alias/child"}
				case "parent last":
					targets = []string{"/data/child", "/alias"}
				case "network files":
					targets = []string{"/etc"}
				case "network alias":
					link, target = "etc/hosts", "/data/hosts"
					targets = []string{"/data"}
				case "launcher alias":
					link, target = ".bmc-exec-"+filepath.Base(bundle), "/data/launcher"
					targets = []string{"/data"}
				case "link loop":
					target = "/alias"
				case "previous alias":
					link, target = "dev", "/platform"
					targets = []string{"/platform/data"}
				case "previous root alias":
					link, target = "dev", "/"
					targets = []string{"/data"}
				case "previous link loop":
					link, target = "dev", "/dev"
					targets = []string{"/data"}
				}
				require.NoError(t, os.MkdirAll(filepath.Dir(filepath.Join(rootfs, link)), 0755))
				require.NoError(t, os.Symlink(target, filepath.Join(rootfs, link)))
				options := cmd.RunOptions{}
				for _, destination := range targets {
					source := t.TempDir()
					addTestMount(&options, flag, source, destination)
				}
				err := cmd.WriteSpec(bundle, image, options, nil)
				if name != "alias" {
					require.Error(t, err)
					return
				}
				require.NoError(t, err)
				raw, err := os.ReadFile(filepath.Join(bundle, "config.json"))
				require.NoError(t, err)
				var got spec.Spec
				require.NoError(t, json.Unmarshal(raw, &got))
				require.Equal(t, "/data", got.Mounts[5].Destination)
			})
		}
	}
}

func TestMergeEnv(t *testing.T) {
	t.Setenv("HOST_ONLY", "from-host")
	t.Setenv("VALUE", "host")
	require.NoError(t, os.Unsetenv("BMC_UNSET_TEST"))
	filename := filepath.Join(t.TempDir(), "env")
	writeTestFile(t, filename, []byte("# comment\n\nVALUE=file\r\nEMPTY=\nHOST_ONLY\n"))
	got, err := cmd.MergeEnv(
		[]string{"VALUE=image", "KEEP=old", "BMC_UNSET_TEST=remove"},
		[]string{filename},
		[]string{"VALUE=cli", "KEEP=new", "BMC_UNSET_TEST"},
	)
	require.NoError(t, err)
	require.Equal(t, []string{"VALUE=cli", "KEEP=new", "EMPTY=", "HOST_ONLY=from-host"}, got)
	for _, values := range [][]string{{"=bad"}, {"BAD\nKEY=value"}, {"KEY=bad\x00value"}} {
		_, errInner := cmd.MergeEnv(nil, nil, values)
		require.Error(t, errInner)
	}
	_, err = cmd.MergeEnv([]string{"=bad"}, nil, nil)
	require.Error(t, err)
	writeTestFile(t, filename, []byte("=bad\n"))
	_, err = cmd.MergeEnv(nil, []string{filename}, nil)
	require.Error(t, err)
	writeTestFile(t, filename, make([]byte, 70000))
	_, err = cmd.MergeEnv(nil, []string{filename}, nil)
	require.Error(t, err)
	_, err = cmd.MergeEnv(nil, []string{t.TempDir()}, nil)
	require.Error(t, err)
}

func specFixture(t *testing.T) (string, *cmd.ManifestConfig) {
	t.Helper()
	bundle := t.TempDir()
	require.NoError(t, os.Mkdir(filepath.Join(bundle, "rootfs"), 0755))
	image := &cmd.ManifestConfig{}
	writeTestFile(t, filepath.Join(bundle, "rootfs/bin/echo"), []byte("fixture"))
	require.NoError(t, os.Chmod(filepath.Join(bundle, "rootfs/bin/echo"), 0755))
	image.Config.Cmd = []string{"echo"}
	return bundle, image
}

func TestSpecUserResolution(t *testing.T) {
	t.Parallel()

	for _, files := range []string{"both", "passwd", "group"} {
		t.Run(files, func(t *testing.T) {
			t.Parallel()

			bundle, image := specFixture(t)
			if files != "group" {
				writeTestFile(
					t,
					filepath.Join(bundle, "rootfs/etc/passwd"),
					[]byte("app:x:42:43:app:/home/app:/bin/sh\n"),
				)
			}
			if files != "passwd" {
				writeTestFile(t, filepath.Join(bundle, "rootfs/etc/group"), []byte("app:x:43:\nextra:x:44:app\n"))
			}
			username := "app"
			if files == "group" {
				username = "42:app"
			}
			require.NoError(t, cmd.WriteSpec(bundle, image, cmd.RunOptions{User: username}, nil))
			raw, err := os.ReadFile(filepath.Join(bundle, "config.json"))
			require.NoError(t, err)
			var got spec.Spec
			require.NoError(t, json.Unmarshal(raw, &got))
			require.EqualValues(t, 42, got.Process.User.UID)
			if files != "passwd" {
				require.EqualValues(t, 43, got.Process.User.GID)
			}
			if files == "both" {
				require.Contains(t, got.Process.User.AdditionalGids, uint32(44))
			}
		})
	}
}

func TestSpecRejectsUnrepresentableUserIDs(t *testing.T) {
	t.Parallel()
	for _, account := range []string{"app:x:4294967296:43:app:/home/app:/bin/sh\n", "app:x:42:4294967296:app:/home/app:/bin/sh\n"} {
		t.Run(account, func(t *testing.T) {
			t.Parallel()
			bundle, image := specFixture(t)
			writeTestFile(t, filepath.Join(bundle, "rootfs/etc/passwd"), []byte(account))
			require.ErrorContains(
				t,
				cmd.WriteSpec(bundle, image, cmd.RunOptions{User: "app"}, nil),
				"resolve container user",
			)
			require.NoFileExists(t, filepath.Join(bundle, "config.json"))
		})
	}
}

func TestSpecContainerAbsoluteLinks(t *testing.T) {
	t.Parallel()

	bundle, image := specFixture(t)
	rootfs := filepath.Join(bundle, "rootfs")
	writeTestFile(t, filepath.Join(rootfs, "accounts/passwd"), []byte("app:x:42:43::/home/app:/bin/sh\n"))
	writeTestFile(t, filepath.Join(rootfs, "accounts/group"), []byte("app:x:43:\nextra:x:44:app\n"))
	require.NoError(t, os.Mkdir(filepath.Join(rootfs, "etc"), 0755))
	require.NoError(t, os.Symlink("/accounts/passwd", filepath.Join(rootfs, "etc/passwd")))
	require.NoError(t, os.Symlink("/accounts/group", filepath.Join(rootfs, "etc/group")))
	require.NoError(t, os.Symlink("/workspace", filepath.Join(rootfs, "work")))
	require.NoError(t, cmd.WriteSpec(bundle, image, cmd.RunOptions{User: "app", Workdir: "/work/new"}, nil))
	require.DirExists(t, filepath.Join(rootfs, "workspace/new"))
	raw, err := os.ReadFile(filepath.Join(bundle, "config.json"))
	require.NoError(t, err)
	var got spec.Spec
	require.NoError(t, json.Unmarshal(raw, &got))
	require.EqualValues(t, 42, got.Process.User.UID)
	require.EqualValues(t, 43, got.Process.User.GID)
	require.Contains(t, got.Process.User.AdditionalGids, uint32(44))
}

func TestSpecLinkErrors(t *testing.T) {
	t.Parallel()

	for _, name := range []string{"work", "etc/passwd", "etc/group", "etc/hosts"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			bundle, image := specFixture(t)
			link := filepath.Join(bundle, "rootfs", name)
			require.NoError(t, os.MkdirAll(filepath.Dir(link), 0755))
			require.NoError(t, os.Symlink("/"+name, link))
			options := cmd.RunOptions{}
			if name == "work" {
				options.Workdir = "/work"
			}
			require.ErrorContains(t, cmd.WriteSpec(bundle, image, options, nil), "resolve")
		})
	}
}

func TestSpecErrors(t *testing.T) {
	t.Parallel()

	for _, name := range []string{"no command", "empty executable", "nul command", "nul cwd", "invalid user", "missing root", "blocked cwd", "file cwd", "config directory", "duplicate mounts", "duplicate volume", "invalid volume"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			bundle, image := specFixture(t)
			options := cmd.RunOptions{}
			switch name {
			case "no command":
				image.Config.Cmd = nil
			case "empty executable":
				image.Config.Cmd = []string{""}
			case "nul command":
				image.Config.Cmd = []string{"echo", "a\x00b"}
			case "nul cwd":
				options.Workdir = "/bad\x00path"
			case "invalid user":
				options.User = "missing"
			case "missing root":
				require.NoError(t, os.RemoveAll(filepath.Join(bundle, "rootfs")))
			case "blocked cwd":
				writeTestFile(t, filepath.Join(bundle, "rootfs/blocked"), nil)
				options.Workdir = "/blocked/sub"
			case "file cwd":
				options.Workdir = "/bin/echo"
			case "config directory":
				require.NoError(t, os.Mkdir(filepath.Join(bundle, "config.json"), 0700))
			case "duplicate mounts":
				options.Mounts = []string{"src=" + t.TempDir() + ",dst=/app", "src=" + t.TempDir() + ",dst=/app"}
			case "duplicate volume":
				source := t.TempDir()
				options.Volumes = []string{source + ":/app", source + ":/app"}
			case "invalid volume":
				options.Volumes = []string{"named:/app"}
			}
			require.Error(t, cmd.WriteSpec(bundle, image, options, nil))
		})
	}
}

func TestVolumeExistingFile(t *testing.T) {
	t.Parallel()

	source := filepath.Join(t.TempDir(), "hosts")
	writeTestFile(t, source, []byte("fixture"))
	mount, err := cmd.VolumeMount(source + ":/etc/hosts:ro")
	require.NoError(t, err)
	require.Equal(t, source, mount.Source)
	require.Contains(t, mount.Options, "ro")
	raw, err := os.ReadFile(source)
	require.NoError(t, err)
	require.Equal(t, "fixture", string(raw))
}

func TestVolumeValidation(t *testing.T) {
	t.Parallel()

	for _, value := range []string{"source", "named:/data", "/host:/data:bad", "/host:relative", "/host:/", "/host:/a/../b", "/host:/data:ro:extra"} {
		_, err := cmd.VolumeMount(value)
		require.Error(t, err)
	}
	source := filepath.Join(t.TempDir(), "file")
	writeTestFile(t, source, nil)
	_, err := cmd.VolumeMount(source + "/child:/data")
	require.Error(t, err)
	dangling := filepath.Join(t.TempDir(), "dangling")
	require.NoError(t, os.Symlink("missing", dangling))
	_, err = cmd.VolumeMount(dangling + ":/data")
	require.Error(t, err)
	got, err := cmd.StringToMount("src=" + t.TempDir() + ",dst=/data,readonly=false")
	require.NoError(t, err)
	require.Contains(t, got.Options, "rw")
	_, err = cmd.StringToMount("\"bad")
	require.Error(t, err)
}

func TestSpecExplicitNetworkFiles(t *testing.T) {
	t.Parallel()

	for _, flag := range []string{"mount", "volume"} {
		t.Run(flag, func(t *testing.T) {
			t.Parallel()

			bundle, image := specFixture(t)
			options := cmd.RunOptions{}
			sources := map[string]string{}
			for _, target := range []string{"/etc/hosts", "/etc/resolv.conf"} {
				source := filepath.Join(t.TempDir(), "file")
				writeTestFile(t, source, []byte("custom"))
				sources[target] = source
				addTestMount(&options, flag, source, target)
			}
			require.NoError(t, cmd.WriteSpec(bundle, image, options, nil))
			raw, err := os.ReadFile(filepath.Join(bundle, "config.json"))
			require.NoError(t, err)
			var got spec.Spec
			require.NoError(t, json.Unmarshal(raw, &got))
			for target, source := range sources {
				count := 0
				for _, mount := range got.Mounts {
					if mount.Destination == target {
						count++
						require.Equal(t, source, mount.Source)
					}
				}
				require.Equal(t, 1, count)
			}
		})
	}
}

func TestEmptyEntrypointOverride(t *testing.T) {
	t.Parallel()

	bundle, image := specFixture(t)
	image.Config.Entrypoint = []string{"original"}
	require.NoError(t, cmd.WriteSpec(bundle, image, cmd.RunOptions{EntrypointSet: true}, []string{"/bin/echo", ""}))
	raw, err := os.ReadFile(filepath.Join(bundle, "config.json"))
	require.NoError(t, err)
	var got spec.Spec
	require.NoError(t, json.Unmarshal(raw, &got))
	require.Equal(t, []string{"/bin/echo", ""}, got.Process.Args[1:])
}

func TestSpecDefaultEnvironment(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name, username, home, term string
		terminal                   bool
		imageEnv, cliEnv           []string
	}{
		{name: "root", home: "/root"},
		{name: "account", username: "app", home: "/home/app"},
		{name: "numeric", username: "987", home: "/"},
		{name: "tty", terminal: true, home: "/root", term: "xterm"},
		{name: "image", terminal: true, imageEnv: []string{"HOME=/image", "TERM=image"}, home: "/image", term: "image"},
		{name: "cli", terminal: true, imageEnv: []string{"HOME=/image", "TERM=image"}, cliEnv: []string{"HOME=", "TERM=cli"}, home: "", term: "cli"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			bundle, image := specFixture(t)
			writeTestFile(
				t,
				filepath.Join(bundle, "rootfs/etc/passwd"),
				[]byte("root:x:0:0::/root:/bin/sh\napp:x:42:43::/home/app:/bin/sh\n"),
			)
			image.Config.Env = tc.imageEnv
			require.NoError(
				t,
				cmd.WriteSpec(
					bundle,
					image,
					cmd.RunOptions{Terminal: tc.terminal, User: tc.username, Env: tc.cliEnv},
					nil,
				),
			)
			raw, err := os.ReadFile(filepath.Join(bundle, "config.json"))
			require.NoError(t, err)
			var got spec.Spec
			require.NoError(t, json.Unmarshal(raw, &got))
			require.Contains(t, got.Process.Env, "HOME="+tc.home)
			if tc.term != "" {
				require.Contains(t, got.Process.Env, "TERM="+tc.term)
			} else {
				for _, value := range got.Process.Env {
					require.NotContains(t, value, "TERM=")
				}
			}
		})
	}
}

func TestSpecEnvironmentErrors(t *testing.T) {
	t.Parallel()

	bundle, image := specFixture(t)
	require.Error(t, cmd.WriteSpec(bundle, image, cmd.RunOptions{Env: []string{"=bad"}}, nil))
	_, err := cmd.MergeEnv(nil, []string{filepath.Join(t.TempDir(), "missing")}, nil)
	require.Error(t, err)
}

func TestRelativeMountFromDeletedWorkingDirectory(t *testing.T) {
	t.Parallel()
	if os.Getenv("BMC_DELETED_CWD_HELPER") != "1" {
		command := exec.CommandContext(t.Context(), "/bin/sh", "-c",
			`cd "$1" && rmdir "$1" && exec "$2" -test.run=^TestRelativeMountFromDeletedWorkingDirectory$`,
			"sh", t.TempDir(), os.Args[0])
		command.Env = append(os.Environ(), "BMC_DELETED_CWD_HELPER=1")
		output, err := command.CombinedOutput()
		require.NoError(t, err, string(output))
		return
	}
	_, err := cmd.StringToMount("src=relative,dst=/data")
	require.Error(t, err)
}

func addTestMount(options *cmd.RunOptions, flag, source, target string) {
	if flag == "mount" {
		options.Mounts = append(options.Mounts, "src="+source+",dst="+target)
	} else {
		options.Volumes = append(options.Volumes, source+":"+target)
	}
}

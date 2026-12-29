//go:build linux && integration

package integration_test

import (
	"os"
	"path/filepath"
	"strconv"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestExitCode(t *testing.T) {
	t.Parallel()

	for _, code := range []int{0, 7, 255} {
		t.Run("workload_"+strconv.Itoa(code), func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			s.run(t, nil, "", "/bin/sh", "-c", "exit "+strconv.Itoa(code)).checkCode(t, code)
		})
	}
	t.Run("launch_failure_125", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		s.run(t, []string{"--network=bridge"}, "", "/bin/true").checkCode(t, 125)
		require.Empty(t, s.ids(t), "created container")
	})
	t.Run("missing_command", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		s.run(t, nil, "", "/no-such-command").checkCode(t, 127)
	})
	t.Run("nonexecutable_command", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		s.run(t, nil, "", "/etc/hosts").checkCode(t, 126)
	})
	t.Run("exec_failures_after_mounts_and_user", func(t *testing.T) {
		t.Parallel()

		source := t.TempDir()
		require.NoError(t, os.Chmod(source, 0755))
		cases := []struct {
			name, content string
			mode          os.FileMode
			extra         []string
			code          int
		}{
			{"private", "#!/bin/sh\nexit 0\n", 0700, []string{"-u", "123:456"}, 126},
			{"noexec", "#!/bin/sh\nexit 0\n", 0644, nil, 126},
			{"interpreter", "#!/no-such-interpreter\n", 0755, nil, 127},
			{"format", "not an executable\n", 0755, nil, 126},
		}
		for _, tc := range cases {
			writeFixture(t, source, tc.name, tc.content, tc.mode)
		}
		for _, tc := range cases {
			t.Run(tc.name, func(t *testing.T) {
				t.Parallel()

				s := newSuite(t)
				options := append([]string{"--mount", "src=" + source + ",dst=/fixture,readonly"}, tc.extra...)
				s.run(t, options, "", "/fixture/"+tc.name).checkCode(t, tc.code)
			})
		}
		t.Run("missing", func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			s.run(t, []string{"-v", source + ":/fixture:ro"}, "", "/fixture/missing").checkCode(t, 127)
		})
		t.Run("mounted_noexec", func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			s.run(t, []string{"-v", filepath.Join(source, "noexec") + ":/bin/echo:ro"}, "", "/bin/echo").
				checkCode(t, 126)
		})
		t.Run("private_directory", func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			privateSource := t.TempDir()
			writeFixture(t, privateSource, "interpreter", "#!/no-such-interpreter\n", 0755)
			require.NoError(t, os.Chmod(privateSource, 0700))
			s.run(t, []string{"-u", "123:456", "-v", privateSource + ":/fixture:ro"}, "", "/fixture/interpreter").
				checkCode(t, 126)
		})
	})
}

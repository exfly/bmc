//go:build linux && integration

package integration_test

import (
	"os"
	"path/filepath"
	"strconv"
	"testing"
)

func TestExitCode(t *testing.T) {
	for _, code := range []int{0, 7, 255} {
		t.Run("workload_"+strconv.Itoa(code), func(t *testing.T) {
			s := newSuite(t)
			s.run(t, nil, "", "/bin/sh", "-c", "exit "+strconv.Itoa(code)).checkCode(t, code)
		})
	}
	t.Run("launch_failure_125", func(t *testing.T) {
		s := newSuite(t)
		s.run(t, []string{"--network=bridge"}, "", "/bin/true").checkCode(t, 125)
		if len(s.ids(t)) != 0 {
			t.Fatal("created container")
		}
	})
	s := newSuite(t)
	t.Run("missing_command", func(t *testing.T) {
		s.run(t, nil, "", "/no-such-command").checkCode(t, 127)
	})
	t.Run("nonexecutable_command", func(t *testing.T) {
		s.run(t, nil, "", "/etc/hosts").checkCode(t, 126)
	})
	t.Run("exec_failures_after_mounts_and_user", func(t *testing.T) {
		source := t.TempDir()
		if err := os.Chmod(source, 0755); err != nil {
			t.Fatal(err)
		}
		for _, tc := range []struct {
			name, content string
			mode          os.FileMode
			extra         []string
			code          int
		}{
			{"private", "#!/bin/sh\nexit 0\n", 0700, []string{"-u", "123:456"}, 126},
			{"noexec", "#!/bin/sh\nexit 0\n", 0644, nil, 126},
			{"interpreter", "#!/no-such-interpreter\n", 0755, nil, 127},
			{"format", "not an executable\n", 0755, nil, 126},
		} {
			t.Run(tc.name, func(t *testing.T) {
				writeFixture(t, source, tc.name, tc.content, tc.mode)
				options := append([]string{"--mount", "src=" + source + ",dst=/fixture,readonly"}, tc.extra...)
				s.run(t, options, "", "/fixture/"+tc.name).checkCode(t, tc.code)
			})
		}
		s.run(t, []string{"-v", source + ":/fixture:ro"}, "", "/fixture/missing").checkCode(t, 127)
		s.run(t, []string{"-v", filepath.Join(source, "noexec") + ":/bin/echo:ro"}, "", "/bin/echo").checkCode(t, 126)
		if err := os.Chmod(source, 0700); err != nil {
			t.Fatal(err)
		}
		s.run(t, []string{"-u", "123:456", "-v", source + ":/fixture:ro"}, "", "/fixture/interpreter").checkCode(t, 126)
	})
}

//go:build linux && integration

package integration_test

import (
	"strings"
	"testing"
)

func TestPositionalArguments(t *testing.T) {
	t.Run("explicit_command_and_arguments", func(t *testing.T) {
		s := newSuite(t)
		s.run(t, nil, "", "/bin/echo", "one", "two").check(t, 0, "one two\n")
	})
	t.Run("missing_image", func(t *testing.T) {
		s := newSuite(t)
		r := s.lifecycle(t, "run")
		r.checkCode(t, 125)
		if !strings.Contains(r.stderr, "requires at least 1 arg(s), only received 0") {
			t.Fatalf("missing argument diagnostic: %s", r.stderr)
		}
		if len(s.ids(t)) != 0 {
			t.Fatal("created container")
		}
	})
	t.Run("unknown_option_before_image", func(t *testing.T) {
		s := newSuite(t)
		r := s.run(t, []string{"--not-supported"}, "", "/bin/true")
		r.checkCode(t, 125)
		if r.stderr == "" {
			t.Fatal("missing diagnostic")
		}
		if len(s.ids(t)) != 0 {
			t.Fatal("created container")
		}
	})
	for _, flag := range []string{"--from", "--to", "--cmd", "--build-rootfs", "--terminal", "--detach", "--name"} {
		t.Run("reject_"+flag, func(t *testing.T) {
			s := newSuite(t)
			s.run(t, []string{flag}, "", "/bin/true").checkCode(t, 125)
			if len(s.ids(t)) != 0 {
				t.Fatal("created container")
			}
		})
	}
}

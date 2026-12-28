//go:build linux && integration

package integration_test

import (
	"strings"
	"testing"
)

func TestTTY(t *testing.T) {
	s := newSuite(t)
	t.Run("interactive_requires_host_terminal", func(t *testing.T) {
		s := newSuite(t)
		s.run(t, []string{"-it"}, "payload\n", "/bin/cat").checkCode(t, 125)
	})
	t.Run("no_tty_without_flag", func(t *testing.T) {
		s := newSuite(t)
		s.run(t, nil, "", "/bin/sh", "-c", "! test -t 0 && ! test -t 1").checkCode(t, 0)
	})
	t.Run("interactive_pty_input", func(t *testing.T) {
		s := newSuite(t)
		master, slave, _ := openTerminal(t)
		p := s.start(t, []string{"-it"}, slave, "/bin/sh", "-c", "echo ready; read value; echo input:$value")
		p.readTerminal(t, master)
		p.await(t, "ready")
		if _, err := master.Write([]byte("payload\n")); err != nil {
			t.Fatal(err)
		}
		r := p.wait(t)
		r.checkCode(t, 0)
		if !strings.Contains(r.stdout, "input:payload") {
			t.Fatalf("output = %q", r.stdout)
		}
	})
	t.Run("tty_without_interactive_or_host_terminal", func(t *testing.T) {
		r := s.run(t, []string{"-t"}, "unused\n", "/bin/sh", "-c", `test -t 0 && test -t 1 && test "$TERM" = xterm && echo tty-only`)
		r.checkCode(t, 0)
		if !strings.Contains(r.stdout, "tty-only") {
			t.Fatalf("output = %q", r.stdout)
		}
	})
}

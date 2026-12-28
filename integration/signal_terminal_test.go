//go:build linux && integration

package integration_test

import (
	"github.com/creack/pty"
	"strings"
	"syscall"
	"testing"
)

func TestSignalTerminal(t *testing.T) {
	for _, tc := range []struct {
		name, command string
		code          int
	}{{"nonzero_restore", "exit 7", 7}, {"startup_failure_restore", "exec /missing", 127}} {
		t.Run(tc.name, func(t *testing.T) {
			s := newSuite(t)
			master, slave, before := openTerminal(t)
			args := []string{"/bin/sh", "-c", tc.command}
			if tc.code == 127 {
				args = []string{"/missing"}
			}
			p := s.start(t, []string{"-it"}, slave, args...)
			p.readTerminal(t, master)
			p.wait(t).checkCode(t, tc.code)
			checkTerminal(t, slave, before)
		})
	}
	s := newSuite(t)
	t.Run("signal", func(t *testing.T) {
		p := s.start(t, nil, nil, "/bin/sh", "-c", "trap 'exit 23' USR1; echo ready; for i in 1 2 3 4 5 6 7 8 9 10; do sleep 1; done")
		p.await(t, "ready\n")
		if err := p.cmd.Process.Signal(syscall.SIGUSR1); err != nil {
			t.Fatal(err)
		}
		p.wait(t).checkCode(t, 23)
	})
	t.Run("tty_stdin_and_resize", func(t *testing.T) {
		for _, tc := range []struct{ flag, want string }{{"-t", "no-input"}, {"-it", "input:payload"}} {
			t.Run(tc.flag, func(t *testing.T) {
				master, slave, before := openTerminal(t)
				if err := pty.Setsize(slave, &pty.Winsize{Rows: 24, Cols: 80}); err != nil {
					t.Fatal(err)
				}
				p := s.start(t, []string{tc.flag}, slave, "/bin/sh", "-c", "stty size; echo ready; if read -t 2 value; then echo input:$value; else echo no-input; fi; sleep 1; stty size")
				p.readTerminal(t, master)
				p.await(t, "ready")
				if err := pty.Setsize(slave, &pty.Winsize{Rows: 40, Cols: 100}); err != nil {
					t.Fatal(err)
				}
				if err := p.cmd.Process.Signal(syscall.SIGWINCH); err != nil {
					t.Fatal(err)
				}
				if _, err := master.Write([]byte("payload\n")); err != nil {
					t.Fatal(err)
				}
				r := p.wait(t)
				r.checkCode(t, 0)
				for _, want := range []string{tc.want, "24 80", "40 100"} {
					if !strings.Contains(r.stdout, want) {
						t.Fatalf("missing %q in %q", want, r.stdout)
					}
				}
				checkTerminal(t, slave, before)
			})
		}
	})
	t.Run("tty_restore", func(t *testing.T) {
		master, slave, before := openTerminal(t)
		p := s.start(t, []string{"-it"}, slave, "/bin/sh", "-c", "test -t 0 && test -t 1 && echo tty-ok")
		p.readTerminal(t, master)
		r := p.wait(t)
		r.checkCode(t, 0)
		if !strings.Contains(r.stdout, "tty-ok") {
			t.Fatalf("output = %q", r.stdout)
		}
		checkTerminal(t, slave, before)
	})
}

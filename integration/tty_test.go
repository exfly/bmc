//go:build linux && integration

package integration_test

import (
	"testing"

	"github.com/stretchr/testify/require"
)

func TestTTY(t *testing.T) {
	t.Parallel()

	t.Run("interactive_requires_host_terminal", func(t *testing.T) {
		t.Parallel()

		sInner := newSuite(t)
		sInner.run(t, []string{"-it"}, "payload\n", "/bin/cat").checkCode(t, 125)
	})
	t.Run("no_tty_without_flag", func(t *testing.T) {
		t.Parallel()

		sInner := newSuite(t)
		sInner.run(t, nil, "", "/bin/sh", "-c", "! test -t 0 && ! test -t 1").checkCode(t, 0)
	})
	t.Run("interactive_pty_input", func(t *testing.T) {
		t.Parallel()

		sInner := newSuite(t)
		master, slave, _ := openTerminal(t)
		p := sInner.start(t, []string{"-it"}, slave, "/bin/sh", "-c", "echo ready; read value; echo input:$value")
		p.readTerminal(t, master)
		p.await(t, "ready")
		{
			_, err := master.WriteString("payload\n")
			require.NoError(t, err)
		}
		r := p.wait(t)
		r.checkCode(t, 0)
		require.Contains(t, r.stdout, "input:payload", "output = %q", r.stdout)
	})
	t.Run("tty_without_interactive_or_host_terminal", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)

		r := s.run(
			t,
			[]string{"-t"},
			"unused\n",
			"/bin/sh",
			"-c",
			`test -t 0 && test -t 1 && test "$TERM" = xterm && echo tty-only`,
		)
		r.checkCode(t, 0)
		require.Contains(t, r.stdout, "tty-only", "output = %q", r.stdout)
	})
}

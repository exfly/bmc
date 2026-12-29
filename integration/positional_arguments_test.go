//go:build linux && integration

package integration_test

import (
	"testing"

	"github.com/stretchr/testify/require"
)

func TestPositionalArguments(t *testing.T) {
	t.Parallel()

	t.Run("explicit_command_and_arguments", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		s.run(t, nil, "", "/bin/echo", "one", "two").check(t, 0, "one two\n")
	})
	t.Run("missing_image", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		r := s.lifecycle(t, "run")
		r.checkCode(t, 125)
		require.Contains(
			t,
			r.stderr,
			"requires at least 1 arg(s), only received 0",
			"missing argument diagnostic: %s",
			r.stderr,
		)
		require.Empty(t, s.ids(t), "created container")
	})
	t.Run("unknown_option_before_image", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		r := s.run(t, []string{"--not-supported"}, "", "/bin/true")
		r.checkCode(t, 125)
		require.NotEmpty(t, r.stderr, "missing diagnostic")
		require.Empty(t, s.ids(t), "created container")
	})
	for _, flag := range []string{"--from", "--to", "--cmd", "--build-rootfs", "--terminal", "--detach", "--name"} {
		t.Run("reject_"+flag, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			s.run(t, []string{flag}, "", "/bin/true").checkCode(t, 125)
			require.Empty(t, s.ids(t), "created container")
		})
	}
}

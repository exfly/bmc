//go:build linux && integration

package integration_test

import (
	"testing"

	"github.com/stretchr/testify/require"
)

func TestEntrypoint(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name, entry string
		args        []string
		code        int
		want        string
	}{
		{"override_clears_cmd", "/bin/echo", nil, 0, "\n"},
		{"override_with_arguments", "/bin/echo", []string{"explicit"}, 0, "explicit\n"},
		{"empty_with_command", "", []string{"/bin/echo", "explicit"}, 0, "explicit\n"},
		{"empty_without_command", "", nil, 125, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t).variant(t, map[string]any{"Entrypoint": []string{"/missing"}, "Cmd": []string{"old"}})
			r := s.run(t, []string{"--rm", "--entrypoint", tc.entry}, "", tc.args...)
			r.check(t, tc.code, tc.want)
			require.Empty(t, s.ids(t), "--rm retained container")
		})
	}
}

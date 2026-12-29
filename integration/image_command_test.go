//go:build linux && integration

package integration_test

import (
	"testing"

	"github.com/stretchr/testify/require"
)

func TestImageCommand(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name             string
		entry, cmd, args []string
		want             string
	}{
		{"cmd", nil, []string{"/bin/echo", "default"}, nil, "default\n"},
		{"entrypoint_and_cmd", []string{"/bin/echo", "entry"}, []string{"default"}, nil, "entry default\n"},
		{"positional_replaces_cmd", []string{"/bin/echo", "entry"}, []string{"default"}, []string{"replacement"}, "entry replacement\n"},
		{"positional_replaces_command", nil, []string{"/missing"}, []string{"/bin/echo", "explicit"}, "explicit\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t).variant(t, map[string]any{"Entrypoint": tc.entry, "Cmd": tc.cmd})
			s.run(t, nil, "", tc.args...).check(t, 0, tc.want)
		})
	}
	for _, tc := range []struct {
		name   string
		config map[string]any
	}{{"volumes", map[string]any{"Volumes": map[string]any{"/data": map[string]any{}}}}, {"healthcheck", map[string]any{"Healthcheck": map[string]any{"Test": []string{"CMD", "true"}}}}, {"stop_signal", map[string]any{"StopSignal": "SIGUSR1"}}} {
		t.Run("reject_"+tc.name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t).variant(t, tc.config)
			s.run(t, []string{"--rm"}, "", "/bin/true").checkCode(t, 125)
			require.Empty(t, s.ids(t), "failed launch retained with --rm")
		})
	}
}

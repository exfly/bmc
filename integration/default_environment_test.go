//go:build linux && integration

package integration_test

import (
	"testing"

	"github.com/stretchr/testify/require"
)

func TestDefaultEnvironment(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name    string
		options []string
		want    string
	}{{"root_home", nil, "/root"}, {"unknown_numeric_home", []string{"-u", "987654:987654"}, "/"}, {"home_override", []string{"-e", "HOME=/override"}, "/override"}} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			s.run(t, tc.options, "", "/bin/sh", "-c", `printf '%s' "$HOME"`).check(t, 0, tc.want)
		})
	}
	for _, tc := range []struct {
		name    string
		options []string
		want    string
	}{{"tty_default", []string{"-t"}, "<xterm>"}, {"tty_override", []string{"-t", "-e", "TERM=custom"}, "<custom>"}, {"tty_empty", []string{"-t", "-e", "TERM="}, "<>"}} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t).variant(t, map[string]any{"Env": []string{"PATH=/usr/bin:/bin"}})
			r := s.run(t, tc.options, "", "/bin/sh", "-c", `printf '<%s>' "$TERM"`)
			r.checkCode(t, 0)
			require.Contains(t, r.stdout, tc.want, "TERM output = %q", r.stdout)
		})
	}
}

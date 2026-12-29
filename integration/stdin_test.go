//go:build linux && integration

package integration_test

import "testing"

func TestStdin(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name, input, want string
		options           []string
	}{{"enabled", "stdin fixture\n", "stdin fixture\n", []string{"-i"}}, {"disabled", "not connected\n", "", nil}, {"empty_eof", "", "", []string{"-i"}}, {"multiline", "one\ntwo\n三\n", "one\ntwo\n三\n", []string{"-i"}}} {
		t.Run(
			tc.name,
			func(t *testing.T) {
				t.Parallel()
				s := newSuite(t)
				s.run(t, tc.options, tc.input, "/bin/cat").check(t, 0, tc.want)
			},
		)
	}
}

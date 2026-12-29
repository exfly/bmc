//go:build linux && integration

package integration_test

import "testing"

func TestArgumentBoundaries(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name string
		args []string
		want string
	}{{"spaces", []string{"a b", " tab\tvalue "}, "<a b>\n< tab\tvalue >\n"}, {"empty", []string{"", ""}, "<>\n<>\n"}, {"unicode", []string{"中文", "café"}, "<中文>\n<café>\n"}, {"bmc_options_after_image", []string{"--help", "--rm", "--network=none", "-w", "relative"}, "<--help>\n<--rm>\n<--network=none>\n<-w>\n<relative>\n"}} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			args := append([]string{"/bin/sh", "-c", `printf '<%s>\n' "$@"`, "argv"}, tc.args...)
			s.run(t, nil, "", args...).check(t, 0, tc.want)
		})
	}
}

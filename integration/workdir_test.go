//go:build linux && integration

package integration_test

import "testing"

func TestWorkdir(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name, image, override, want string
		code                        int
	}{
		{"image_inherited", "/image-work", "", "/image-work\n", 0},
		{"override_created", "/image-work", "/new-work", "/new-work\n", 0},
		{"symlink", "", "/var/run/bmc-work", "/run/bmc-work\n", 0},
		{"relative_rejected", "", "relative", "", 125},
		{"file_rejected", "", "/bin/sh", "", 125},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t).variant(t, map[string]any{"WorkingDir": tc.image})
			var options []string
			if tc.override != "" {
				options = []string{"-w", tc.override}
			}
			s.run(t, options, "", "/bin/pwd").check(t, tc.code, tc.want)
		})
	}
}

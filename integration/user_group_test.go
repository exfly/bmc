//go:build linux && integration

package integration_test

import "testing"

func TestUserGroup(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct {
		name, image, user, want string
		code                    int
	}{
		{"image_user", "fixture", "", "1234:2345:2345 3456", 0},
		{"named_user", "", "fixture", "1234:2345:2345 3456", 0},
		{"named_group", "", "fixture:extra", "1234:3456:3456", 0},
		{"numeric_ids", "", "4321:5432", "4321:5432:5432", 0},
		{"unknown_user", "", "missing-user", "", 125},
		{"unknown_group", "", "fixture:missing-group", "", 125},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(
				t,
			).variant(t, map[string]any{"User": tc.image}, fixtureLayer{entries: []fixtureEntry{{name: "etc/passwd", body: "root:x:0:0:root:/root:/bin/sh\nfixture:x:1234:2345:fixture:/home/fixture:/bin/sh\n"}, {name: "etc/group", body: "root:x:0:\nfixture:x:2345:\nextra:x:3456:fixture\n"}}})
			var options []string
			if tc.user != "" {
				options = []string{"-u", tc.user}
			}
			s.run(t, options, "", "/bin/sh", "-c", `printf '%s:%s:%s' "$(id -u)" "$(id -g)" "$(id -G)"`).
				check(t, tc.code, tc.want)
		})
	}
}

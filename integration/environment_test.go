//go:build linux && integration

package integration_test

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestEnvironment(t *testing.T) {
	t.Parallel()
	t.Run("image_files_cli_precedence", func(t *testing.T) {
		t.Parallel()
		s := newSuite(t).variant(t, map[string]any{"Env": []string{"VALUE=image", "IMAGE_ONLY=kept"}})
		dir := t.TempDir()
		a := writeFixture(t, dir, "a", "VALUE=first\nFIRST=one\n", 0644)
		b := writeFixture(t, dir, "b", "VALUE=second\n", 0644)
		for _, tc := range []struct {
			name    string
			options []string
			want    string
		}{
			{"image_only", nil, "image::kept"},
			{"first_file", []string{"--env-file", a}, "first:one:kept"},
			{"second_file", []string{"--env-file", a, "--env-file", b}, "second:one:kept"},
			{"cli", []string{"--env-file", a, "--env-file", b, "-e", "VALUE=cli"}, "cli:one:kept"},
		} {
			t.Run(tc.name, func(t *testing.T) {
				t.Parallel()
				testSuite := newSuite(t)
				testSuite.image = s.image
				testSuite.run(t, tc.options, "", "/bin/sh", "-c", `printf '%s:%s:%s' "$VALUE" "$FIRST" "$IMAGE_ONLY"`).
					check(t, 0, tc.want)
			})
		}
	})
	t.Run("empty_value", func(t *testing.T) {
		t.Parallel()
		s := newSuite(t).variant(t, map[string]any{"Env": []string{"VALUE=image"}})
		s.run(t, []string{"-e", "VALUE="}, "", "/bin/sh", "-c", `printf '<%s:%s>' "${VALUE+x}" "$VALUE"`).
			check(t, 0, "<x:>")
	})

	t.Run("missing_file", func(t *testing.T) {
		t.Parallel()
		s := newSuite(t)
		s.run(t, []string{"--env-file", filepath.Join(t.TempDir(), "missing")}, "", "/bin/true").checkCode(t, 125)
	})
}

func TestEnvironmentHostInheritance(t *testing.T) {
	t.Setenv("BMC_INTEGRATION_INHERIT", "host value")
	s := newSuite(t)
	s.run(t, []string{"-e", "BMC_INTEGRATION_INHERIT"}, "", "/bin/sh", "-c", `printf '%s' "$BMC_INTEGRATION_INHERIT"`).
		check(t, 0, "host value")
}

func TestEnvironmentMissingHostVariable(t *testing.T) {
	s := newSuite(t).variant(t, map[string]any{"Env": []string{"BMC_INTEGRATION_UNSET=image"}})
	t.Setenv("BMC_INTEGRATION_UNSET", "temporary")
	require.NoError(t, os.Unsetenv("BMC_INTEGRATION_UNSET"))
	s.run(t, []string{"-e", "BMC_INTEGRATION_UNSET"}, "", "/bin/sh", "-c", `printf '%s' "${BMC_INTEGRATION_UNSET-unset}"`).
		check(t, 0, "unset")
}

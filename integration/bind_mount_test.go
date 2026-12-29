//go:build linux && integration

package integration_test

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestBindMount(t *testing.T) {
	t.Parallel()

	for _, syntax := range []string{"volume", "mount"} {
		for _, readonly := range []bool{false, true} {
			name := syntax + "_rw"
			if readonly {
				name = syntax + "_ro"
			}
			t.Run(name, func(t *testing.T) {
				t.Parallel()

				testBindMount(t, syntax, readonly)
			})
		}
	}
	t.Run("file_volume", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		source := writeFixture(t, t.TempDir(), "file", "file-content", 0644)
		s.run(t, []string{"-v", source + ":/fixture:ro"}, "", "/bin/cat", "/fixture").check(t, 0, "file-content")
	})
	for _, tc := range []struct {
		name    string
		targets []string
	}{{"root", []string{"/"}}, {"root_alias", []string{"/tmp/.."}}, {"duplicate", []string{"/data", "/data"}}, {"nested", []string{"/data", "/data/child"}}} {
		t.Run("reject_"+tc.name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			source := t.TempDir()
			var options []string
			for _, target := range tc.targets {
				options = append(options, "-v", source+":"+target)
			}
			s.run(t, options, "", "/bin/sh", "-c", "touch /data/should-not-exist").checkCode(t, 125)
			{
				_, err := os.Stat(filepath.Join(source, "should-not-exist"))
				require.ErrorIs(t, err, os.ErrNotExist, "invalid mount side effect: %v", err)
			}
		})
	}
}

func testBindMount(t *testing.T, syntax string, readonly bool) {
	t.Helper()
	s := newSuite(t)
	source := t.TempDir()
	writeFixture(t, source, "value", "fixture", 0644)
	options := []string{"-v", source + ":/data:rw"}
	if syntax == "mount" {
		options = []string{"--mount", "type=bind,src=" + source + ",dst=/data"}
	}
	script := "cat /data/value; printf changed > /data/new"
	if readonly {
		if syntax == "mount" {
			options[1] += ",readonly"
		} else {
			options[1] = source + ":/data:ro"
		}
		script = "cat /data/value; ! touch /data/new"
	}
	s.run(t, options, "", "/bin/sh", "-c", script).check(t, 0, "fixture")
	raw, err := os.ReadFile(filepath.Join(source, "new"))
	if readonly {
		require.ErrorIs(t, err, os.ErrNotExist, "read-only side effect: %v", err)
	} else {
		require.NoError(t, err, "write = %q, %v", raw, err)
		require.Equal(t, "changed", string(raw), "write = %q, %v", raw, err)
	}
}

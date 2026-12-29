//go:build linux && integration

package integration_test

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestMountSource(t *testing.T) {
	t.Parallel()

	t.Run("existing_directory", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		dir := t.TempDir()
		writeFixture(t, dir, "value", "existing", 0644)
		s.run(t, []string{"--mount", "src=" + dir + ",dst=/data"}, "", "/bin/cat", "/data/value").
			check(t, 0, "existing")
	})
	for _, tc := range []struct {
		name, flag, target string
		code               int
		created            bool
	}{{"mount_missing", "--mount", "/data", 125, false}, {"volume_creates", "-v", "/data", 0, true}, {"invalid_target_no_create", "-v", "/", 125, false}, {"relative_target_no_create", "-v", "relative", 125, false}} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			source := filepath.Join(t.TempDir(), "missing")
			value := source + ":" + tc.target
			if tc.flag == "--mount" {
				value = "src=" + source + ",dst=" + tc.target
			}
			s.run(t, []string{tc.flag, value}, "", "/bin/sh", "-c", "echo created > /data/marker").checkCode(t, tc.code)
			info, err := os.Stat(source)
			if tc.created {
				require.NoError(t, err, "source not created: %v", err)
				require.True(t, info.IsDir(), "source not created: %v", err)
				raw, errInner := os.ReadFile(filepath.Join(source, "marker"))
				require.NoError(t, errInner, "mounted source = %q, %v", raw, errInner)
				require.Equal(t, "created\n", string(raw), "mounted source = %q, %v", raw, errInner)
			} else {
				require.ErrorIs(t, err, os.ErrNotExist, "unexpected source: %v", err)
			}
		})
	}
}

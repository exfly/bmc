//go:build linux && integration

package integration_test

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestRM(t *testing.T) {
	t.Parallel()

	t.Run("stopped_removed_bind_preserved", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		source := t.TempDir()
		writeFixture(t, source, "keep", "source", 0644)
		s.run(t, []string{"-v", source + ":/data"}, "", "/bin/true").checkCode(t, 0)
		id := s.onlyID(t)
		s.lifecycle(t, "rm", id).check(t, 0, id+"\n")
		{
			_, err := os.Stat(filepath.Join(s.dataRoot, id))
			require.ErrorIs(t, err, os.ErrNotExist, "bundle remains: %v", err)
		}
		raw, err := os.ReadFile(filepath.Join(source, "keep"))
		require.NoError(t, err, "bind source changed: %q, %v", raw, err)
		require.Equal(t, "source", string(raw), "bind source changed: %q, %v", raw, err)
	})
	t.Run("active_rejected_keeps_running", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		source := t.TempDir()
		p := s.start(
			t,
			[]string{"-v", source + ":/data"},
			nil,
			"/bin/sh",
			"-c",
			"echo ready; while test ! -f /data/finish; do sleep 0.05; done; echo survived",
		)
		p.await(t, "ready\n")
		id := s.onlyID(t)
		s.lifecycle(t, "rm", id).checkCode(t, 125)
		s.lifecycle(t, "ps", "-q").check(t, 0, id+"\n")
		writeFixture(t, source, "finish", "", 0644)
		p.wait(t).check(t, 0, "ready\nsurvived\n")
	})
	t.Run("unknown_data_preserved", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		require.NoError(t, os.MkdirAll(s.dataRoot, 0700))
		path := writeFixture(t, s.dataRoot, "unknown", "keep", 0600)
		s.lifecycle(t, "rm", "unknown").checkCode(t, 125)
		raw, err := os.ReadFile(path)
		require.NoError(t, err, "unknown data changed: %q, %v", raw, err)
		require.Equal(t, "keep", string(raw), "unknown data changed: %q, %v", raw, err)
	})
	t.Run("corrupt_metadata_preserved", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		s.run(t, nil, "", "/bin/true").checkCode(t, 0)
		id := s.onlyID(t)
		path := filepath.Join(s.dataRoot, id, "metadata.json")
		before, err := os.ReadFile(path)
		require.NoError(t, err)
		defer func() {
			if errInner := os.WriteFile(path, before, 0600); errInner != nil {
				t.Error(errInner)
			}
		}()
		require.NoError(t, os.WriteFile(path, []byte("{"), 0600))
		s.lifecycle(t, "rm", id).checkCode(t, 125)
		raw, err := os.ReadFile(path)
		require.NoError(t, err, "corrupt metadata changed: %q, %v", raw, err)
		require.Equal(t, "{", string(raw), "corrupt metadata changed: %q, %v", raw, err)
	})
}

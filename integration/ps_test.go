//go:build linux && integration

package integration_test

import (
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestPS(t *testing.T) {
	t.Parallel()

	t.Run("empty_collection", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		s.lifecycle(t, "ps", "-q").check(t, 0, "")
		s.lifecycle(t, "ps", "-aq").check(t, 0, "")
		r := s.lifecycle(t, "ps")
		r.checkCode(t, 0)
		require.Contains(t, r.stdout, "ID", "missing header: %q", r.stdout)
	})
	t.Run("running_and_exited", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		s.run(t, nil, "", "/bin/true").checkCode(t, 0)
		exited := s.onlyID(t)
		p := s.start(t, nil, nil, "/bin/sh", "-c", "trap 'exit 0' TERM; echo ready; while :; do sleep 1; done")
		p.await(t, "ready\n")
		r := s.lifecycle(t, "ps", "-q")
		r.checkCode(t, 0)
		active := strings.TrimSpace(r.stdout)
		require.NotEmpty(t, active, "active IDs = %q", r.stdout)
		require.NotEqual(t, exited, active, "active IDs = %q", r.stdout)
		require.NotContains(t, active, "\n", "active IDs = %q", r.stdout)
		all := s.lifecycle(t, "ps", "-aq")
		all.checkCode(t, 0)
		ids := strings.Fields(all.stdout)
		require.Len(t, ids, 2, "all IDs = %q", all.stdout)
		require.Contains(t, all.stdout, active, "all IDs = %q", all.stdout)
		require.Contains(t, all.stdout, exited, "all IDs = %q", all.stdout)
		table := s.lifecycle(t, "ps", "-a")
		table.checkCode(t, 0)
		for _, want := range []string{active, exited, "running", "exited"} {
			require.Contains(t, table.stdout, want, "missing %q: %s", want, table.stdout)
		}
		s.lifecycle(t, "stop", active).checkCode(t, 0)
		p.wait(t).checkCode(t, 0)
		s.lifecycle(t, "ps", "-q").check(t, 0, "")
		s.lifecycle(t, "ps", "-aq").check(t, 0, all.stdout)
	})
}

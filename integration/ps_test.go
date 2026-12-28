//go:build linux && integration

package integration_test

import (
	"strings"
	"testing"
)

func TestPS(t *testing.T) {
	t.Run("empty_collection", func(t *testing.T) {
		s := newSuite(t)
		s.lifecycle(t, "ps", "-q").check(t, 0, "")
		s.lifecycle(t, "ps", "-aq").check(t, 0, "")
		r := s.lifecycle(t, "ps")
		r.checkCode(t, 0)
		if !strings.Contains(r.stdout, "ID") {
			t.Fatalf("missing header: %q", r.stdout)
		}
	})
	t.Run("running_and_exited", func(t *testing.T) {
		s := newSuite(t)
		s.run(t, nil, "", "/bin/true").checkCode(t, 0)
		exited := s.onlyID(t)
		p := s.start(t, nil, nil, "/bin/sh", "-c", "trap 'exit 0' TERM; echo ready; while :; do sleep 1; done")
		p.await(t, "ready\n")
		r := s.lifecycle(t, "ps", "-q")
		r.checkCode(t, 0)
		active := strings.TrimSpace(r.stdout)
		if active == "" || active == exited || strings.Contains(active, "\n") {
			t.Fatalf("active IDs = %q", r.stdout)
		}
		all := s.lifecycle(t, "ps", "-aq")
		all.checkCode(t, 0)
		ids := strings.Fields(all.stdout)
		if len(ids) != 2 || !strings.Contains(all.stdout, active) || !strings.Contains(all.stdout, exited) {
			t.Fatalf("all IDs = %q", all.stdout)
		}
		table := s.lifecycle(t, "ps", "-a")
		table.checkCode(t, 0)
		for _, want := range []string{active, exited, "running", "exited"} {
			if !strings.Contains(table.stdout, want) {
				t.Fatalf("missing %q: %s", want, table.stdout)
			}
		}
		s.lifecycle(t, "stop", active).checkCode(t, 0)
		p.wait(t).checkCode(t, 0)
		s.lifecycle(t, "ps", "-q").check(t, 0, "")
		s.lifecycle(t, "ps", "-aq").check(t, 0, all.stdout)
	})
}

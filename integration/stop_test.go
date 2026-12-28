//go:build linux && integration

package integration_test

import (
	"testing"
)

func TestStop(t *testing.T) {
	for _, tc := range []struct {
		name, script string
		options      []string
		code         int
	}{{"default_term", "trap 'exit 23' TERM", nil, 23}, {"timeout_kill", "trap '' TERM", []string{"-t", "1"}, 137}, {"zero_timeout", "trap '' TERM", []string{"-t", "0"}, 137}} {
		t.Run(tc.name, func(t *testing.T) {
			s := newSuite(t)
			p := s.start(t, nil, nil, "/bin/sh", "-c", tc.script+"; echo ready; while :; do sleep 1; done")
			p.await(t, "ready\n")
			id := s.onlyID(t)
			args := append(append([]string{}, tc.options...), id)
			s.lifecycle(t, "stop", args...).check(t, 0, id+"\n")
			p.wait(t).checkCode(t, tc.code)
			s.lifecycle(t, "ps", "-q").check(t, 0, "")
		})
	}
	t.Run("already_stopped", func(t *testing.T) {
		s := newSuite(t)
		s.run(t, nil, "", "/bin/true").checkCode(t, 0)
		id := s.onlyID(t)
		s.lifecycle(t, "stop", id).check(t, 0, id+"\n")
		s.lifecycle(t, "stop", id).check(t, 0, id+"\n")
	})
	t.Run("multiple_ids", func(t *testing.T) {
		s := newSuite(t)
		for range 2 {
			s.run(t, nil, "", "/bin/true").checkCode(t, 0)
		}
		ids := s.ids(t)
		if len(ids) != 2 {
			t.Fatalf("IDs = %v", ids)
		}
		s.lifecycle(t, "stop", ids...).checkCode(t, 0)
		if len(s.ids(t)) != 2 {
			t.Fatal("stop removed containers")
		}
	})
	t.Run("invalid_id_preserves_valid", func(t *testing.T) {
		s := newSuite(t)
		s.run(t, nil, "", "/bin/true").checkCode(t, 0)
		id := s.onlyID(t)
		s.lifecycle(t, "stop", "../bad").checkCode(t, 125)
		if s.onlyID(t) != id {
			t.Fatal("invalid stop changed state")
		}
	})
}

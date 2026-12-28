//go:build linux && integration

package integration_test

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestContainerState(t *testing.T) {
	t.Run("default_data_root_help", func(t *testing.T) {
		s := newSuite(t)
		output, err := exec.Command(s.binary, "run", "--help").CombinedOutput()
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(output), "/var/lib/bmc") {
			t.Fatalf("default missing: %s", output)
		}
	})
	t.Run("id_unique_private_paths", func(t *testing.T) {
		s := newSuite(t)
		for range 2 {
			s.run(t, nil, "", "/bin/true").checkCode(t, 0)
		}
		ids := s.ids(t)
		if len(ids) != 2 || ids[0] == ids[1] {
			t.Fatalf("IDs = %v", ids)
		}
		for _, id := range ids {
			if !regexp.MustCompile(`^[0-9a-f]{32}$`).MatchString(id) {
				t.Fatalf("invalid ID %q", id)
			}
			for _, item := range []struct {
				path string
				mode os.FileMode
			}{{s.dataRoot, 0700}, {filepath.Join(s.dataRoot, id), 0700}, {filepath.Join(s.dataRoot, id, "metadata.json"), 0600}, {filepath.Join(s.dataRoot, id, ".lease"), 0600}} {
				info, err := os.Stat(item.path)
				if err != nil {
					t.Fatal(err)
				}
				if info.Mode().Perm() != item.mode {
					t.Fatalf("%s mode = %o", item.path, info.Mode().Perm())
				}
			}
		}
	})
	t.Run("running_to_exited_atomic_metadata", func(t *testing.T) {
		s := newSuite(t)
		p := s.start(t, nil, nil, "/bin/sh", "-c", "trap 'exit 23' TERM; echo ready; while :; do sleep 1; done")
		p.await(t, "ready\n")
		id := s.onlyID(t)
		path := filepath.Join(s.dataRoot, id, "metadata.json")
		read := func() string {
			raw, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			var state struct {
				ID, Status string
				ExitCode   int
			}
			if err := json.Unmarshal(raw, &state); err != nil {
				t.Fatalf("partial metadata: %q, %v", raw, err)
			}
			if state.ID != id || (state.Status != "running" && state.Status != "exited") {
				t.Fatalf("metadata = %s", raw)
			}
			if state.Status == "exited" && state.ExitCode != 23 {
				t.Fatalf("exit code = %d", state.ExitCode)
			}
			return state.Status
		}
		if read() != "running" {
			t.Fatal("not running")
		}
		done := make(chan result, 1)
		go func() { done <- s.lifecycle(t, "stop", id) }()
		ticker := time.NewTicker(time.Millisecond)
		defer ticker.Stop()
		for {
			select {
			case r := <-done:
				r.checkCode(t, 0)
				p.wait(t).checkCode(t, 23)
				if read() != "exited" {
					t.Fatal("not exited")
				}
				return
			case <-ticker.C:
				read()
			case <-p.ctx.Done():
				t.Fatal("metadata transition timed out")
			}
		}
	})
	t.Run("lease_lock_rejects_removal", func(t *testing.T) {
		s := newSuite(t)
		s.run(t, nil, "", "/bin/true").checkCode(t, 0)
		id := s.onlyID(t)
		lease, err := os.OpenFile(filepath.Join(s.dataRoot, id, ".lease"), os.O_RDWR, 0)
		if err != nil {
			t.Fatal(err)
		}
		defer lease.Close()
		if err := syscall.Flock(int(lease.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
			t.Fatal(err)
		}
		s.lifecycle(t, "rm", id).checkCode(t, 125)
		if _, err := os.Stat(filepath.Join(s.dataRoot, id, "metadata.json")); err != nil {
			t.Fatal(err)
		}
		if err := syscall.Flock(int(lease.Fd()), syscall.LOCK_UN); err != nil {
			t.Fatal(err)
		}
		s.lifecycle(t, "rm", id).checkCode(t, 0)
	})
}

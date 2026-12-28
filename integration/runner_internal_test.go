//go:build linux && integration

package integration_test

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestRunnerCleanup(t *testing.T) {
	directory := t.TempDir()
	log := filepath.Join(directory, "commands")
	binary := writeFixture(t, directory, "bmc", "#!/bin/sh\necho \"$*\" >> '"+log+"'\ncase \"$1\" in ps) echo 0123456789abcdef0123456789abcdef;; esac\n", 0755)
	s := suite{binary: binary, dataRoot: directory}
	if err := s.cleanupContainers(false); err != nil {
		t.Fatal(err)
	}
	if err := s.cleanupContainers(true); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(log)
	if err != nil {
		t.Fatal(err)
	}
	want := "ps --data-root " + directory + " -aq\nstop --data-root " + directory + " -t 0 0123456789abcdef0123456789abcdef\nps --data-root " + directory + " -aq\nrm --data-root " + directory + " 0123456789abcdef0123456789abcdef\n"
	if string(raw) != want {
		t.Fatalf("cleanup = %q, want %q", raw, want)
	}
}

func TestRunnerCleanupErrors(t *testing.T) {
	for _, tc := range []struct {
		name, script string
		want         string
	}{{"list_failure", "exit 17", "cleanup ps"}, {"stop_failure", "case \"$1\" in ps) echo 0123456789abcdef0123456789abcdef;; stop) echo failed >&2; exit 19;; esac", "failed"}, {"missing_root", "exit 99", ""}} {
		t.Run(tc.name, func(t *testing.T) {
			directory := t.TempDir()
			binary := writeFixture(t, directory, "bmc", "#!/bin/sh\n"+tc.script+"\n", 0755)
			root := directory
			if tc.name == "missing_root" {
				root = filepath.Join(directory, "missing")
			}
			err := (suite{binary: binary, dataRoot: root}).cleanupContainers(false)
			if tc.want == "" {
				if err != nil {
					t.Fatal(err)
				}
			} else if err == nil || !strings.Contains(err.Error(), tc.want) {
				t.Fatalf("error = %v, want %q", err, tc.want)
			}
		})
	}
}

func TestRunnerCleanupFailurePreservesDirectory(t *testing.T) {
	for _, failure := range []string{"ps", "stop", "rm"} {
		t.Run(failure, func(t *testing.T) {
			directory := t.TempDir()
			root := filepath.Join(directory, "data")
			if err := os.Mkdir(root, 0700); err != nil {
				t.Fatal(err)
			}
			marker := writeFixture(t, root, "state", "active namespace state", 0600)
			binary := writeFixture(t, directory, "bmc", "#!/bin/sh\ncase \"$1\" in "+failure+") exit 19;; ps) echo container-id;; esac\n", 0755)
			s := suite{binary: binary, dataRoot: root, cleanupFailed: new(atomic.Bool)}
			if err := s.cleanupContainers(failure == "rm"); err == nil {
				t.Fatal("expected cleanup failure")
			}
			if err := os.WriteFile(binary, []byte("#!/bin/sh\nexit 0\n"), 0755); err != nil {
				t.Fatal(err)
			}
			if err := s.cleanupContainers(true); err != nil {
				t.Fatal(err)
			}
			// 宿主 mountinfo 看不到独立 namespace 中仍然活跃的挂载。
			err := s.removeDirectory(directory, func(string) ([]byte, error) { return nil, nil })
			if err == nil || !strings.Contains(err.Error(), "preserve") {
				t.Fatalf("directory cleanup = %v", err)
			}
			for _, command := range []string{"ps --data-root", "stop --data-root", "rm --data-root", root} {
				if !strings.Contains(err.Error(), command) {
					t.Fatalf("missing recovery command %q: %v", command, err)
				}
			}
			raw, err := os.ReadFile(marker)
			if err != nil || string(raw) != "active namespace state" {
				t.Fatalf("state not preserved: %q, %v", raw, err)
			}
		})
	}
}

func TestLifecycleResult(t *testing.T) {
	directory := t.TempDir()
	for _, tc := range []struct {
		name, script string
		code         int
	}{
		{"success", "printf output; printf diagnostic >&2", 0},
		{"exit_status", "printf output; printf diagnostic >&2; exit 17", 17},
	} {
		t.Run(tc.name, func(t *testing.T) {
			binary := writeFixture(t, directory, tc.name, "#!/bin/sh\n"+tc.script+"\n", 0755)
			r, err := (suite{binary: binary}).lifecycleResult(context.Background(), "ps")
			if err != nil {
				t.Fatal(err)
			}
			r.check(t, tc.code, "output")
			if r.stderr != "diagnostic" {
				t.Fatalf("stderr = %q", r.stderr)
			}
		})
	}
	t.Run("timeout", func(t *testing.T) {
		binary := writeFixture(t, directory, "slow", "#!/bin/sh\nexec sleep 10\n", 0755)
		ctx, cancel := context.WithTimeout(context.Background(), 100*time.Millisecond)
		defer cancel()
		_, err := (suite{binary: binary}).lifecycleResult(ctx, "ps")
		if !errors.Is(err, context.DeadlineExceeded) || !strings.Contains(err.Error(), "timed out") {
			t.Fatalf("error = %v, want timeout", err)
		}
	})
	t.Run("start_failure", func(t *testing.T) {
		_, err := (suite{binary: filepath.Join(directory, "missing")}).lifecycleResult(context.Background(), "ps")
		if err == nil || !strings.Contains(err.Error(), "ps") {
			t.Fatalf("error = %v, want start failure", err)
		}
	})
}

func TestRunnerCancellation(t *testing.T) {
	directory := t.TempDir()
	marker := filepath.Join(directory, "terminated")
	binary := writeFixture(t, directory, "child", "#!/bin/sh\ntrap 'echo stopped > \""+marker+"\"; exit 0' TERM\necho ready\nwhile :; do sleep 1; done\n", 0755)
	p := (suite{binary: binary, image: "unused"}).start(t, nil, nil)
	p.await(t, "ready\n")
	if err := p.cmd.Cancel(); err != nil {
		t.Fatal(err)
	}
	p.wait(t).checkCode(t, 0)
	if _, err := os.Stat(marker); err != nil {
		t.Fatalf("child did not finish cleanup: %v", err)
	}
}

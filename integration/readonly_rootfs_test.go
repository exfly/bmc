//go:build linux && integration

package integration_test

import (
	"os"
	"path/filepath"
	"testing"
)

func TestReadonlyRootfs(t *testing.T) {
	t.Run("default_writable", func(t *testing.T) {
		s := newSuite(t)
		s.run(t, nil, "", "/bin/sh", "-c", "echo writable > /bmc-new; cat /bmc-new").check(t, 0, "writable\n")
	})
	t.Run("root_readonly_dev_writable", func(t *testing.T) {
		s := newSuite(t)
		s.run(t, []string{"--read-only"}, "", "/bin/sh", "-c", "! touch /bmc-new && echo dev > /dev/bmc-new && cat /dev/bmc-new").check(t, 0, "dev\n")
	})
	t.Run("independent_bind_writable", func(t *testing.T) {
		s := newSuite(t)
		source := t.TempDir()
		s.run(t, []string{"--read-only", "-v", source + ":/data"}, "", "/bin/sh", "-c", "! touch /bmc-new && echo bind > /data/new").checkCode(t, 0)
		raw, err := os.ReadFile(filepath.Join(source, "new"))
		if err != nil || string(raw) != "bind\n" {
			t.Fatalf("bind = %q, %v", raw, err)
		}
	})
}

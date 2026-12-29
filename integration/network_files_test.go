//go:build linux && integration

package integration_test

import (
	"os"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestNetworkFiles(t *testing.T) {
	t.Parallel()

	t.Run("defaults_match_host_and_readonly", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		for _, path := range []string{"/etc/hosts", "/etc/resolv.conf"} {
			raw, err := os.ReadFile(path)
			require.NoError(t, err)
			s.run(t, nil, "", "/bin/cat", path).check(t, 0, string(raw))
			s.run(t, nil, "", "/bin/sh", "-c", networkReadOnlyProbe, "sh", path).checkCode(t, 0)
		}
	})
	for _, path := range []string{"/etc/hosts", "/etc/resolv.conf"} {
		t.Run("override_"+path, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			source := writeFixture(t, t.TempDir(), "override", "fixture-network\n", 0644)
			s.run(t, []string{"-v", source + ":" + path + ":ro"}, "", "/bin/cat", path).check(t, 0, "fixture-network\n")
			other := "/etc/hosts"
			if path == other {
				other = "/etc/resolv.conf"
			}
			raw, err := os.ReadFile(other)
			require.NoError(t, err)
			s.run(t, []string{"-v", source + ":" + path + ":ro"}, "", "/bin/cat", other).check(t, 0, string(raw))
		})
	}
	t.Run("explicit_network_files_and_file_volume", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)

		source := t.TempDir()
		hosts := writeFixture(t, source, "hosts", "127.0.0.1 custom-host\n", 0644)
		resolv := writeFixture(t, source, "resolv.conf", "nameserver 192.0.2.1\n", 0644)
		s.run(t, []string{"-v", hosts + ":/etc/hosts:ro", "--mount", "src=" + resolv + ",dst=/etc/resolv.conf,readonly"}, "", "/bin/sh", "-c", "cat /etc/hosts /etc/resolv.conf").
			check(t, 0, "127.0.0.1 custom-host\nnameserver 192.0.2.1\n")
	})
}

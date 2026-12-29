//go:build linux && integration

package integration_test

import (
	"os"
	"path/filepath"
	"strconv"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestRetention(t *testing.T) {
	t.Parallel()

	for _, code := range []int{0, 7} {
		t.Run("retained_exit_"+strconv.Itoa(code), func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			s.run(t, nil, "", "/bin/sh", "-c", "echo retained > /bmc-retained; exit "+strconv.Itoa(code)).
				checkCode(t, code)
			id := s.onlyID(t)
			raw, err := os.ReadFile(filepath.Join(s.dataRoot, id, "rootfs", "bmc-retained"))
			require.NoError(t, err, "retained layer = %q, %v", raw, err)
			require.Equal(t, "retained\n", string(raw), "retained layer = %q, %v", raw, err)
		})
	}
	for _, tc := range []struct {
		name string
		args []string
		code int
	}{{"success", []string{"/bin/true"}, 0}, {"nonzero", []string{"/bin/sh", "-c", "exit 7"}, 7}, {"missing", []string{"/missing"}, 127}, {"permission", []string{"/etc/hosts"}, 126}} {
		t.Run("auto_remove_"+tc.name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			s.run(t, []string{"--rm"}, "", tc.args...).checkCode(t, tc.code)
			{
				ids := s.ids(t)
				require.Empty(t, ids, "retained IDs: %v", ids)
			}
		})
	}
}

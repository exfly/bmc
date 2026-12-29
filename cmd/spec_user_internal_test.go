package cmd

import (
	"math"
	"testing"

	"github.com/moby/sys/user"
	spec "github.com/opencontainers/runtime-spec/specs-go"
	"github.com/stretchr/testify/require"
)

func TestSpecUserIDs(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		name    string
		account user.ExecUser
		invalid bool
	}{
		{name: "valid", account: user.ExecUser{Uid: 42, Gid: 43, Sgids: []int{44}}},
		{name: "negative uid", account: user.ExecUser{Uid: -1}, invalid: true},
		{name: "negative gid", account: user.ExecUser{Gid: -1}, invalid: true},
		{name: "negative supplementary gid", account: user.ExecUser{Sgids: []int{-1}}, invalid: true},
		{name: "maximum", account: user.ExecUser{Uid: math.MaxUint32, Gid: math.MaxUint32}},
		{name: "overflow", account: user.ExecUser{Uid: math.MaxUint32 + 1}, invalid: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			t.Parallel()
			got, err := specUser(&test.account)
			if test.invalid {
				require.ErrorContains(t, err, "invalid container user ID")
				return
			}
			require.NoError(t, err)
			if test.name == "valid" {
				require.Equal(t, spec.User{UID: 42, GID: 43, AdditionalGids: []uint32{44}}, got)
			}
		})
	}
}

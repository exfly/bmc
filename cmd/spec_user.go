package cmd

import (
	"math"

	"github.com/moby/sys/user"
	spec "github.com/opencontainers/runtime-spec/specs-go"
	"github.com/samber/oops"
)

func containerUserID(value int) (uint32, error) {
	if value < 0 || uint64(value) > math.MaxUint32 {
		return 0, oops.Errorf("invalid container user ID %d", value)
	}
	return uint32(value), nil
}

func specUser(account *user.ExecUser) (spec.User, error) {
	var result spec.User
	var err error
	result.UID, err = containerUserID(account.Uid)
	if err != nil {
		return result, err
	}
	result.GID, err = containerUserID(account.Gid)
	if err != nil {
		return result, err
	}
	for _, value := range account.Sgids {
		gid, gidErr := containerUserID(value)
		if gidErr != nil {
			return result, gidErr
		}
		result.AdditionalGids = append(result.AdditionalGids, gid)
	}
	return result, nil
}

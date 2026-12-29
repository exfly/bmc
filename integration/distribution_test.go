//go:build linux && integration

package integration_test

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestDistributionOSRelease(t *testing.T) {
	t.Parallel()

	directory := os.Getenv("BMC_DISTRO_IMAGES")
	if directory == "" {
		t.Skip("single-image mode: BMC_DISTRO_IMAGES is not set")
	}
	for _, image := range distributionImages() {
		t.Run(image.name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(t)
			s.image = filepath.Join(directory, image.name+".tar")
			info, err := os.Stat(s.image)
			require.NoError(t, err)
			require.True(t, info.Mode().IsRegular(), "distribution image is not a nonempty regular file: %s", s.image)
			require.NotZero(t, info.Size(), "distribution image is not a nonempty regular file: %s", s.image)
			r := s.run(t, []string{"--rm"}, "", "cat", "/etc/os-release")
			r.checkCode(t, 0)
			require.NoError(t, validateDistributionOSRelease(r.stdout, image.id, image.version))
		})
	}
}

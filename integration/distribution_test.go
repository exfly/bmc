//go:build linux && integration

package integration_test

import (
	"os"
	"path/filepath"
	"testing"
)

func TestDistributionOSRelease(t *testing.T) {
	directory := os.Getenv("BMC_DISTRO_IMAGES")
	if directory == "" {
		t.Skip("single-image mode: BMC_DISTRO_IMAGES is not set")
	}
	for _, image := range distributionImages {
		t.Run(image.name, func(t *testing.T) {
			s := newSuite(t)
			s.image = filepath.Join(directory, image.name+".tar")
			if info, err := os.Stat(s.image); err != nil {
				t.Fatal(err)
			} else if !info.Mode().IsRegular() || info.Size() == 0 {
				t.Fatalf("distribution image is not a nonempty regular file: %s", s.image)
			}
			r := s.run(t, []string{"--rm"}, "", "cat", "/etc/os-release")
			r.checkCode(t, 0)
			if err := validateDistributionOSRelease(r.stdout, image.id, image.version); err != nil {
				t.Fatal(err)
			}
		})
	}
}

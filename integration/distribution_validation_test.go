package integration_test

import (
	"fmt"
	"regexp"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
)

func distributionImages() []struct{ name, id, version, sample string } {
	return []struct {
		name, id, version, sample string
	}{
		{"rockylinux-9", "rocky", `9(\.[0-9]+)*`, "9.7"},
		{"rockylinux-10", "rocky", `10(\.[0-9]+)*`, "10.1"},
		{"debian-13", "debian", `13(\.[0-9]+)*`, "13"},
		{"alpine-edge", "alpine", "", ""},
		{"ubuntu-26.04", "ubuntu", `26\.04`, "26.04"},
	}
}

func validateDistributionOSRelease(output, id, version string) error {
	values := make(map[string]string)
	for line := range strings.SplitSeq(output, "\n") {
		key, value, ok := strings.Cut(line, "=")
		if ok {
			values[key] = strings.Trim(value, `"'`)
		}
	}
	if values["ID"] != id ||
		(version != "" && !regexp.MustCompile("^("+version+")$").MatchString(values["VERSION_ID"])) {
		return fmt.Errorf("want ID=%s VERSION_ID matching %s; os-release:\n%s", id, version, output)
	}
	return nil
}

func TestDistributionOSReleaseValidation(t *testing.T) {
	t.Parallel()

	for _, image := range distributionImages() {
		t.Run(image.name, func(t *testing.T) {
			t.Parallel()

			for _, tc := range []struct {
				name, output string
				valid        bool
			}{
				{"unquoted", "ID=" + image.id + "\nVERSION_ID=" + image.sample + "\n", true},
				{"quoted", "NAME=Linux\nID=\"" + image.id + "\"\nVERSION_ID=\"" + image.sample + "\"\n", true},
				{"wrong ID", "ID=other\nVERSION_ID=" + image.sample + "\n", false},
				{"wrong version", "ID=" + image.id + "\nVERSION_ID=edge\n", image.name == "alpine-edge"},
				{"version suffix", "ID=" + image.id + "\nVERSION_ID=" + image.sample + "x\n", image.name == "alpine-edge"},
				{"missing version", "ID=" + image.id + "\n", image.name == "alpine-edge"},
				{"wrong ID without version", "ID=other\n", false},
				{"missing ID", "VERSION_ID=" + image.sample + "\n", false},
				{"empty", "", false},
			} {
				t.Run(tc.name, func(t *testing.T) {
					t.Parallel()

					err := validateDistributionOSRelease(tc.output, image.id, image.version)
					require.Equal(t, tc.valid, (err == nil), "validation = %v, want valid=%v", err, tc.valid)
				})
			}
		})
	}
}

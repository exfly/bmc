package integration_test

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

const lifecycleTimeout = 30 * time.Second

const networkReadOnlyProbe = `! ( : >> "$1" )`

func TestNetworkReadOnlyProbePreservesContent(t *testing.T) {
	path := filepath.Join(t.TempDir(), "network-file")
	const content = "original network configuration\n"
	if err := os.WriteFile(path, []byte(content), 0600); err != nil {
		t.Fatal(err)
	}
	err := exec.Command("/bin/sh", "-c", networkReadOnlyProbe, "sh", path).Run()
	if status, ok := err.(*exec.ExitError); !ok || status.ExitCode() != 1 {
		t.Fatalf("writable file probe = %v, want exit 1", err)
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if string(raw) != content {
		t.Fatalf("probe changed content to %q", raw)
	}
}

func TestLifecycleTimeoutBudget(t *testing.T) {
	if lifecycleTimeout < 30*time.Second {
		t.Fatalf("lifecycle timeout %s must include startup, default TERM wait and KILL confirmation", lifecycleTimeout)
	}
}

func TestIntegrationRemovalSafety(t *testing.T) {
	directory := t.TempDir()
	path := filepath.Join(directory, "mounted")
	if err := os.Mkdir(path, 0700); err != nil {
		t.Fatal(err)
	}
	writePath := filepath.Join(path, "marker")
	if err := os.WriteFile(writePath, []byte("keep"), 0600); err != nil {
		t.Fatal(err)
	}
	err := removeIntegrationDirectory(directory, func(string) ([]byte, error) { return []byte("24 1 0:1 / " + path + " rw - tmpfs tmpfs rw\n"), nil })
	if err == nil {
		t.Fatal("removed directory containing a mount")
	}
	if _, err := os.Stat(writePath); err != nil {
		t.Fatal(err)
	}
	if err := removeIntegrationDirectory(directory, func(string) ([]byte, error) { return nil, fmt.Errorf("unavailable") }); err == nil {
		t.Fatal("removed directory without mount information")
	}
	if err := removeIntegrationDirectory(directory, func(string) ([]byte, error) { return []byte("24 1 0:1 / /outside rw - tmpfs tmpfs rw\n"), nil }); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(directory); !os.IsNotExist(err) {
		t.Fatalf("directory remains: %v", err)
	}
}

func removeIntegrationDirectory(directory string, readFile func(string) ([]byte, error)) error {
	raw, err := readFile("/proc/self/mountinfo")
	if err != nil {
		return fmt.Errorf("preserve temporary directory: read mounts: %w", err)
	}
	unescape := strings.NewReplacer(`\040`, " ", `\011`, "\t", `\012`, "\n", `\134`, `\`)
	for _, line := range strings.Split(string(raw), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 5 {
			continue
		}
		mount := unescape.Replace(fields[4])
		if mount == directory || strings.HasPrefix(mount, directory+string(filepath.Separator)) {
			return fmt.Errorf("preserve temporary directory: mount remains at %s", mount)
		}
	}
	return os.RemoveAll(directory)
}

func validateIntegrationConfig(binary, image string) error {
	if binary == "" {
		return fmt.Errorf("BMC_BIN is required")
	}
	if !filepath.IsAbs(binary) {
		return fmt.Errorf("BMC_BIN must be absolute")
	}
	if image == "" {
		return fmt.Errorf("IMAGE_TAR is required")
	}
	return nil
}

func integrationRunArguments(root, image string, options, args []string) []string {
	argv := append([]string{"run", "--data-root", root}, options...)
	return append(append(argv, image), args...)
}

func TestIntegrationRunArguments(t *testing.T) {
	root := filepath.Join(t.TempDir(), "data")
	got := integrationRunArguments(root, "image.tar", []string{"--rm", "-i"}, []string{"echo", "", "--help"})
	want := []string{"run", "--data-root", root, "--rm", "-i", "image.tar", "echo", "", "--help"}
	if strings.Join(got, "\x00") != strings.Join(want, "\x00") {
		t.Fatalf("argv = %q, want %q", got, want)
	}
}

func TestIntegrationExplicitNetwork(t *testing.T) {
	got := integrationRunArguments("/data", "image.tar", []string{"--network=host"}, []string{"echo"})
	want := []string{"run", "--data-root", "/data", "--network=host", "image.tar", "echo"}
	if strings.Join(got, "\x00") != strings.Join(want, "\x00") {
		t.Fatalf("argv = %q, want %q", got, want)
	}
}

func TestIntegrationConfig(t *testing.T) {
	for _, tc := range []struct {
		name, binary, image, want string
	}{
		{"missing binary", "", "/image.tar", "BMC_BIN"},
		{"relative binary", "./bmc", "/image.tar", "absolute"},
		{"missing image", "/bmc", "", "IMAGE_TAR"},
		{"valid", "/bmc", "/image.tar", ""},
		{"relative image", "/bmc", "image.tar", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := validateIntegrationConfig(tc.binary, tc.image)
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

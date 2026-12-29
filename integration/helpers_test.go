package integration_test

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

const lifecycleTimeout = 30 * time.Second

const networkReadOnlyProbe = `! ( : >> "$1" )`

func TestNetworkReadOnlyProbePreservesContent(t *testing.T) {
	t.Parallel()

	path := filepath.Join(t.TempDir(), "network-file")
	const content = "original network configuration\n"
	require.NoError(t, os.WriteFile(path, []byte(content), 0600))
	err := exec.Command("/bin/sh", "-c", networkReadOnlyProbe, "sh", path).Run()
	{
		var status *exec.ExitError
		ok := errors.As(err, &status)
		require.True(t, ok, "writable file probe = %v, want exit 1", err)
		require.Equal(t, 1, status.ExitCode(), "writable file probe = %v, want exit 1", err)
	}
	raw, err := os.ReadFile(path)
	require.NoError(t, err)
	require.Equal(t, content, string(raw), "probe changed content to %q", raw)
}

func TestLifecycleTimeoutBudget(t *testing.T) {
	t.Parallel()

	require.GreaterOrEqual(
		t,
		lifecycleTimeout,
		30*time.Second,
		"lifecycle timeout %s must include startup, default TERM wait and KILL confirmation",
		lifecycleTimeout,
	)
}

func TestIntegrationRemovalSafety(t *testing.T) {
	t.Parallel()

	directory := t.TempDir()
	path := filepath.Join(directory, "mounted")
	require.NoError(t, os.Mkdir(path, 0700))
	writePath := filepath.Join(path, "marker")
	require.NoError(t, os.WriteFile(writePath, []byte("keep"), 0600))
	err := removeIntegrationDirectory(
		directory,
		func(string) ([]byte, error) { return []byte("24 1 0:1 / " + path + " rw - tmpfs tmpfs rw\n"), nil },
	)
	require.Error(t, err, "removed directory containing a mount")
	{
		_, errInner := os.Stat(writePath)
		require.NoError(t, errInner)
	}
	{
		errInner := removeIntegrationDirectory(
			directory,
			func(string) ([]byte, error) { return nil, fmt.Errorf("unavailable") },
		)
		require.Error(t, errInner, "removed directory without mount information")
	}
	require.NoError(
		t,
		removeIntegrationDirectory(
			directory,
			func(string) ([]byte, error) { return []byte("24 1 0:1 / /outside rw - tmpfs tmpfs rw\n"), nil },
		),
	)
	{
		_, errInner := os.Stat(directory)
		require.ErrorIs(t, errInner, os.ErrNotExist, "directory remains: %v", errInner)
	}
}

func removeIntegrationDirectory(directory string, readFile func(string) ([]byte, error)) error {
	raw, err := readFile("/proc/self/mountinfo")
	if err != nil {
		return fmt.Errorf("preserve temporary directory: read mounts: %w", err)
	}
	unescape := strings.NewReplacer(`\040`, " ", `\011`, "\t", `\012`, "\n", `\134`, `\`)
	for line := range strings.SplitSeq(string(raw), "\n") {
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
	t.Parallel()

	root := filepath.Join(t.TempDir(), "data")
	got := integrationRunArguments(root, "image.tar", []string{"--rm", "-i"}, []string{"echo", "", "--help"})
	want := []string{"run", "--data-root", root, "--rm", "-i", "image.tar", "echo", "", "--help"}
	require.Equal(t, strings.Join(want, "\x00"), strings.Join(got, "\x00"), "argv = %q, want %q", got, want)
}

func TestIntegrationExplicitNetwork(t *testing.T) {
	t.Parallel()

	got := integrationRunArguments("/data", "image.tar", []string{"--network=host"}, []string{"echo"})
	want := []string{"run", "--data-root", "/data", "--network=host", "image.tar", "echo"}
	require.Equal(t, strings.Join(want, "\x00"), strings.Join(got, "\x00"), "argv = %q, want %q", got, want)
}

func TestIntegrationConfig(t *testing.T) {
	t.Parallel()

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
			t.Parallel()

			err := validateIntegrationConfig(tc.binary, tc.image)
			if tc.want == "" {
				require.NoError(t, err)
			} else {
				require.ErrorContains(t, err, tc.want, "error = %v, want %q", err, tc.want)
			}
		})
	}
}

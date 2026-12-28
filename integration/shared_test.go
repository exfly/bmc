//go:build linux && integration

package integration_test

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"github.com/creack/pty"
	"golang.org/x/term"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
)

func newSuite(t *testing.T) suite {
	t.Helper()
	if os.Geteuid() != 0 {
		t.Skip("requires an isolated Linux environment running as root")
	}
	binary, image := os.Getenv("BMC_BIN"), os.Getenv("IMAGE_TAR")
	if err := validateIntegrationConfig(binary, image); err != nil {
		t.Fatal(err)
	}
	directory, err := os.MkdirTemp("", "bmc-integration-")
	if err != nil {
		t.Fatal(err)
	}
	s := suite{binary: binary, image: image, dataRoot: filepath.Join(directory, "data"), cleanupFailed: new(atomic.Bool)}
	t.Cleanup(func() {
		if err := s.removeDirectory(directory, os.ReadFile); err != nil {
			t.Error(err)
		}
	})
	return s
}

func (s suite) variant(t *testing.T, overrides map[string]any, layers ...fixtureLayer) suite {
	t.Helper()
	destination := filepath.Join(t.TempDir(), "image.tar")
	if err := buildImageFixture(s.image, destination, overrides, layers); err != nil {
		t.Fatal(err)
	}
	s.image = destination
	return s
}

func (s suite) ids(t *testing.T) []string {
	t.Helper()
	r := s.lifecycle(t, "ps", "-aq")
	r.checkCode(t, 0)
	return strings.Fields(r.stdout)
}

func (s suite) onlyID(t *testing.T) string {
	t.Helper()
	ids := s.ids(t)
	if len(ids) != 1 {
		t.Fatalf("IDs = %q", ids)
	}
	return ids[0]
}

func writeFixture(t *testing.T, directory, name, content string, mode os.FileMode) string {
	t.Helper()
	path := filepath.Join(directory, name)
	if err := os.WriteFile(path, []byte(content), mode); err != nil {
		t.Fatal(err)
	}
	return path
}

func openTerminal(t *testing.T) (*os.File, *os.File, *term.State) {
	t.Helper()
	master, slave, err := pty.Open()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { master.Close(); slave.Close() })
	before, err := term.GetState(int(slave.Fd()))
	if err != nil {
		t.Fatal(err)
	}
	return master, slave, before
}

func checkTerminal(t *testing.T, slave *os.File, before *term.State) {
	t.Helper()
	after, err := term.GetState(int(slave.Fd()))
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(before, after) {
		t.Fatal("terminal state was not restored")
	}
}

func (s suite) lifecycle(t *testing.T, name string, args ...string) result {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), lifecycleTimeout)
	defer cancel()
	r, err := s.lifecycleResult(ctx, name, args...)
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func (s suite) lifecycleResult(ctx context.Context, name string, args ...string) (result, error) {
	argv := append([]string{name, "--data-root", s.dataRoot}, args...)
	command := exec.CommandContext(ctx, s.binary, argv...)
	var stdout, stderr bytes.Buffer
	command.Stdout = &stdout
	command.Stderr = &stderr
	code := 0
	err := command.Run()
	if ctx.Err() != nil {
		return result{}, fmt.Errorf("%s timed out: %w\nstdout: %s\nstderr: %s", name, ctx.Err(), stdout.String(), stderr.String())
	}
	if err != nil {
		var status *exec.ExitError
		if !errors.As(err, &status) {
			return result{}, fmt.Errorf("%s: %w", name, err)
		}
		code = status.ExitCode()
	}
	return result{code, stdout.String(), stderr.String()}, nil
}

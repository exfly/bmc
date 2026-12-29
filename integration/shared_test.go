//go:build linux && integration

package integration_test

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"

	"github.com/creack/pty"
	"github.com/stretchr/testify/require"
	"golang.org/x/term"
)

func newSuite(t *testing.T) suite {
	t.Helper()
	if os.Geteuid() != 0 {
		t.Skip("requires an isolated Linux environment running as root")
	}
	binary, image := os.Getenv("BMC_BIN"), os.Getenv("IMAGE_TAR")
	require.NoError(t, validateIntegrationConfig(binary, image))
	//nolint:usetesting // 容器清理失败时必须保留目录，t.TempDir 会在测试结束时无条件删除。
	directory, err := os.MkdirTemp("", "bmc-integration-")
	require.NoError(t, err)
	s := suite{
		binary:        binary,
		image:         image,
		dataRoot:      filepath.Join(directory, "data"),
		cleanupFailed: new(atomic.Bool),
	}
	t.Cleanup(func() {
		if errInner := s.removeDirectory(directory, os.ReadFile); errInner != nil {
			t.Error(errInner)
		}
	})
	return s
}

func (s suite) variant(t *testing.T, overrides map[string]any, layers ...fixtureLayer) suite {
	t.Helper()
	destination := filepath.Join(t.TempDir(), "image.tar")
	require.NoError(t, buildImageFixture(s.image, destination, overrides, layers))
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
	require.Len(t, ids, 1, "IDs = %q", ids)
	return ids[0]
}

func writeFixture(t *testing.T, directory, name, content string, mode os.FileMode) string {
	t.Helper()
	path := filepath.Join(directory, name)
	// 防止并行 fork 短暂继承脚本的可写描述符，导致执行时报 ETXTBSY。
	syscall.ForkLock.RLock()
	defer syscall.ForkLock.RUnlock()
	require.NoError(t, os.WriteFile(path, []byte(content), mode))
	return path
}

func openTerminal(t *testing.T) (*os.File, *os.File, *term.State) {
	t.Helper()
	master, slave, err := pty.Open()
	require.NoError(t, err)
	t.Cleanup(func() { master.Close(); slave.Close() })
	before, err := term.GetState(int(slave.Fd()))
	require.NoError(t, err)
	return master, slave, before
}

func checkTerminal(t *testing.T, slave *os.File, before *term.State) {
	t.Helper()
	after, err := term.GetState(int(slave.Fd()))
	require.NoError(t, err)
	require.Equal(t, before, after, "terminal state was not restored")
}

func (s suite) lifecycle(t *testing.T, name string, args ...string) result {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), lifecycleTimeout)
	defer cancel()
	r, err := s.lifecycleResult(ctx, name, args...)
	require.NoError(t, err)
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
		return result{}, fmt.Errorf(
			"%s timed out: %w\nstdout: %s\nstderr: %s",
			name,
			ctx.Err(),
			stdout.String(),
			stderr.String(),
		)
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

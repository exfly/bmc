package cmd_test

import (
	tarfmt "archive/tar"
	"os"
	"path/filepath"
	"syscall"
	"testing"

	"github.com/exfly/bmc/cmd"

	"github.com/stretchr/testify/require"
)

func writeTestFile(t *testing.T, path string, content []byte) {
	t.Helper()
	require.NoError(t, os.MkdirAll(filepath.Dir(path), 0755))
	// 防止并行 fork 短暂继承脚本的可写描述符，导致执行时报 ETXTBSY。
	syscall.ForkLock.RLock()
	defer syscall.ForkLock.RUnlock()
	require.NoError(t, os.WriteFile(path, content, 0600))
}
func writeTestTar(t *testing.T, path string, files map[string]string) {
	t.Helper()
	require.NoError(t, os.MkdirAll(filepath.Dir(path), 0755))
	file, err := os.Create(path)
	require.NoError(t, err)
	archive := tarfmt.NewWriter(file)
	for name, content := range files {
		mode := int64(0644)
		if name == "bin/echo" {
			mode = 0755
		}
		require.NoError(
			t,
			archive.WriteHeader(
				&tarfmt.Header{Name: name, Mode: mode, Uid: os.Getuid(), Gid: os.Getgid(), Size: int64(len(content))},
			),
		)
		_, err = archive.Write([]byte(content))
		require.NoError(t, err)
	}
	require.NoError(t, archive.Close())
	require.NoError(t, file.Close())
}
func TestCopyFile(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	src, dest := filepath.Join(dir, "source"), filepath.Join(dir, "dest")
	data := []byte{0, 1, 2, 255}
	writeTestFile(t, src, data)
	require.NoError(t, cmd.CopyFile(dest, src))
	got, err := os.ReadFile(dest)
	require.NoError(t, err)
	require.Equal(t, data, got)
	require.Error(t, cmd.CopyFile(dest, filepath.Join(dir, "missing")))
	require.Error(t, cmd.CopyFile(dir, src))
}

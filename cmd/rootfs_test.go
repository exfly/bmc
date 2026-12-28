package cmd

import (
	tarfmt "archive/tar"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func writeTestFile(t *testing.T, path string, content []byte) {
	t.Helper()
	require.NoError(t, os.MkdirAll(filepath.Dir(path), 0755))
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
		require.NoError(t, archive.WriteHeader(&tarfmt.Header{Name: name, Mode: mode, Uid: os.Getuid(), Gid: os.Getgid(), Size: int64(len(content))}))
		_, err = archive.Write([]byte(content))
		require.NoError(t, err)
	}
	require.NoError(t, archive.Close())
	require.NoError(t, file.Close())
}
func TestCopyFile(t *testing.T) {
	dir := t.TempDir()
	src, dest := filepath.Join(dir, "source"), filepath.Join(dir, "dest")
	data := []byte{0, 1, 2, 255}
	writeTestFile(t, src, data)
	require.NoError(t, CopyFile(dest, src))
	got, err := os.ReadFile(dest)
	require.NoError(t, err)
	require.Equal(t, data, got)
	require.Error(t, CopyFile(dest, filepath.Join(dir, "missing")))
	require.Error(t, CopyFile(dir, src))
}

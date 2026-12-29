package cmd

import (
	"archive/tar"
	"bytes"
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestUnpackImageArchive(t *testing.T) {
	t.Parallel()
	for _, name := range []string{"nested/file", "../escape", "/absolute"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			var data bytes.Buffer
			writer := tar.NewWriter(&data)
			require.NoError(t, writer.WriteHeader(&tar.Header{Name: name, Mode: 0600, Size: 3, Typeflag: tar.TypeReg}))
			_, err := writer.Write([]byte("abc"))
			require.NoError(t, err)
			require.NoError(t, writer.Close())
			destination := t.TempDir()
			err = unpackImageArchive(t.Context(), &data, destination)
			if name != "nested/file" {
				require.ErrorContains(t, err, "invalid or duplicate archive path")
				return
			}
			require.NoError(t, err)
			raw, readErr := os.ReadFile(filepath.Join(destination, name))
			require.NoError(t, readErr)
			require.Equal(t, "abc", string(raw))
		})
	}
}

func TestUnpackImageArchiveCanceled(t *testing.T) {
	t.Parallel()
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	require.ErrorIs(t, unpackImageArchive(ctx, bytes.NewReader(nil), t.TempDir()), context.Canceled)
}

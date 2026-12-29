package cmd

import (
	"archive/tar"
	"context"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"testing/fstest"

	"github.com/samber/oops"
	"github.com/stretchr/testify/require"
)

func TestExternalErrorsHaveBusinessStack(t *testing.T) {
	t.Parallel()

	missing := filepath.Join(t.TempDir(), "missing")
	canceled, cancel := context.WithCancel(context.Background())
	cancel()
	for _, tc := range []struct {
		name     string
		call     func() error
		cause    error
		function string
	}{
		{"image mkdir", func() error { _, err := loadImage(context.Background(), os.DevNull, missing); return err }, os.ErrNotExist, "loadImage"},
		{"image directory", func() error {
			return unpackImageEntry(nil, &tar.Header{Typeflag: tar.TypeDir}, filepath.Join(os.DevNull, "child"))
		}, nil, "unpackImageEntry"},
		{"image copy", func() error {
			return unpackImageEntry(strings.NewReader(""), &tar.Header{Typeflag: tar.TypeReg, Size: 1}, filepath.Join(t.TempDir(), "file"))
		}, io.EOF, "unpackImageEntry"},
		{"image cancel", func() error { return unpackImageArchive(canceled, strings.NewReader(""), t.TempDir()) }, context.Canceled, "unpackImageArchive"},
		{"directory", func() error { return privateDirectory(missing) }, os.ErrNotExist, "privateDirectory"},
		{"lock", func() error { _, err := lockFile(filepath.Join(missing, "lock"), false); return err }, os.ErrNotExist, "lockFile"},
		{"metadata read", func() error {
			dir := t.TempDir()
			id := strings.Repeat("a", 32)
			require.NoError(t, os.Mkdir(filepath.Join(dir, id), 0700))
			_, err := readMetadata(dir, id)
			return err
		}, os.ErrNotExist, "readMetadata"},
		{"metadata write", func() error { return writeMetadata(missing, containerMetadata{}) }, os.ErrNotExist, "writeMetadata"},
		{"new container", func() error { _, _, err := newContainer(missing); return err }, os.ErrNotExist, "newContainer"},
		{"copy read", func() error { return CopyFile(filepath.Join(t.TempDir(), "out"), missing) }, os.ErrNotExist, "CopyFile"},
		{"copy write", func() error { return CopyFile(filepath.Join(missing, "out"), os.DevNull) }, os.ErrNotExist, "CopyFile"},
		{"extract write", func() error {
			_, err := extractRuntimeData(missing, fstest.MapFS{"bin/runc": {Data: []byte("runtime")}})
			return err
		}, os.ErrNotExist, "extractRuntimeData"},
		{"runtime cancel", func() error {
			return runRuntime(canceled, t.TempDir(), missing, false, false, io.Discard, io.Discard, nil)
		}, context.Canceled, "runRuntime"},
		{"spec read", func() error { _, err := readSpecConfig(fstest.MapFS{}); return err }, os.ErrNotExist, "readSpecConfig"},
		{"spec decode", func() error {
			_, err := readSpecConfig(fstest.MapFS{"config.json": {Data: []byte("invalid")}})
			return err
		}, nil, "readSpecConfig"},
		{"env scanner", func() error {
			name := filepath.Join(t.TempDir(), "env")
			require.NoError(t, os.WriteFile(name, []byte(strings.Repeat("x", 100000)), 0600))
			return readEnvFile(name, func(string) error { return nil })
		}, nil, "readEnvFile"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			err := tc.call()
			require.Error(t, err)
			if tc.cause != nil {
				require.ErrorIs(t, err, tc.cause)
			}
			var detailed oops.OopsError
			require.ErrorAs(t, err, &detailed)
			require.Error(t, errors.Unwrap(detailed))
			frames := detailed.StackFrames()
			require.NotEmpty(t, frames)
			require.Equal(t, tc.function, frames[0].Function)
			require.NotContains(t, frames[0].File, "_test.go")
		})
	}
}

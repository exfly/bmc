package cmd

import (
	"archive/tar"
	"context"
	"go/parser"
	"go/token"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"testing/fstest"

	"github.com/exfly/bmc/pkg/errors"

	"github.com/stretchr/testify/require"
)

func TestOopsOnlyInProjectErrors(t *testing.T) {
	t.Parallel()
	root := ".."
	err := filepath.WalkDir(root, func(name string, entry fs.DirEntry, walkErr error) error {
		require.NoError(t, walkErr)
		if entry.IsDir() {
			switch entry.Name() {
			case ".git", "node_modules", "tmp", "__pycache__", ".ruff_cache", ".pytest_cache", ".mypy_cache":
				return filepath.SkipDir
			}
			if name == filepath.Join(root, "pkg", "errors") ||
				name == filepath.Join(root, "openspec", "changes", "archive") {
				return filepath.SkipDir
			}
			return nil
		}
		if !strings.HasSuffix(name, ".go") {
			return nil
		}
		tree, parseErr := parser.ParseFile(token.NewFileSet(), name, nil, parser.ImportsOnly)
		require.NoError(t, parseErr)
		for _, imported := range tree.Imports {
			path, unquoteErr := strconv.Unquote(imported.Path.Value)
			require.NoError(t, unquoteErr)
			require.NotEqual(t, "github.com/samber/oops", path, "%s: 只能通过项目 pkg/errors 使用 oops", name)
		}
		return nil
	})
	require.NoError(t, err)
}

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
		{"trusted runtime dependency", func() error {
			_, err := trustedRuntime(runDependencies{runtime: func(string) (string, error) { return "", os.ErrPermission }}, t.TempDir())
			return err
		}, os.ErrPermission, "trustedRuntime"},
		{"runtime exit", func() error {
			bundle := t.TempDir()
			require.NoError(t, os.WriteFile(filepath.Join(bundle, "init.pid"), []byte("1"), 0600))
			return runtimeExitResult(exec.CommandContext(t.Context(), "/bin/sh", "-c", "exit 7").Run(), bundle)
		}, nil, "runtimeExitResult"},
		{"env callback", func() error {
			name := filepath.Join(t.TempDir(), "env")
			require.NoError(t, os.WriteFile(name, []byte("KEY=value\n"), 0600))
			return readEnvFile(name, func(string) error { return os.ErrPermission })
		}, os.ErrPermission, "readEnvFile"},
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
			require.NotEmpty(t, errors.Stacktrace(err))
			require.Error(t, errors.Unwrap(err))
			frame, _, _ := strings.Cut(errors.Stacktrace(err), "\n")
			require.True(t, strings.HasSuffix(frame, " "+tc.function+"()"), frame)
			require.NotContains(t, frame, "_test.go")
		})
	}
}

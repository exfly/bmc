package cmd

import (
	tarfmt "archive/tar"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"

	spec "github.com/opencontainers/runtime-spec/specs-go"
	"github.com/stretchr/testify/require"
)

func writeTestFile(t *testing.T, path string, content []byte) {
	t.Helper()
	require.NoError(t, os.MkdirAll(filepath.Dir(path), 0755))
	require.NoError(t, os.WriteFile(path, content, 0600))
}

func writeTestJSON(t *testing.T, path string, value interface{}) {
	t.Helper()
	raw, err := json.Marshal(value)
	require.NoError(t, err)
	writeTestFile(t, path, raw)
}

func writeTestTar(t *testing.T, path string, files map[string]string) {
	t.Helper()
	require.NoError(t, os.MkdirAll(filepath.Dir(path), 0755))
	file, err := os.Create(path)
	require.NoError(t, err)
	archive := tarfmt.NewWriter(file)
	for name, content := range files {
		require.NoError(t, archive.WriteHeader(&tarfmt.Header{Name: name, Mode: 0644, Size: int64(len(content))}))
		_, err = archive.Write([]byte(content))
		require.NoError(t, err)
	}
	require.NoError(t, archive.Close())
	require.NoError(t, file.Close())
}

func rootfsFixture(t *testing.T) (base, from, to string) {
	t.Helper()
	base = t.TempDir()
	from, to = filepath.Join(base, "origin"), filepath.Join(base, "rootfs")
	writeTestTar(t, filepath.Join(from, "layer.tar"), map[string]string{"etc/hosts": "old", "etc/resolv.conf": "old", "app/value": "layer"})
	writeTestJSON(t, filepath.Join(from, "manifest.json"), []Manifest{{Config: "image.json", Layers: []string{"layer.tar"}}})
	writeTestFile(t, filepath.Join(from, "image.json"), []byte(`{"config":{"Env":["APP=one","VALUE=a=b"]}}`))
	return
}

func TestPrepareRootfs(t *testing.T) {
	base, from, to := rootfsFixture(t)
	writeTestJSON(t, filepath.Join(from, "manifest.json"), []Manifest{
		{Config: "image.json", Layers: []string{"layer.tar"}},
		{Config: "second.json"},
	})
	writeTestFile(t, filepath.Join(from, "second.json"), []byte(`{"config":{"Env":["SECOND=two"]}}`))
	mount := spec.Mount{Type: "none", Source: "/host", Destination: "/app", Options: []string{"rbind", "rw"}}
	require.NoError(t, prepareRootfs(context.Background(), true, base, from, to, []string{"sh", "-c", "echo ok"}, Opts{Mounts: []spec.Mount{mount}}))
	raw, err := os.ReadFile(filepath.Join(base, "config.json"))
	require.NoError(t, err)
	var config spec.Spec
	require.NoError(t, json.Unmarshal(raw, &config))
	require.Equal(t, []string{"APP=one", "VALUE=a=b", "SECOND=two"}, config.Process.Env)
	require.Equal(t, []string{"sh", "-c", "echo ok"}, config.Process.Args)
	require.True(t, config.Process.Terminal)
	require.Contains(t, config.Mounts, mount)
	for _, name := range []string{"hosts", "resolv.conf"} {
		expected, err := os.ReadFile(filepath.Join("/etc", name))
		require.NoError(t, err)
		actual, err := os.ReadFile(filepath.Join(to, "etc", name))
		require.NoError(t, err)
		require.Equal(t, expected, actual)
	}
	content, err := os.ReadFile(filepath.Join(to, "app/value"))
	require.NoError(t, err)
	require.Equal(t, "layer", string(content))
}

func TestPrepareRootfsErrors(t *testing.T) {
	tests := []struct {
		name  string
		alter func(*testing.T, string, string, string)
	}{
		{"missing manifest", func(t *testing.T, b, f, r string) { require.NoError(t, os.Remove(filepath.Join(f, "manifest.json"))) }},
		{"invalid manifest", func(t *testing.T, b, f, r string) { writeTestFile(t, filepath.Join(f, "manifest.json"), []byte("{")) }},
		{"missing layer", func(t *testing.T, b, f, r string) { require.NoError(t, os.Remove(filepath.Join(f, "layer.tar"))) }},
		{"invalid layer", func(t *testing.T, b, f, r string) { writeTestFile(t, filepath.Join(f, "layer.tar"), []byte("not tar")) }},
		{"missing etc", func(t *testing.T, b, f, r string) {
			writeTestTar(t, filepath.Join(f, "layer.tar"), map[string]string{"app/value": "data"})
		}},
		{"hosts is directory", func(t *testing.T, b, f, r string) {
			writeTestJSON(t, filepath.Join(f, "manifest.json"), []Manifest{{Config: "image.json"}})
			require.NoError(t, os.MkdirAll(filepath.Join(r, "etc/hosts"), 0755))
		}},
		{"missing image config", func(t *testing.T, b, f, r string) { require.NoError(t, os.Remove(filepath.Join(f, "image.json"))) }},
		{"invalid image config", func(t *testing.T, b, f, r string) { writeTestFile(t, filepath.Join(f, "image.json"), []byte("{")) }},
		{"config write fails", func(t *testing.T, b, f, r string) {
			require.NoError(t, os.Mkdir(filepath.Join(b, "config.json"), 0755))
		}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			base, from, to := rootfsFixture(t)
			tt.alter(t, base, from, to)
			require.Error(t, prepareRootfs(context.Background(), false, base, from, to, []string{"sh"}, Opts{}))
		})
	}
}

func TestToMap(t *testing.T) {
	got, err := toMap(spec.Mount{Type: "tmpfs", Destination: "/tmp"})
	require.NoError(t, err)
	require.Equal(t, "tmpfs", got["type"])
	require.Equal(t, "/tmp", got["destination"])
	_, err = toMap(make(chan int))
	require.Error(t, err)
	_, err = toMap([]string{"not an object"})
	require.Error(t, err)
	got, err = toMap(nil)
	require.NoError(t, err)
	require.Nil(t, got)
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

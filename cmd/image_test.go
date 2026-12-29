package cmd_test

import (
	tarfmt "archive/tar"
	"bytes"
	"compress/gzip"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"runtime"
	"testing"

	"github.com/exfly/bmc/cmd"

	"github.com/stretchr/testify/require"
)

func dockerArchive(t *testing.T, config string) string {
	t.Helper()
	dir := t.TempDir()
	layer := filepath.Join(dir, "layer.tar")
	writeTestTar(
		t,
		layer,
		map[string]string{
			"etc/hosts":       "fixture",
			"etc/resolv.conf": "fixture",
			"app/value":       "one",
			"bin/echo":        "safe executable fixture",
		},
	)
	raw, err := os.ReadFile(layer)
	require.NoError(t, err)
	manifest, err := json.Marshal([]cmd.Manifest{{Config: "image.json", Layers: []string{"layer.tar"}}})
	require.NoError(t, err)
	config = `{"os":"linux","architecture":"` + runtime.GOARCH + `","config":` + config + `}`
	archive := filepath.Join(dir, "image.tar")
	writeTestTar(
		t,
		archive,
		map[string]string{"manifest.json": string(manifest), "image.json": config, "layer.tar": string(raw)},
	)
	return archive
}

func TestLoadImageAndWhiteouts(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	archive := dockerArchive(t, `{"Cmd":["echo"]}`)
	image, err := cmd.LoadImage(context.Background(), archive, dir)
	require.NoError(t, err)
	require.Equal(t, []string{"echo"}, image.Config.Cmd)
	raw, err := os.ReadFile(filepath.Join(dir, "rootfs/app/value"))
	require.NoError(t, err)
	require.Equal(t, "one", string(raw))
	base := t.TempDir()
	writeTestTar(
		t,
		filepath.Join(base, "one.tar"),
		map[string]string{"app/old": "old", "app/gone": "gone", "other/keep": "keep"},
	)
	writeTestTar(
		t,
		filepath.Join(base, "two.tar"),
		map[string]string{"app/.wh..wh..opq": "", "app/new": "new", "other/.wh.keep": ""},
	)
	files := map[string]string{
		"manifest.json": `[{"Config":"image.json","Layers":["one.tar","two.tar"]}]`,
		"image.json":    `{"os":"linux","architecture":"` + runtime.GOARCH + `","config":{}}`,
	}
	for _, name := range []string{"one.tar", "two.tar"} {
		rawInner, errInner := os.ReadFile(filepath.Join(base, name))
		require.NoError(t, errInner)
		files[name] = string(rawInner)
	}
	archive = filepath.Join(base, "image.tar")
	writeTestTar(t, archive, files)
	bundle := t.TempDir()
	_, err = cmd.LoadImage(context.Background(), archive, bundle)
	require.NoError(t, err)
	for _, name := range []string{"app/old", "app/gone", "other/keep", "app/.wh..wh..opq"} {
		_, err = os.Stat(filepath.Join(bundle, "rootfs", name))
		require.True(t, os.IsNotExist(err), name)
	}
	raw, err = os.ReadFile(filepath.Join(bundle, "rootfs/app/new"))
	require.NoError(t, err)
	require.Equal(t, "new", string(raw))
}

func TestLoadImageRejectsInvalidInput(t *testing.T) {
	t.Parallel()

	for name, files := range map[string]map[string]string{
		"export":            {"etc/hosts": "data"},
		"invalid manifest":  {"manifest.json": "{"},
		"empty manifest":    {"manifest.json": "[]"},
		"multiple images":   {"manifest.json": "[{},{}]"},
		"missing config":    {"manifest.json": `[{"Config":"missing"}]`},
		"invalid config":    {"manifest.json": `[{"Config":"image.json"}]`, "image.json": "{"},
		"reference outside": {"manifest.json": `[{"Config":"../image.json"}]`},
		"invalid platform":  {"manifest.json": `[{"Config":"image.json"}]`, "image.json": `{"os":"windows","architecture":"amd64"}`},
		"missing layer":     {"manifest.json": `[{"Config":"image.json","Layers":["missing"]}]`, "image.json": `{"os":"linux","architecture":"` + runtime.GOARCH + `"}`},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			archive := filepath.Join(t.TempDir(), "image.tar")
			writeTestTar(t, archive, files)
			_, err := cmd.LoadImage(context.Background(), archive, t.TempDir())
			require.Error(t, err)
		})
	}
	_, err := cmd.LoadImage(context.Background(), "/not/a/file", t.TempDir())
	require.Error(t, err)
}

func TestImageBoundaryAndIOErrors(t *testing.T) {
	t.Parallel()

	for _, name := range []string{"origin exists", "cancelled", "invalid tar", "directory entry", "root directory entry", "dot directory", "duplicate", "absolute path", "link entry", "parent is file", "file is directory", "truncated", "root exists", "bad layer", "unsupported metadata", "bad gzip"} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			bundle := t.TempDir()
			archive := dockerArchive(t, `{"Cmd":["echo"]}`)
			ctx := context.Background()
			switch name {
			case "origin exists":
				require.NoError(t, os.Mkdir(filepath.Join(bundle, "origin"), 0700))
			case "cancelled":
				var cancel context.CancelFunc
				ctx, cancel = context.WithCancel(ctx)
				cancel()
			case "invalid tar":
				writeTestFile(t, archive, []byte("not tar"))
			case "root exists":
				require.NoError(t, os.Mkdir(filepath.Join(bundle, "rootfs"), 0700))
			case "unsupported metadata":
				archive = dockerArchive(t, `{"Cmd":["echo"],"Volumes":{"/data":{}}}`)
			case "bad gzip":
				writeTestTar(
					t,
					archive,
					map[string]string{
						"manifest.json": `[{"Config":"image.json","Layers":["bad.gz"]}]`,
						"image.json":    `{"os":"linux","architecture":"` + runtime.GOARCH + `"}`,
						"bad.gz":        string([]byte{0x1f, 0x8b, 0x08}),
					},
				)
			case "bad layer":
				writeTestTar(
					t,
					archive,
					map[string]string{
						"manifest.json": `[{"Config":"image.json","Layers":["bad.tar"]}]`,
						"image.json":    `{"os":"linux","architecture":"` + runtime.GOARCH + `"}`,
						"bad.tar":       "not tar",
					},
				)
			default:
				file, err := os.Create(archive)
				require.NoError(t, err)
				tw := tarfmt.NewWriter(file)
				headers := []*tarfmt.Header{}
				switch name {
				case "directory entry":
					headers = []*tarfmt.Header{{Name: "directory/", Typeflag: tarfmt.TypeDir, Mode: 0700}}
				case "dot directory":
					headers = []*tarfmt.Header{{Name: ".", Typeflag: tarfmt.TypeDir, Mode: 0700}}
				case "root directory entry":
					headers = []*tarfmt.Header{{Name: "./", Typeflag: tarfmt.TypeDir, Mode: 0700}}
				case "duplicate":
					headers = []*tarfmt.Header{{Name: "file", Mode: 0600}, {Name: "file", Mode: 0600}}
				case "absolute path":
					headers = []*tarfmt.Header{{Name: "/invalid", Mode: 0600}}
				case "link entry":
					headers = []*tarfmt.Header{{Name: "link", Typeflag: tarfmt.TypeSymlink, Linkname: "file"}}
				case "parent is file":
					headers = []*tarfmt.Header{{Name: "parent", Mode: 0600}, {Name: "parent/file", Mode: 0600}}
				case "file is directory":
					headers = []*tarfmt.Header{{Name: "parent/file", Mode: 0600}, {Name: "parent", Mode: 0600}}
				case "truncated":
					headers = []*tarfmt.Header{{Name: "file", Mode: 0600, Size: 10}}
				}
				for _, hdr := range headers {
					require.NoError(t, tw.WriteHeader(hdr))
				}
				if name != "truncated" {
					require.NoError(t, tw.Close())
				}
				require.NoError(t, file.Close())
			}
			_, err := cmd.LoadImage(ctx, archive, bundle)
			require.Error(t, err)
		})
	}
}

func TestImageCompressedLayer(t *testing.T) {
	t.Parallel()

	dir := t.TempDir()
	layer := filepath.Join(dir, "layer.tar")
	writeTestTar(t, layer, map[string]string{"value": "fixture"})
	raw, err := os.ReadFile(layer)
	require.NoError(t, err)
	var compressed bytes.Buffer
	writer := gzip.NewWriter(&compressed)
	_, err = writer.Write(raw)
	require.NoError(t, err)
	require.NoError(t, writer.Close())
	archive := filepath.Join(dir, "image.tar")
	writeTestTar(
		t,
		archive,
		map[string]string{
			"manifest.json": `[{"Config":"image.json","Layers":["layer.gz"]}]`,
			"image.json":    `{"os":"linux","architecture":"` + runtime.GOARCH + `"}`,
			"layer.gz":      compressed.String(),
		},
	)
	_, err = cmd.LoadImage(context.Background(), archive, t.TempDir())
	require.NoError(t, err)
}

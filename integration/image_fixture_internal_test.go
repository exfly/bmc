package integration_test

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestImageFixture(t *testing.T) {
	t.Parallel()

	for _, compressed := range []bool{false, true} {
		t.Run(fmt.Sprintf("gzip_%t", compressed), func(t *testing.T) {
			t.Parallel()

			dir := t.TempDir()
			source := filepath.Join(dir, "source.tar")
			destination := filepath.Join(dir, "variant.tar")
			var input bytes.Buffer
			tw := tar.NewWriter(&input)
			for _, entry := range []struct{ name, body string }{{"manifest.json", `[{"Config":"old.json","Layers":["base.tar"],"Extra":"kept"}]`}, {"old.json", `{"architecture":"arm64","unknown":{"x":1},"config":{"Env":["OLD=yes"],"Unknown":"kept","Large":9007199254740993},"rootfs":{"type":"layers","diff_ids":["sha256:base"]}}`}, {"base.tar", "base"}} {
				require.NoError(
					t,
					tw.WriteHeader(&tar.Header{Name: entry.name, Mode: 0644, Size: int64(len(entry.body))}),
				)
				{
					_, err := io.WriteString(tw, entry.body)
					require.NoError(t, err)
				}
			}
			require.NoError(t, tw.Close())
			require.NoError(t, os.WriteFile(source, input.Bytes(), 0600))
			err := buildImageFixture(
				source,
				destination,
				map[string]any{"Cmd": []string{"/bin/echo", "new"}},
				[]fixtureLayer{
					{
						gzip: compressed,
						entries: []fixtureEntry{
							{name: "fixture", body: "value", mode: 0755},
							{name: "link", link: "fixture", kind: tar.TypeSymlink},
						},
					},
				},
			)
			require.NoError(t, err)
			file, err := os.Open(destination)
			require.NoError(t, err)
			defer file.Close()
			tr := tar.NewReader(file)
			files := map[string][]byte{}
			for {
				h, errInner := tr.Next()
				if errors.Is(errInner, io.EOF) {
					break
				}
				require.NoError(t, errInner)
				files[h.Name], errInner = io.ReadAll(tr)
				require.NoError(t, errInner)
			}
			var manifests []map[string]json.RawMessage
			require.NoError(t, json.Unmarshal(files["manifest.json"], &manifests))
			require.Len(t, manifests, 1)
			var configName string
			require.NoError(t, json.Unmarshal(manifests[0]["Config"], &configName))
			raw := files[configName]
			require.Equal(t, fmt.Sprintf("%x.json", sha256.Sum256(raw)), configName, "config digest: %s", configName)
			var config struct {
				Unknown map[string]int             `json:"unknown"`
				Config  map[string]json.RawMessage `json:"config"`
				RootFS  struct {
					DiffIDs []string `json:"diff_ids"`
				} `json:"rootfs"`
			}
			require.NoError(t, json.Unmarshal(raw, &config))
			require.Equal(t, "9007199254740993", string(config.Config["Large"]), "lost config: %s", raw)
			require.Equal(t, 1, config.Unknown["x"], "lost config: %s", raw)
			require.Equal(t, `"kept"`, string(config.Config["Unknown"]), "lost config: %s", raw)
			require.Equal(t, `["OLD=yes"]`, string(config.Config["Env"]), "lost config: %s", raw)
			require.Equal(t, `["/bin/echo","new"]`, string(config.Config["Cmd"]), "lost config: %s", raw)
			require.Equal(t, `"kept"`, string(manifests[0]["Extra"]), "lost config: %s", raw)
			var layers []string
			require.NoError(t, json.Unmarshal(manifests[0]["Layers"], &layers))
			require.Len(t, layers, 2, "layers: %v", layers)
			require.Equal(t, "base", string(files[layers[0]]), "layers: %v", layers)
			layer := files[layers[1]]
			if compressed {
				gz, errInner := gzip.NewReader(bytes.NewReader(layer))
				require.NoError(t, errInner)
				layer, errInner = io.ReadAll(gz)
				require.NoError(t, errInner)
				gz.Close()
			}
			require.Len(t, config.RootFS.DiffIDs, 2, "diff IDs: %v", config.RootFS.DiffIDs)
			require.Equal(
				t,
				fmt.Sprintf("sha256:%x", sha256.Sum256(layer)),
				config.RootFS.DiffIDs[1],
				"diff IDs: %v",
				config.RootFS.DiffIDs,
			)
			lr := tar.NewReader(bytes.NewReader(layer))
			h, err := lr.Next()
			require.NoError(t, err)
			body, err := io.ReadAll(lr)
			require.NoError(t, err, "entry: %v %q %v", h, body, err)
			require.Equal(t, "fixture", h.Name, "entry: %v %q %v", h, body, err)
			require.Equal(t, int64(0755), h.Mode, "entry: %v %q %v", h, body, err)
			require.Equal(t, "value", string(body), "entry: %v %q %v", h, body, err)
			h, err = lr.Next()
			require.NoError(t, err, "symlink: %v %v", h, err)
			require.Equal(t, byte(tar.TypeSymlink), h.Typeflag, "symlink: %v %v", h, err)
			require.Equal(t, "fixture", h.Linkname, "symlink: %v %v", h, err)
		})
	}
}

func TestImageFixtureRejectsInvalidSource(t *testing.T) {
	t.Parallel()

	for _, tc := range []struct{ name, manifest, config string }{{"null_config", `[{"Config":"config.json"}]`, `null`}, {"null_manifest", `[null]`, `{}`}, {"missing_manifest", "", ""}, {"bad_manifest", "{", ""}, {"multiple_images", "[{},{}]", ""}, {"missing_config", `[{"Config":"missing"}]`, ""}, {"invalid_config", `[{"Config":"config.json"}]`, `{`}} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()

			dir := t.TempDir()
			source := filepath.Join(dir, "bad.tar")
			f, err := os.Create(source)
			require.NoError(t, err)
			tw := tar.NewWriter(f)
			for name, body := range map[string]string{"manifest.json": tc.manifest, "config.json": tc.config} {
				if body == "" {
					continue
				}
				require.NoError(t, tw.WriteHeader(&tar.Header{Name: name, Mode: 0600, Size: int64(len(body))}))
				{
					_, errInner := io.WriteString(tw, body)
					require.NoError(t, errInner)
				}
			}
			tw.Close()
			f.Close()
			{
				errInner := buildImageFixture(source, filepath.Join(dir, "out.tar"), nil, nil)
				require.Error(t, errInner, "accepted invalid source")
			}
		})
	}
	t.Run("missing_source", func(t *testing.T) {
		t.Parallel()

		{
			err := buildImageFixture(filepath.Join(t.TempDir(), "missing"), filepath.Join(t.TempDir(), "out"), nil, nil)
			require.Error(t, err, "accepted missing source")
		}
	})
}

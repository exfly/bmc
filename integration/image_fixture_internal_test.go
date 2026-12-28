package integration_test

import (
	"archive/tar"
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"testing"
)

func TestImageFixture(t *testing.T) {
	for _, compressed := range []bool{false, true} {
		t.Run(fmt.Sprintf("gzip_%t", compressed), func(t *testing.T) {
			dir := t.TempDir()
			source := filepath.Join(dir, "source.tar")
			destination := filepath.Join(dir, "variant.tar")
			var input bytes.Buffer
			tw := tar.NewWriter(&input)
			for _, entry := range []struct{ name, body string }{{"manifest.json", `[{"Config":"old.json","Layers":["base.tar"],"Extra":"kept"}]`}, {"old.json", `{"architecture":"arm64","unknown":{"x":1},"config":{"Env":["OLD=yes"],"Unknown":"kept","Large":9007199254740993},"rootfs":{"type":"layers","diff_ids":["sha256:base"]}}`}, {"base.tar", "base"}} {
				if err := tw.WriteHeader(&tar.Header{Name: entry.name, Mode: 0644, Size: int64(len(entry.body))}); err != nil {
					t.Fatal(err)
				}
				if _, err := io.WriteString(tw, entry.body); err != nil {
					t.Fatal(err)
				}
			}
			if err := tw.Close(); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(source, input.Bytes(), 0600); err != nil {
				t.Fatal(err)
			}
			err := buildImageFixture(source, destination, map[string]any{"Cmd": []string{"/bin/echo", "new"}}, []fixtureLayer{{gzip: compressed, entries: []fixtureEntry{{name: "fixture", body: "value", mode: 0755}, {name: "link", link: "fixture", kind: tar.TypeSymlink}}}})
			if err != nil {
				t.Fatal(err)
			}
			file, err := os.Open(destination)
			if err != nil {
				t.Fatal(err)
			}
			defer file.Close()
			tr := tar.NewReader(file)
			files := map[string][]byte{}
			for {
				h, err := tr.Next()
				if err == io.EOF {
					break
				}
				if err != nil {
					t.Fatal(err)
				}
				files[h.Name], err = io.ReadAll(tr)
				if err != nil {
					t.Fatal(err)
				}
			}
			var manifests []map[string]json.RawMessage
			if err := json.Unmarshal(files["manifest.json"], &manifests); err != nil {
				t.Fatal(err)
			}
			var configName string
			json.Unmarshal(manifests[0]["Config"], &configName)
			raw := files[configName]
			if configName != fmt.Sprintf("%x.json", sha256.Sum256(raw)) {
				t.Fatalf("config digest: %s", configName)
			}
			var config struct {
				Unknown map[string]int             `json:"unknown"`
				Config  map[string]json.RawMessage `json:"config"`
				RootFS  struct {
					DiffIDs []string `json:"diff_ids"`
				} `json:"rootfs"`
			}
			if err := json.Unmarshal(raw, &config); err != nil {
				t.Fatal(err)
			}
			if string(config.Config["Large"]) != "9007199254740993" || config.Unknown["x"] != 1 || string(config.Config["Unknown"]) != `"kept"` || string(config.Config["Env"]) != `["OLD=yes"]` || string(config.Config["Cmd"]) != `["/bin/echo","new"]` || string(manifests[0]["Extra"]) != `"kept"` {
				t.Fatalf("lost config: %s", raw)
			}
			var layers []string
			json.Unmarshal(manifests[0]["Layers"], &layers)
			if len(layers) != 2 || string(files[layers[0]]) != "base" {
				t.Fatalf("layers: %v", layers)
			}
			layer := files[layers[1]]
			if compressed {
				gz, err := gzip.NewReader(bytes.NewReader(layer))
				if err != nil {
					t.Fatal(err)
				}
				layer, err = io.ReadAll(gz)
				if err != nil {
					t.Fatal(err)
				}
				gz.Close()
			}
			if len(config.RootFS.DiffIDs) != 2 || config.RootFS.DiffIDs[1] != fmt.Sprintf("sha256:%x", sha256.Sum256(layer)) {
				t.Fatalf("diff IDs: %v", config.RootFS.DiffIDs)
			}
			lr := tar.NewReader(bytes.NewReader(layer))
			h, err := lr.Next()
			if err != nil {
				t.Fatal(err)
			}
			body, err := io.ReadAll(lr)
			if err != nil || h.Name != "fixture" || h.Mode != 0755 || string(body) != "value" {
				t.Fatalf("entry: %v %q %v", h, body, err)
			}
			h, err = lr.Next()
			if err != nil || h.Typeflag != tar.TypeSymlink || h.Linkname != "fixture" {
				t.Fatalf("symlink: %v %v", h, err)
			}
		})
	}
}

func TestImageFixtureRejectsInvalidSource(t *testing.T) {
	for _, tc := range []struct{ name, manifest, config string }{{"null_config", `[{"Config":"config.json"}]`, `null`}, {"null_manifest", `[null]`, `{}`}, {"missing_manifest", "", ""}, {"bad_manifest", "{", ""}, {"multiple_images", "[{},{}]", ""}, {"missing_config", `[{"Config":"missing"}]`, ""}, {"invalid_config", `[{"Config":"config.json"}]`, `{`}} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			source := filepath.Join(dir, "bad.tar")
			f, err := os.Create(source)
			if err != nil {
				t.Fatal(err)
			}
			tw := tar.NewWriter(f)
			for name, body := range map[string]string{"manifest.json": tc.manifest, "config.json": tc.config} {
				if body == "" {
					continue
				}
				if err := tw.WriteHeader(&tar.Header{Name: name, Mode: 0600, Size: int64(len(body))}); err != nil {
					t.Fatal(err)
				}
				if _, err := io.WriteString(tw, body); err != nil {
					t.Fatal(err)
				}
			}
			tw.Close()
			f.Close()
			if err := buildImageFixture(source, filepath.Join(dir, "out.tar"), nil, nil); err == nil {
				t.Fatal("accepted invalid source")
			}
		})
	}
	t.Run("missing_source", func(t *testing.T) {
		if err := buildImageFixture(filepath.Join(t.TempDir(), "missing"), filepath.Join(t.TempDir(), "out"), nil, nil); err == nil {
			t.Fatal("accepted missing source")
		}
	})
}

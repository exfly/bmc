//go:build linux && integration

package integration_test

import (
	"archive/tar"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"testing"
)

func TestImageLayers(t *testing.T) {
	t.Run("reject_multiple_manifests", func(t *testing.T) {
		s := newSuite(t)
		source, err := os.Open(s.image)
		if err != nil {
			t.Fatal(err)
		}
		defer source.Close()
		destination := filepath.Join(t.TempDir(), "multiple.tar")
		output, err := os.Create(destination)
		if err != nil {
			t.Fatal(err)
		}
		defer output.Close()
		tr := tar.NewReader(source)
		tw := tar.NewWriter(output)
		for {
			h, err := tr.Next()
			if err == io.EOF {
				break
			}
			if err != nil {
				t.Fatal(err)
			}
			body, err := io.ReadAll(tr)
			if err != nil {
				t.Fatal(err)
			}
			if h.Name == "manifest.json" {
				var manifests []json.RawMessage
				if err := json.Unmarshal(body, &manifests); err != nil {
					t.Fatal(err)
				}
				if len(manifests) != 1 {
					t.Fatal("source requires one image")
				}
				body, err = json.Marshal(append(manifests, manifests[0]))
				if err != nil {
					t.Fatal(err)
				}
				h.Size = int64(len(body))
			}
			if err := tw.WriteHeader(h); err != nil {
				t.Fatal(err)
			}
			if _, err := tw.Write(body); err != nil {
				t.Fatal(err)
			}
		}
		if err := tw.Close(); err != nil {
			t.Fatal(err)
		}
		if err := output.Close(); err != nil {
			t.Fatal(err)
		}
		s.image = destination
		s.run(t, []string{"--rm"}, "", "/bin/true").checkCode(t, 125)
		if len(s.ids(t)) != 0 {
			t.Fatal("multiple manifest created container")
		}
	})
	for _, compressed := range []bool{false, true} {
		name := "plain"
		if compressed {
			name = "gzip"
		}
		t.Run(name, func(t *testing.T) {
			s := newSuite(t).variant(t, nil, fixtureLayer{gzip: compressed, entries: []fixtureEntry{{name: "bmc-layer", body: "layer-content"}}})
			s.run(t, nil, "", "/bin/cat", "/bmc-layer").check(t, 0, "layer-content")
		})
	}
	t.Run("later_layer_overwrites", func(t *testing.T) {
		s := newSuite(t).variant(t, nil, fixtureLayer{entries: []fixtureEntry{{name: "bmc-layer", body: "old"}}}, fixtureLayer{entries: []fixtureEntry{{name: "bmc-layer", body: "new"}}})
		s.run(t, nil, "", "/bin/cat", "/bmc-layer").check(t, 0, "new")
	})
	t.Run("whiteout_removes_lower_file", func(t *testing.T) {
		s := newSuite(t).variant(t, nil, fixtureLayer{entries: []fixtureEntry{{name: "bmc-layer", body: "old"}, {name: "bmc-keep", body: "kept"}}}, fixtureLayer{entries: []fixtureEntry{{name: ".wh.bmc-layer"}}})
		s.run(t, nil, "", "/bin/sh", "-c", "test ! -e /bmc-layer && cat /bmc-keep").check(t, 0, "kept")
	})
	t.Run("opaque_keeps_new_files", func(t *testing.T) {
		s := newSuite(t).variant(t, nil, fixtureLayer{entries: []fixtureEntry{{name: "bmc-dir", kind: tar.TypeDir, mode: 0755}, {name: "bmc-dir/old", body: "old"}}}, fixtureLayer{entries: []fixtureEntry{{name: "bmc-dir/.wh..wh..opq"}, {name: "bmc-dir/new", body: "new"}}})
		s.run(t, nil, "", "/bin/sh", "-c", "test ! -e /bmc-dir/old && cat /bmc-dir/new").check(t, 0, "new")
	})
}

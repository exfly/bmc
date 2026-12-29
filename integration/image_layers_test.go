//go:build linux && integration

package integration_test

import (
	"archive/tar"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestImageLayers(t *testing.T) {
	t.Parallel()

	t.Run("reject_multiple_manifests", func(t *testing.T) {
		t.Parallel()

		s := newSuite(t)
		source, err := os.Open(s.image)
		require.NoError(t, err)
		defer source.Close()
		destination := filepath.Join(t.TempDir(), "multiple.tar")
		output, err := os.Create(destination)
		require.NoError(t, err)
		defer output.Close()
		tr := tar.NewReader(source)
		tw := tar.NewWriter(output)
		for {
			h, errInner := tr.Next()
			if errors.Is(errInner, io.EOF) {
				break
			}
			require.NoError(t, errInner)
			body, errInner := io.ReadAll(tr)
			require.NoError(t, errInner)
			if h.Name == "manifest.json" {
				var manifests []json.RawMessage
				require.NoError(t, json.Unmarshal(body, &manifests))
				require.Len(t, manifests, 1, "source requires one image")
				body, errInner = json.Marshal(append(manifests, manifests[0]))
				require.NoError(t, errInner)
				h.Size = int64(len(body))
			}
			require.NoError(t, tw.WriteHeader(h))
			{
				_, errInner = tw.Write(body)
				require.NoError(t, errInner)
			}
		}
		require.NoError(t, tw.Close())
		require.NoError(t, output.Close())
		s.image = destination
		s.run(t, []string{"--rm"}, "", "/bin/true").checkCode(t, 125)
		require.Empty(t, s.ids(t), "multiple manifest created container")
	})
	for _, compressed := range []bool{false, true} {
		name := "plain"
		if compressed {
			name = "gzip"
		}
		t.Run(name, func(t *testing.T) {
			t.Parallel()

			s := newSuite(
				t,
			).variant(t, nil, fixtureLayer{gzip: compressed, entries: []fixtureEntry{{name: "bmc-layer", body: "layer-content"}}})
			s.run(t, nil, "", "/bin/cat", "/bmc-layer").check(t, 0, "layer-content")
		})
	}
	t.Run("later_layer_overwrites", func(t *testing.T) {
		t.Parallel()

		s := newSuite(
			t,
		).variant(t, nil, fixtureLayer{entries: []fixtureEntry{{name: "bmc-layer", body: "old"}}}, fixtureLayer{entries: []fixtureEntry{{name: "bmc-layer", body: "new"}}})
		s.run(t, nil, "", "/bin/cat", "/bmc-layer").check(t, 0, "new")
	})
	t.Run("whiteout_removes_lower_file", func(t *testing.T) {
		t.Parallel()

		s := newSuite(
			t,
		).variant(t, nil, fixtureLayer{entries: []fixtureEntry{{name: "bmc-layer", body: "old"}, {name: "bmc-keep", body: "kept"}}}, fixtureLayer{entries: []fixtureEntry{{name: ".wh.bmc-layer"}}})
		s.run(t, nil, "", "/bin/sh", "-c", "test ! -e /bmc-layer && cat /bmc-keep").check(t, 0, "kept")
	})
	t.Run("opaque_keeps_new_files", func(t *testing.T) {
		t.Parallel()

		s := newSuite(
			t,
		).variant(t, nil, fixtureLayer{entries: []fixtureEntry{{name: "bmc-dir", kind: tar.TypeDir, mode: 0755}, {name: "bmc-dir/old", body: "old"}}}, fixtureLayer{entries: []fixtureEntry{{name: "bmc-dir/.wh..wh..opq"}, {name: "bmc-dir/new", body: "new"}}})
		s.run(t, nil, "", "/bin/sh", "-c", "test ! -e /bmc-dir/old && cat /bmc-dir/new").check(t, 0, "new")
	})
}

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
	"sort"
)

type fixtureEntry struct {
	name, body, link string
	mode             int64
	kind             byte
}
type fixtureLayer struct {
	entries []fixtureEntry
	gzip    bool
}

func buildImageFixture(source, destination string, overrides map[string]any, layers []fixtureLayer) error {
	input, err := os.Open(source)
	if err != nil {
		return err
	}
	defer input.Close()
	files := map[string][]byte{}
	tr := tar.NewReader(input)
	for {
		h, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
		if h.Typeflag == tar.TypeDir {
			continue
		}
		files[h.Name], err = io.ReadAll(tr)
		if err != nil {
			return err
		}
	}
	var manifests []map[string]json.RawMessage
	if err := json.Unmarshal(files["manifest.json"], &manifests); err != nil {
		return err
	}
	if len(manifests) != 1 {
		return fmt.Errorf("fixture requires one manifest")
	}
	manifest := manifests[0]
	var configName string
	if err := json.Unmarshal(manifest["Config"], &configName); err != nil {
		return err
	}
	var config map[string]json.RawMessage
	if err := json.Unmarshal(files[configName], &config); err != nil {
		return err
	}
	var settings map[string]json.RawMessage
	if err := json.Unmarshal(config["config"], &settings); err != nil {
		return err
	}
	if settings == nil {
		settings = map[string]json.RawMessage{}
	}
	for key, value := range overrides {
		settings[key], err = json.Marshal(value)
		if err != nil {
			return err
		}
	}
	var names []string
	if raw := manifest["Layers"]; len(raw) > 0 {
		if err := json.Unmarshal(raw, &names); err != nil {
			return err
		}
	}
	rootfs := map[string]json.RawMessage{}
	if raw := config["rootfs"]; len(raw) > 0 {
		if err := json.Unmarshal(raw, &rootfs); err != nil {
			return err
		}
	}
	var diffIDs []string
	if raw := rootfs["diff_ids"]; len(raw) > 0 {
		if err := json.Unmarshal(raw, &diffIDs); err != nil {
			return err
		}
	}
	for i, layer := range layers {
		var plain bytes.Buffer
		tw := tar.NewWriter(&plain)
		for _, entry := range layer.entries {
			kind := entry.kind
			if kind == 0 {
				kind = tar.TypeReg
			}
			mode := entry.mode
			if mode == 0 {
				mode = 0644
			}
			size := int64(len(entry.body))
			if kind != tar.TypeReg {
				size = 0
			}
			if err := tw.WriteHeader(&tar.Header{Name: entry.name, Mode: mode, Typeflag: kind, Linkname: entry.link, Size: size}); err != nil {
				return err
			}
			if size > 0 {
				if _, err := io.WriteString(tw, entry.body); err != nil {
					return err
				}
			}
		}
		if err := tw.Close(); err != nil {
			return err
		}
		diffIDs = append(diffIDs, fmt.Sprintf("sha256:%x", sha256.Sum256(plain.Bytes())))
		name := fmt.Sprintf("bmc-fixture-%d/layer.tar", i)
		data := plain.Bytes()
		if layer.gzip {
			var compressed bytes.Buffer
			gz := gzip.NewWriter(&compressed)
			if _, err := gz.Write(data); err != nil {
				return err
			}
			if err := gz.Close(); err != nil {
				return err
			}
			data = compressed.Bytes()
			name += ".gz"
		}
		files[name] = data
		names = append(names, name)
	}
	config["config"], err = json.Marshal(settings)
	if err != nil {
		return err
	}
	rootfs["type"] = json.RawMessage(`"layers"`)
	rootfs["diff_ids"], err = json.Marshal(diffIDs)
	if err != nil {
		return err
	}
	config["rootfs"], err = json.Marshal(rootfs)
	if err != nil {
		return err
	}
	raw, err := json.Marshal(config)
	if err != nil {
		return err
	}
	delete(files, configName)
	configName = fmt.Sprintf("%x.json", sha256.Sum256(raw))
	files[configName] = raw
	manifest["Config"], err = json.Marshal(configName)
	if err != nil {
		return err
	}
	manifest["Layers"], err = json.Marshal(names)
	if err != nil {
		return err
	}
	files["manifest.json"], err = json.Marshal(manifests)
	if err != nil {
		return err
	}
	output, err := os.Create(destination)
	if err != nil {
		return err
	}
	defer output.Close()
	tw := tar.NewWriter(output)
	keys := make([]string, 0, len(files))
	for name := range files {
		keys = append(keys, name)
	}
	sort.Strings(keys)
	for _, name := range keys {
		data := files[name]
		if err := tw.WriteHeader(&tar.Header{Name: name, Mode: 0644, Size: int64(len(data))}); err != nil {
			return err
		}
		if _, err := tw.Write(data); err != nil {
			return err
		}
	}
	if err := tw.Close(); err != nil {
		return err
	}
	return output.Close()
}

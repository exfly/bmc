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
	files, err := readFixtureFiles(source)
	if err != nil {
		return err
	}
	manifests, configName, config, err := fixtureConfig(files, overrides)
	if err != nil {
		return err
	}
	manifest := manifests[0]
	var names []string
	if errInner := decodeFixtureField(manifest["Layers"], &names); errInner != nil {
		return errInner
	}
	rootfs := map[string]json.RawMessage{}
	if errInner := decodeFixtureField(config["rootfs"], &rootfs); errInner != nil {
		return errInner
	}
	var diffIDs []string
	if errInner := decodeFixtureField(rootfs["diff_ids"], &diffIDs); errInner != nil {
		return errInner
	}
	for i, layer := range layers {
		data, diffID, errInner := encodeFixtureLayer(layer)
		if errInner != nil {
			return errInner
		}
		diffIDs = append(diffIDs, diffID)
		name := fmt.Sprintf("bmc-fixture-%d/layer.tar", i)
		if layer.gzip {
			name += ".gz"
		}
		files[name] = data
		names = append(names, name)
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
	return writeFixtureFiles(destination, files)
}

func readFixtureFiles(source string) (map[string][]byte, error) {
	input, err := os.Open(source)
	if err != nil {
		return nil, err
	}
	defer input.Close()
	files := map[string][]byte{}
	tr := tar.NewReader(input)
	for {
		h, errInner := tr.Next()
		if errors.Is(errInner, io.EOF) {
			break
		}
		if errInner != nil {
			return nil, errInner
		}
		if h.Typeflag == tar.TypeDir {
			continue
		}
		files[h.Name], errInner = io.ReadAll(tr)
		if errInner != nil {
			return nil, errInner
		}
	}
	return files, nil
}

func writeFixtureFiles(destination string, files map[string][]byte) error {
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
		if errInner := tw.WriteHeader(&tar.Header{Name: name, Mode: 0644, Size: int64(len(data))}); errInner != nil {
			return errInner
		}
		if _, errInner := tw.Write(data); errInner != nil {
			return errInner
		}
	}
	if errInner := tw.Close(); errInner != nil {
		return errInner
	}
	return output.Close()
}

func encodeFixtureLayer(layer fixtureLayer) ([]byte, string, error) {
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
		if errInner := tw.WriteHeader(
			&tar.Header{Name: entry.name, Mode: mode, Typeflag: kind, Linkname: entry.link, Size: size},
		); errInner != nil {
			return nil, "", errInner
		}
		if size > 0 {
			if _, errInner := io.WriteString(tw, entry.body); errInner != nil {
				return nil, "", errInner
			}
		}
	}
	if errInner := tw.Close(); errInner != nil {
		return nil, "", errInner
	}
	diffID := fmt.Sprintf("sha256:%x", sha256.Sum256(plain.Bytes()))
	data := plain.Bytes()
	if layer.gzip {
		var compressed bytes.Buffer
		gz := gzip.NewWriter(&compressed)
		if _, errInner := gz.Write(data); errInner != nil {
			return nil, "", errInner
		}
		if errInner := gz.Close(); errInner != nil {
			return nil, "", errInner
		}
		data = compressed.Bytes()
	}
	return data, diffID, nil
}

func fixtureConfig(
	files map[string][]byte,
	overrides map[string]any,
) ([]map[string]json.RawMessage, string, map[string]json.RawMessage, error) {
	var manifests []map[string]json.RawMessage
	if errInner := json.Unmarshal(files["manifest.json"], &manifests); errInner != nil {
		return nil, "", nil, errInner
	}
	if len(manifests) != 1 {
		return nil, "", nil, fmt.Errorf("fixture requires one manifest")
	}
	manifest := manifests[0]
	var configName string
	if errInner := json.Unmarshal(manifest["Config"], &configName); errInner != nil {
		return nil, "", nil, errInner
	}
	var config map[string]json.RawMessage
	if errInner := json.Unmarshal(files[configName], &config); errInner != nil {
		return nil, "", nil, errInner
	}
	var settings map[string]json.RawMessage
	if errInner := json.Unmarshal(config["config"], &settings); errInner != nil {
		return nil, "", nil, errInner
	}
	if settings == nil {
		settings = map[string]json.RawMessage{}
	}
	for key, value := range overrides {
		raw, err := json.Marshal(value)
		settings[key] = raw
		if err != nil {
			return nil, "", nil, err
		}
	}
	raw, err := json.Marshal(settings)
	if err != nil {
		return nil, "", nil, err
	}
	config["config"] = raw
	return manifests, configName, config, nil
}

func decodeFixtureField(raw json.RawMessage, target any) error {
	if len(raw) == 0 {
		return nil
	}
	return json.Unmarshal(raw, target)
}

package cmd

import (
	"archive/tar"
	"context"
	"encoding/json"
	"io"
	"os"
	"path"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/containerd/containerd/archive"
	"github.com/containerd/containerd/archive/compression"
	"github.com/samber/oops"
)

type Manifest struct {
	Config   string   `json:"Config"`
	RepoTags []string `json:"RepoTags"`
	Layers   []string `json:"Layers"`
}

type ManifestConfig struct {
	OS           string `json:"os"`
	Architecture string `json:"architecture"`
	Config       struct {
		Entrypoint  []string                   `json:"Entrypoint"`
		Cmd         []string                   `json:"Cmd"`
		Env         []string                   `json:"Env"`
		WorkingDir  string                     `json:"WorkingDir"`
		User        string                     `json:"User"`
		OnBuild     []string                   `json:"OnBuild"`
		Volumes     map[string]json.RawMessage `json:"Volumes"`
		Healthcheck json.RawMessage            `json:"Healthcheck"`
		Shell       []string                   `json:"Shell"`
		StopSignal  string                     `json:"StopSignal"`
	} `json:"config"`
}

func archiveName(name string) bool {
	return name != "" && name != "." && !path.IsAbs(name) && path.Clean(name) == name && name != ".." && !strings.HasPrefix(name, "../") && !strings.Contains(name, "\\")
}

func loadImage(ctx context.Context, filename, bundle string) (*ManifestConfig, error) {
	file, err := os.Open(filename)
	if err != nil {
		return nil, oops.Errorf("open Docker save archive: %w", err)
	}
	defer file.Close()
	origin := filepath.Join(bundle, "origin")
	if err = os.Mkdir(origin, 0700); err != nil {
		return nil, err
	}
	// 外层只接受普通文件和目录，链接及镜像层语义交给层应用组件。
	tr := tar.NewReader(file)
	seen := map[string]bool{}
	for {
		if err = ctx.Err(); err != nil {
			return nil, err
		}
		hdr, nextErr := tr.Next()
		if nextErr == io.EOF {
			break
		}
		if nextErr != nil {
			return nil, oops.Errorf("read Docker save archive: %w", nextErr)
		}
		name := strings.TrimSuffix(strings.TrimPrefix(hdr.Name, "./"), "/")
		if name == "." && hdr.Typeflag == tar.TypeDir {
			continue
		}
		if !archiveName(name) || seen[name] {
			return nil, oops.Errorf("invalid or duplicate archive path %q", hdr.Name)
		}
		seen[name] = true
		dest := filepath.Join(origin, filepath.FromSlash(name))
		switch hdr.Typeflag {
		case tar.TypeDir:
			err = os.MkdirAll(dest, 0700)
		case tar.TypeReg, tar.TypeRegA:
			if err = os.MkdirAll(filepath.Dir(dest), 0700); err != nil {
				return nil, err
			}
			out, openErr := os.OpenFile(dest, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
			if openErr != nil {
				return nil, openErr
			}
			_, err = io.Copy(out, tr)
			closeErr := out.Close()
			if err == nil {
				err = closeErr
			}
		default:
			return nil, oops.Errorf("unsupported outer archive entry type for %q", hdr.Name)
		}
		if err != nil {
			return nil, err
		}
	}
	raw, err := os.ReadFile(filepath.Join(origin, "manifest.json"))
	if err != nil {
		return nil, oops.Errorf("Docker save manifest required: %w", err)
	}
	var manifests []Manifest
	if err = json.Unmarshal(raw, &manifests); err != nil {
		return nil, oops.Errorf("invalid manifest: %w", err)
	}
	if len(manifests) != 1 {
		return nil, oops.Errorf("exactly one image is required, found %d", len(manifests))
	}
	manifest := manifests[0]
	for _, name := range append([]string{manifest.Config}, manifest.Layers...) {
		if !archiveName(name) {
			return nil, oops.Errorf("invalid manifest reference %q", name)
		}
	}
	raw, err = os.ReadFile(filepath.Join(origin, manifest.Config))
	if err != nil {
		return nil, oops.Errorf("read image config: %w", err)
	}
	var image ManifestConfig
	if err = json.Unmarshal(raw, &image); err != nil {
		return nil, oops.Errorf("invalid image config: %w", err)
	}
	if image.OS != "linux" || image.Architecture != runtime.GOARCH {
		return nil, oops.Errorf("image must target linux/%s, got %s/%s", runtime.GOARCH, image.OS, image.Architecture)
	}
	if len(image.Config.Volumes) > 0 || len(image.Config.Healthcheck) > 0 && string(image.Config.Healthcheck) != "null" || image.Config.StopSignal != "" && image.Config.StopSignal != "SIGTERM" && image.Config.StopSignal != "15" {
		return nil, oops.Errorf("image volumes, healthcheck, and custom stop signals are not supported")
	}
	root := filepath.Join(bundle, "rootfs")
	if err = os.Mkdir(root, 0755); err != nil {
		return nil, err
	}
	for _, name := range manifest.Layers {
		layer, openErr := os.Open(filepath.Join(origin, name))
		if openErr != nil {
			return nil, oops.Errorf("open layer: %w", openErr)
		}
		stream, decompressErr := compression.DecompressStream(layer)
		if decompressErr != nil {
			_ = layer.Close()
			return nil, oops.Errorf("decompress layer: %w", decompressErr)
		}
		_, err = archive.Apply(ctx, root, stream)
		_ = stream.Close()
		closeErr := layer.Close()
		if err == nil {
			err = closeErr
		}
		if err != nil {
			return nil, oops.Errorf("apply image layer: %w", err)
		}
	}
	return &image, nil
}

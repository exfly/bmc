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

	"github.com/exfly/bmc/pkg/errors"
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
	return name != "" && name != "." && !path.IsAbs(name) && path.Clean(name) == name && name != ".." &&
		!strings.HasPrefix(name, "../") && !strings.Contains(name, "\\")
}

func loadImage(ctx context.Context, filename, bundle string) (*ManifestConfig, error) {
	file, err := os.Open(filename)
	if err != nil {
		return nil, errors.Wrap(errors.Errorf("open Docker save archive: %w", err))
	}
	defer file.Close()
	origin := filepath.Join(bundle, "origin")
	if err = os.Mkdir(origin, 0700); err != nil {
		return nil, errors.Wrap(err)
	}
	if err = unpackImageArchive(ctx, file, origin); err != nil {
		return nil, errors.Wrap(err)
	}
	manifest, err := readImageManifest(origin)
	if err != nil {
		return nil, errors.Wrap(err)
	}
	image, err := readImageConfig(origin, manifest.Config)
	if err != nil {
		return nil, errors.Wrap(err)
	}
	root := filepath.Join(bundle, "rootfs")
	// #nosec G301 -- rootfs 位于私有 bundle 内，容器中的非 root 用户需要遍历根目录。
	if err = os.Mkdir(root, 0755); err != nil {
		return nil, errors.Wrap(err)
	}
	for _, name := range manifest.Layers {
		if err = applyImageLayer(ctx, root, filepath.Join(origin, name)); err != nil {
			return nil, errors.Wrap(err)
		}
	}
	return image, nil
}

func unpackImageArchive(ctx context.Context, source io.Reader, origin string) error {
	// 外层只接受普通文件和目录，链接及镜像层语义交给层应用组件。
	reader := tar.NewReader(source)
	seen := map[string]bool{}
	for {
		if err := ctx.Err(); err != nil {
			return errors.Wrap(err)
		}
		header, err := reader.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return errors.Wrap(errors.Errorf("read Docker save archive: %w", err))
		}
		name := strings.TrimSuffix(strings.TrimPrefix(header.Name, "./"), "/")
		if name == "." && header.Typeflag == tar.TypeDir {
			continue
		}
		if !archiveName(name) || seen[name] {
			return errors.Wrap(errors.Errorf("invalid or duplicate archive path %q", header.Name))
		}
		seen[name] = true
		if err = unpackImageEntry(reader, header, filepath.Join(origin, filepath.FromSlash(name))); err != nil {
			return errors.Wrap(err)
		}
	}
}

func unpackImageEntry(reader io.Reader, header *tar.Header, destination string) error {
	switch header.Typeflag {
	case tar.TypeDir:
		return errors.Wrap(os.MkdirAll(destination, 0700))
	case tar.TypeReg, 0:
		if err := os.MkdirAll(filepath.Dir(destination), 0700); err != nil {
			return errors.Wrap(err)
		}
		output, err := os.OpenFile(destination, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			return errors.Wrap(err)
		}
		// tar 已限定单个成员长度，显式按头部长度复制，避免无界解压复制。
		_, err = io.CopyN(output, reader, header.Size)
		closeErr := output.Close()
		if err != nil {
			return errors.Wrap(err)
		}
		return errors.Wrap(closeErr)
	default:
		return errors.Wrap(errors.Errorf("unsupported outer archive entry type for %q", header.Name))
	}
}

func readImageManifest(origin string) (Manifest, error) {
	var manifest Manifest
	raw, err := os.ReadFile(filepath.Join(origin, "manifest.json"))
	if err != nil {
		return manifest, errors.Wrap(errors.Errorf("Docker save manifest required: %w", err))
	}
	var manifests []Manifest
	if err = json.Unmarshal(raw, &manifests); err != nil {
		return manifest, errors.Wrap(errors.Errorf("invalid manifest: %w", err))
	}
	if len(manifests) != 1 {
		return manifest, errors.Wrap(errors.Errorf("exactly one image is required, found %d", len(manifests)))
	}
	manifest = manifests[0]
	for _, name := range append([]string{manifest.Config}, manifest.Layers...) {
		if !archiveName(name) {
			return manifest, errors.Wrap(errors.Errorf("invalid manifest reference %q", name))
		}
	}
	return manifest, nil
}

func readImageConfig(origin, name string) (*ManifestConfig, error) {
	raw, err := os.ReadFile(filepath.Join(origin, name))
	if err != nil {
		return nil, errors.Wrap(errors.Errorf("read image config: %w", err))
	}
	var image ManifestConfig
	if err = json.Unmarshal(raw, &image); err != nil {
		return nil, errors.Wrap(errors.Errorf("invalid image config: %w", err))
	}
	if image.OS != "linux" || image.Architecture != runtime.GOARCH {
		return nil, errors.Wrap(errors.Errorf(
			"image must target linux/%s, got %s/%s", runtime.GOARCH, image.OS, image.Architecture,
		))
	}
	if len(image.Config.Volumes) > 0 ||
		len(image.Config.Healthcheck) > 0 && string(image.Config.Healthcheck) != "null" ||
		image.Config.StopSignal != "" && image.Config.StopSignal != "SIGTERM" && image.Config.StopSignal != "15" {
		return nil, errors.Wrap(errors.Errorf("image volumes, healthcheck, and custom stop signals are not supported"))
	}
	return &image, nil
}

func applyImageLayer(ctx context.Context, root, name string) error {
	layer, err := os.Open(name)
	if err != nil {
		return errors.Wrap(errors.Errorf("open layer: %w", err))
	}
	stream, err := compression.DecompressStream(layer)
	if err != nil {
		_ = layer.Close()
		return errors.Wrap(errors.Errorf("decompress layer: %w", err))
	}
	_, err = archive.Apply(ctx, root, stream)
	_ = stream.Close()
	closeErr := layer.Close()
	if err == nil {
		err = closeErr
	}
	if err != nil {
		return errors.Wrap(errors.Errorf("apply image layer: %w", err))
	}
	return nil
}

package cmd

import (
	"bufio"
	"encoding/csv"
	"encoding/json"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/containerd/continuity/fs"
	"github.com/exfly/bmc"
	"github.com/moby/sys/user"
	spec "github.com/opencontainers/runtime-spec/specs-go"
	"github.com/samber/oops"
	"golang.org/x/term"
)

func stringToMount(value string) (spec.Mount, error) {
	mount := spec.Mount{Type: "bind", Options: []string{"rbind", "rw"}}
	fields, err := csv.NewReader(strings.NewReader(value)).Read()
	if err != nil {
		return mount, oops.Errorf("invalid mount: %w", err)
	}
	seen := map[string]bool{}
	for _, field := range fields {
		key, val, hasValue := strings.Cut(field, "=")
		switch key {
		case "source", "src":
			key = "source"
			mount.Source = val
		case "target", "dst", "destination":
			key = "target"
			mount.Destination = val
		case "type":
			if val != "bind" {
				return mount, oops.Errorf("only bind mounts are supported")
			}
		case "readonly", "ro":
			key = "readonly"
			ro := true
			if hasValue {
				ro, err = strconv.ParseBool(val)
				if err != nil {
					return mount, oops.Errorf("invalid readonly value")
				}
			}
			if ro {
				mount.Options[1] = "ro"
			}
		default:
			return mount, oops.Errorf("unsupported mount field %q", key)
		}
		if seen[key] {
			return mount, oops.Errorf("duplicate mount field %q", key)
		}
		seen[key] = true
		if key != "readonly" && (!hasValue || val == "") {
			return mount, oops.Errorf("mount field %q requires a value", key)
		}
	}
	if mount.Source == "" || !path.IsAbs(mount.Destination) || path.Clean(mount.Destination) != mount.Destination || mount.Destination == "/" {
		return mount, oops.Errorf("bind source and absolute non-root target are required")
	}
	mount.Source, err = filepath.Abs(mount.Source)
	if err != nil {
		return mount, err
	}
	if _, err = os.Stat(mount.Source); err != nil {
		return mount, oops.Errorf("bind source must exist: %w", err)
	}
	return mount, nil
}

func volumeMount(value string) (spec.Mount, error) {
	parts := strings.Split(value, ":")
	if len(parts) < 2 || len(parts) > 3 || !filepath.IsAbs(parts[0]) {
		return spec.Mount{}, oops.Errorf("only absolute host-path bind volumes are supported")
	}
	mode := "rw"
	if len(parts) == 3 {
		mode = parts[2]
	}
	if mode != "ro" && mode != "rw" {
		return spec.Mount{}, oops.Errorf("unsupported volume mode %q", mode)
	}
	// 先校验目标，避免参数错误时创建宿主目录。
	if !path.IsAbs(parts[1]) || path.Clean(parts[1]) != parts[1] || parts[1] == "/" {
		return spec.Mount{}, oops.Errorf("volume target must be an absolute non-root path")
	}
	if _, err := os.Stat(parts[0]); os.IsNotExist(err) {
		if err := os.MkdirAll(parts[0], 0755); err != nil {
			return spec.Mount{}, err
		}
	} else if err != nil {
		return spec.Mount{}, err
	}
	return spec.Mount{Type: "bind", Source: parts[0], Destination: parts[1], Options: []string{"rbind", mode}}, nil
}

func mergeEnv(image, files, values []string) ([]string, error) {
	result := []string{}
	positions := map[string]int{}
	set := func(value string) error {
		key, _, hasValue := strings.Cut(value, "=")
		if key == "" || strings.ContainsAny(key, "\x00\r\n") {
			return oops.Errorf("invalid environment variable name")
		}
		if strings.ContainsRune(value, 0) {
			return oops.Errorf("environment contains NUL")
		}
		if !hasValue {
			host, ok := os.LookupEnv(key)
			if !ok {
				if index, exists := positions[key]; exists {
					result[index] = ""
					delete(positions, key)
				}
				return nil
			}
			value = key + "=" + host
		}
		if index, ok := positions[key]; ok {
			result[index] = value
		} else {
			positions[key] = len(result)
			result = append(result, value)
		}
		return nil
	}
	for _, value := range image {
		if err := set(value); err != nil {
			return nil, err
		}
	}
	for _, name := range files {
		file, err := os.Open(name)
		if err != nil {
			return nil, oops.Errorf("open env file: %w", err)
		}
		scanner := bufio.NewScanner(file)
		for scanner.Scan() {
			line := strings.TrimSuffix(scanner.Text(), "\r")
			if line == "" || strings.HasPrefix(line, "#") {
				continue
			}
			if err = set(line); err != nil {
				break
			}
		}
		scanErr := scanner.Err()
		closeErr := file.Close()
		if err != nil {
			return nil, err
		}
		if scanErr != nil {
			return nil, scanErr
		}
		if closeErr != nil {
			return nil, closeErr
		}
	}
	for _, value := range values {
		if err := set(value); err != nil {
			return nil, err
		}
	}
	compact := result[:0]
	for _, value := range result {
		if value != "" {
			compact = append(compact, value)
		}
	}
	return compact, nil
}

func writeSpec(bundle string, image *ManifestConfig, options runOptions, command []string) error {
	raw, err := bmc.BinDataFs.ReadFile("config.json")
	if err != nil {
		return err
	}
	var config spec.Spec
	if err = json.Unmarshal(raw, &config); err != nil {
		return err
	}
	entrypoint := image.Config.Entrypoint
	defaults := image.Config.Cmd
	if options.entrypointSet {
		entrypoint = nil
		defaults = nil
		if options.entrypoint != "" {
			entrypoint = []string{options.entrypoint}
		}
	}
	if len(command) > 0 {
		defaults = command
	}
	config.Process.Args = append(append([]string{}, entrypoint...), defaults...)
	if len(config.Process.Args) == 0 || config.Process.Args[0] == "" {
		return oops.Errorf("no container command specified")
	}
	for _, arg := range config.Process.Args {
		if strings.ContainsRune(arg, 0) {
			return oops.Errorf("command contains NUL")
		}
	}
	config.Process.Terminal = options.terminal
	if options.terminal {
		console := os.Stdin
		if !options.interactive {
			console = nil
			for _, host := range []*os.File{os.Stdout, os.Stderr, os.Stdin} {
				if term.IsTerminal(int(host.Fd())) {
					console = host
					break
				}
			}
		}
		if console != nil {
			width, height, err := term.GetSize(int(console.Fd()))
			if err != nil {
				return oops.Errorf("read terminal size: %w", err)
			}
			// runc 首次转发窗口尺寸发生在启动后，初始尺寸必须写进 OCI 配置。
			config.Process.ConsoleSize = &spec.Box{Height: uint(height), Width: uint(width)}
		}
	}
	config.Process.Cwd = image.Config.WorkingDir
	if config.Process.Cwd == "" {
		config.Process.Cwd = "/"
	}
	if options.workdir != "" {
		config.Process.Cwd = options.workdir
	}
	if !path.IsAbs(config.Process.Cwd) || strings.ContainsRune(config.Process.Cwd, 0) {
		return oops.Errorf("working directory must be absolute")
	}
	root, err := os.OpenRoot(filepath.Join(bundle, "rootfs"))
	if err != nil {
		return err
	}
	defer root.Close()
	cwd, err := containerPath(root, config.Process.Cwd)
	if err != nil {
		return oops.Errorf("resolve working directory: %w", err)
	}
	if err = root.MkdirAll(cwd, 0755); err != nil {
		return oops.Errorf("create working directory: %w", err)
	}
	username := image.Config.User
	if options.user != "" {
		username = options.user
	}
	passwdPath, err := containerPath(root, "/etc/passwd")
	if err != nil {
		return oops.Errorf("resolve container passwd: %w", err)
	}
	passwd, _ := root.Open(passwdPath)
	if passwd != nil {
		defer passwd.Close()
	}
	groupPath, err := containerPath(root, "/etc/group")
	if err != nil {
		return oops.Errorf("resolve container group: %w", err)
	}
	group, _ := root.Open(groupPath)
	if group != nil {
		defer group.Close()
	}
	// nil *os.File 不能作为非 nil io.Reader 传给用户解析器。
	var account *user.ExecUser
	if passwd == nil && group == nil {
		account, err = user.GetExecUser(username, nil, nil, nil)
	} else if passwd == nil {
		account, err = user.GetExecUser(username, nil, nil, group)
	} else if group == nil {
		account, err = user.GetExecUser(username, nil, passwd, nil)
	} else {
		account, err = user.GetExecUser(username, nil, passwd, group)
	}
	if err != nil {
		return oops.Errorf("resolve container user: %w", err)
	}
	if account.Home == "" {
		account.Home = "/"
	}
	environment := []string{"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "HOME=" + account.Home}
	if options.terminal {
		environment = append(environment, "TERM=xterm")
	}
	config.Process.Env, err = mergeEnv(append(environment, image.Config.Env...), options.envFiles, options.env)
	if err != nil {
		return err
	}
	config.Process.User = spec.User{UID: uint32(account.Uid), GID: uint32(account.Gid)}
	for _, gid := range account.Sgids {
		config.Process.User.AdditionalGids = append(config.Process.User.AdditionalGids, uint32(gid))
	}
	config.Root.Readonly = options.readonly
	targets := map[string]bool{}
	addMount := func(mount spec.Mount) error {
		resolved, err := containerPath(root, mount.Destination)
		if err != nil {
			return oops.Errorf("resolve mount target %q: %w", mount.Destination, err)
		}
		mount.Destination = path.Join("/", filepath.ToSlash(resolved))
		if mount.Destination == "/" {
			return oops.Errorf("mount target must not resolve to container root")
		}
		if targets[mount.Destination] {
			return oops.Errorf("duplicate mount target %q", mount.Destination)
		}
		// 不在已有挂载内创建目标，也不覆盖前序挂载。
		for _, previous := range config.Mounts {
			resolved, err := containerPath(root, previous.Destination)
			if err != nil {
				return oops.Errorf("resolve previous mount target %q: %w", previous.Destination, err)
			}
			previousTarget := path.Join("/", filepath.ToSlash(resolved))
			if previousTarget == "/" || mount.Destination == previousTarget || strings.HasPrefix(mount.Destination, previousTarget+"/") || strings.HasPrefix(previousTarget, mount.Destination+"/") {
				return oops.Errorf("overlapping mount targets %q and %q", previousTarget, mount.Destination)
			}
		}
		targets[mount.Destination] = true
		config.Mounts = append(config.Mounts, mount)
		return nil
	}
	for _, value := range options.mounts {
		mount, err := stringToMount(value)
		if err != nil {
			return err
		}
		if err := addMount(mount); err != nil {
			return err
		}
	}
	for _, value := range options.volumes {
		mount, err := volumeMount(value)
		if err != nil {
			return err
		}
		if err := addMount(mount); err != nil {
			return err
		}
	}
	self, err := os.Executable()
	if err != nil {
		return oops.Errorf("locate container launcher: %w", err)
	}
	// 根目录不允许用户 bind，避免启动器挂载在用户源目录内创建文件。
	launcher := "/.bmc-exec-" + filepath.Base(bundle)
	if err := addMount(spec.Mount{Type: "bind", Source: self, Destination: launcher, Options: []string{"bind", "ro"}}); err != nil {
		return err
	}
	config.Process.Args = append([]string{launcher}, config.Process.Args...)
	// 用只读 bind 提供宿主 DNS/hosts，不写入镜像中的链接目标。
	for _, name := range []string{"hosts", "resolv.conf"} {
		resolved, err := containerPath(root, "/etc/"+name)
		if err != nil {
			return oops.Errorf("resolve network mount target: %w", err)
		}
		target := path.Join("/", filepath.ToSlash(resolved))
		if !targets[target] {
			if err := addMount(spec.Mount{Type: "bind", Source: "/etc/" + name, Destination: target, Options: []string{"bind", "ro"}}); err != nil {
				return err
			}
		}
	}
	raw, err = json.Marshal(&config)
	if err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(bundle, "config.json"), raw, 0600)
}

// 先按容器根解析绝对链接，再由 os.Root 限制实际文件操作的边界。
func containerPath(root *os.Root, name string) (string, error) {
	resolved, err := fs.RootPath(root.Name(), name)
	if err != nil {
		return "", err
	}
	return filepath.Rel(root.Name(), resolved)
}

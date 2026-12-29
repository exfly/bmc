package cmd

import (
	"bufio"
	"encoding/csv"
	"encoding/json"
	iofs "io/fs"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/containerd/continuity/fs"
	"github.com/moby/sys/user"
	spec "github.com/opencontainers/runtime-spec/specs-go"
	"golang.org/x/term"

	"github.com/exfly/bmc/pkg/errors"

	"github.com/exfly/bmc"
)

const (
	bindMountType          = "bind"
	readonlyMountField     = "readonly"
	volumeFieldCount       = 3
	containerDirectoryMode = 0755
)

func stringToMount(value string) (spec.Mount, error) {
	mount := spec.Mount{Type: bindMountType, Options: []string{"rbind", "rw"}}
	fields, err := csv.NewReader(strings.NewReader(value)).Read()
	if err != nil {
		return mount, errors.Wrap(errors.Errorf("invalid mount: %w", err))
	}
	seen := map[string]bool{}
	for _, field := range fields {
		key, val, hasValue := strings.Cut(field, "=")
		key, err = setMountField(&mount, key, val, hasValue)
		if err != nil {
			return mount, errors.Wrap(err)
		}
		if seen[key] {
			return mount, errors.Wrap(errors.Errorf("duplicate mount field %q", key))
		}
		seen[key] = true
		if key != readonlyMountField && (!hasValue || val == "") {
			return mount, errors.Wrap(errors.Errorf("mount field %q requires a value", key))
		}
	}
	if mount.Source == "" || !path.IsAbs(mount.Destination) || path.Clean(mount.Destination) != mount.Destination ||
		mount.Destination == "/" {
		return mount, errors.Wrap(errors.Errorf("bind source and absolute non-root target are required"))
	}
	mount.Source, err = filepath.Abs(mount.Source)
	if err != nil {
		return mount, errors.Wrap(err)
	}
	if _, err = os.Stat(mount.Source); err != nil {
		return mount, errors.Wrap(errors.Errorf("bind source must exist: %w", err))
	}
	return mount, nil
}

func volumeMount(value string) (spec.Mount, error) {
	parts := strings.Split(value, ":")
	if len(parts) < 2 || len(parts) > 3 || !filepath.IsAbs(parts[0]) {
		return spec.Mount{}, errors.Wrap(errors.Errorf("only absolute host-path bind volumes are supported"))
	}
	mode := "rw"
	if len(parts) == volumeFieldCount {
		mode = parts[2]
	}
	if mode != "ro" && mode != "rw" {
		return spec.Mount{}, errors.Wrap(errors.Errorf("unsupported volume mode %q", mode))
	}
	// 先校验目标，避免参数错误时创建宿主目录。
	if !path.IsAbs(parts[1]) || path.Clean(parts[1]) != parts[1] || parts[1] == "/" {
		return spec.Mount{}, errors.Wrap(errors.Errorf("volume target must be an absolute non-root path"))
	}
	if _, err := os.Stat(parts[0]); os.IsNotExist(err) {
		// #nosec G301 -- 保留 bind 源目录的既有 0755 权限，供容器中的非 root 用户访问。
		if mkdirErr := os.MkdirAll(parts[0], 0755); mkdirErr != nil {
			return spec.Mount{}, errors.Wrap(mkdirErr)
		}
	} else if err != nil {
		return spec.Mount{}, errors.Wrap(err)
	}
	return spec.Mount{
		Type:        bindMountType,
		Source:      parts[0],
		Destination: parts[1],
		Options:     []string{"rbind", mode},
	}, nil
}

func mergeEnv(image, files, values []string) ([]string, error) {
	result := []string{}
	positions := map[string]int{}
	set := func(value string) error { return setEnvValue(&result, positions, value) }
	for _, value := range image {
		if err := set(value); err != nil {
			return nil, errors.Wrap(err)
		}
	}
	for _, name := range files {
		if err := readEnvFile(name, set); err != nil {
			return nil, errors.Wrap(err)
		}
	}
	for _, value := range values {
		if err := set(value); err != nil {
			return nil, errors.Wrap(err)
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
	config, err := readSpecConfig(bmc.BinDataFs)
	if err != nil {
		return errors.Wrap(err)
	}
	config.Process.Args, err = processArgs(image, options, command)
	if err != nil {
		return errors.Wrap(err)
	}
	if err = setConsoleSize(config.Process, options, os.Stdin, os.Stdout, os.Stderr); err != nil {
		return errors.Wrap(err)
	}
	config.Process.Cwd, err = processWorkingDirectory(image, options)
	if err != nil {
		return errors.Wrap(err)
	}
	root, err := os.OpenRoot(filepath.Join(bundle, "rootfs"))
	if err != nil {
		return errors.Wrap(err)
	}
	defer root.Close()
	cwd, err := containerPath(root, config.Process.Cwd)
	if err != nil {
		return errors.Wrap(errors.Errorf("resolve working directory: %w", err))
	}
	if err = root.MkdirAll(cwd, containerDirectoryMode); err != nil {
		return errors.Wrap(errors.Errorf("create working directory: %w", err))
	}
	username := image.Config.User
	if options.user != "" {
		username = options.user
	}
	account, err := resolveExecUser(root, username)
	if err != nil {
		return errors.Wrap(err)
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
		return errors.Wrap(err)
	}
	config.Process.User, err = specUser(account)
	if err != nil {
		return errors.Wrap(err)
	}
	config.Root.Readonly = options.readonly
	if err = configureMounts(root, bundle, &config, options); err != nil {
		return errors.Wrap(err)
	}
	raw, err := json.Marshal(&config)
	if err != nil {
		return errors.Wrap(err)
	}
	return errors.Wrap(os.WriteFile(filepath.Join(bundle, "config.json"), raw, 0600))
}

// 先按容器根解析绝对链接，再由 [os.Root] 限制实际文件操作的边界。
func containerPath(root *os.Root, name string) (string, error) {
	resolved, err := fs.RootPath(root.Name(), name)
	if err != nil {
		return "", errors.Wrap(err)
	}
	relative, err := filepath.Rel(root.Name(), resolved)
	return relative, errors.Wrap(err)
}

func readSpecConfig(data iofs.ReadFileFS) (spec.Spec, error) {
	var config spec.Spec
	raw, err := data.ReadFile("config.json")
	if err != nil {
		return config, errors.Wrap(err)
	}
	err = json.Unmarshal(raw, &config)
	return config, errors.Wrap(err)
}

func processArgs(image *ManifestConfig, options runOptions, command []string) ([]string, error) {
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
	args := append(append([]string{}, entrypoint...), defaults...)
	if len(args) == 0 || args[0] == "" {
		return nil, errors.Wrap(errors.Errorf("no container command specified"))
	}
	for _, arg := range args {
		if strings.ContainsRune(arg, 0) {
			return nil, errors.Wrap(errors.Errorf("command contains NUL"))
		}
	}
	return args, nil
}

func setConsoleSize(process *spec.Process, options runOptions, stdin, stdout, stderr *os.File) error {
	process.Terminal = options.terminal
	if !options.terminal {
		return nil
	}
	console := stdin
	if !options.interactive {
		console = nil
		for _, host := range []*os.File{stdout, stderr, stdin} {
			if term.IsTerminal(int(host.Fd())) {
				console = host
				break
			}
		}
	}
	if console != nil {
		width, height, err := term.GetSize(int(console.Fd()))
		if err != nil {
			return errors.Wrap(errors.Errorf("read terminal size: %w", err))
		}
		// runc 首次转发窗口尺寸发生在启动后，初始尺寸必须写进 OCI 配置。
		process.ConsoleSize = &spec.Box{Height: uint(height), Width: uint(width)}
	}
	return nil
}

func resolveExecUser(root *os.Root, username string) (*user.ExecUser, error) {
	passwdPath, err := containerPath(root, "/etc/passwd")
	if err != nil {
		return nil, errors.Wrap(errors.Errorf("resolve container passwd: %w", err))
	}
	passwd, _ := root.Open(passwdPath)
	if passwd != nil {
		defer passwd.Close()
	}
	groupPath, err := containerPath(root, "/etc/group")
	if err != nil {
		return nil, errors.Wrap(errors.Errorf("resolve container group: %w", err))
	}
	group, _ := root.Open(groupPath)
	if group != nil {
		defer group.Close()
	}
	// nil *os.File 不能作为非 nil io.Reader 传给用户解析器。
	var account *user.ExecUser
	switch {
	case passwd == nil && group == nil:
		account, err = user.GetExecUser(username, nil, nil, nil)
	case passwd == nil:
		account, err = user.GetExecUser(username, nil, nil, group)
	case group == nil:
		account, err = user.GetExecUser(username, nil, passwd, nil)
	default:
		account, err = user.GetExecUser(username, nil, passwd, group)
	}
	if err != nil {
		return nil, errors.Wrap(errors.Errorf("resolve container user: %w", err))
	}
	return account, nil
}

func addSpecMount(root *os.Root, config *spec.Spec, targets map[string]bool, mount spec.Mount) error {
	resolved, err := containerPath(root, mount.Destination)
	if err != nil {
		return errors.Wrap(errors.Errorf("resolve mount target %q: %w", mount.Destination, err))
	}
	mount.Destination = path.Join("/", filepath.ToSlash(resolved))
	if mount.Destination == "/" {
		return errors.Wrap(errors.Errorf("mount target must not resolve to container root"))
	}
	if targets[mount.Destination] {
		return errors.Wrap(errors.Errorf("duplicate mount target %q", mount.Destination))
	}
	// 不在已有挂载内创建目标，也不覆盖前序挂载。
	for _, previous := range config.Mounts {
		resolvedInner, errInner := containerPath(root, previous.Destination)
		if errInner != nil {
			return errors.Wrap(errors.Errorf("resolve previous mount target %q: %w", previous.Destination, errInner))
		}
		previousTarget := path.Join("/", filepath.ToSlash(resolvedInner))
		if previousTarget == "/" || mount.Destination == previousTarget ||
			strings.HasPrefix(mount.Destination, previousTarget+"/") ||
			strings.HasPrefix(previousTarget, mount.Destination+"/") {
			return errors.Wrap(errors.Errorf("overlapping mount targets %q and %q", previousTarget, mount.Destination))
		}
	}
	targets[mount.Destination] = true
	config.Mounts = append(config.Mounts, mount)
	return nil
}

func configureMounts(root *os.Root, bundle string, config *spec.Spec, options runOptions) error {
	targets := map[string]bool{}
	for _, value := range options.mounts {
		mount, err := stringToMount(value)
		if err != nil {
			return errors.Wrap(err)
		}
		if errInner := addSpecMount(root, config, targets, mount); errInner != nil {
			return errInner
		}
	}
	for _, value := range options.volumes {
		mount, err := volumeMount(value)
		if err != nil {
			return errors.Wrap(err)
		}
		if errInner := addSpecMount(root, config, targets, mount); errInner != nil {
			return errInner
		}
	}
	self, err := os.Executable()
	if err != nil {
		return errors.Wrap(errors.Errorf("locate container launcher: %w", err))
	}
	// 根目录不允许用户 bind，避免启动器挂载在用户源目录内创建文件。
	launcher := "/.bmc-exec-" + filepath.Base(bundle)
	if errInner := addSpecMount(root, config, targets,
		spec.Mount{Type: bindMountType, Source: self, Destination: launcher, Options: []string{bindMountType, "ro"}},
	); errInner != nil {
		return errInner
	}
	config.Process.Args = append([]string{launcher}, config.Process.Args...)
	// 用只读 bind 提供宿主 DNS/hosts，不写入镜像中的链接目标。
	for _, name := range []string{"hosts", "resolv.conf"} {
		resolved, errInner := containerPath(root, "/etc/"+name)
		if errInner != nil {
			return errors.Wrap(errors.Errorf("resolve network mount target: %w", errInner))
		}
		target := path.Join("/", filepath.ToSlash(resolved))
		if !targets[target] {
			if errInnerInner := addSpecMount(
				root,
				config,
				targets,
				spec.Mount{
					Type:        bindMountType,
					Source:      "/etc/" + name,
					Destination: target,
					Options:     []string{bindMountType, "ro"},
				},
			); errInnerInner != nil {
				return errInnerInner
			}
		}
	}
	return nil
}

func readEnvFile(name string, set func(string) error) error {
	file, err := os.Open(name)
	if err != nil {
		return errors.Wrap(errors.Errorf("open env file: %w", err))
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
		return errors.Wrap(err)
	}
	if scanErr != nil {
		return errors.Wrap(scanErr)
	}
	if closeErr != nil {
		return errors.Wrap(closeErr)
	}
	return nil
}

func setEnvValue(result *[]string, positions map[string]int, value string) error {
	key, _, hasValue := strings.Cut(value, "=")
	if key == "" || strings.ContainsAny(key, "\x00\r\n") {
		return errors.Wrap(errors.Errorf("invalid environment variable name"))
	}
	if strings.ContainsRune(value, 0) {
		return errors.Wrap(errors.Errorf("environment contains NUL"))
	}
	if !hasValue {
		host, ok := os.LookupEnv(key)
		if !ok {
			if index, exists := positions[key]; exists {
				(*result)[index] = ""
				delete(positions, key)
			}
			return nil
		}
		value = key + "=" + host
	}
	if index, ok := positions[key]; ok {
		(*result)[index] = value
	} else {
		positions[key] = len(*result)
		*result = append(*result, value)
	}
	return nil
}

func setMountField(mount *spec.Mount, key, val string, hasValue bool) (string, error) {
	switch key {
	case "source", "src":
		key = "source"
		mount.Source = val
	case "target", "dst", "destination":
		key = "target"
		mount.Destination = val
	case "type":
		if val != bindMountType {
			return key, errors.Wrap(errors.Errorf("only bind mounts are supported"))
		}
	case readonlyMountField, "ro":
		key = readonlyMountField
		ro := true
		if hasValue {
			parsed, err := strconv.ParseBool(val)
			ro = parsed
			if err != nil {
				return key, errors.Wrap(errors.Errorf("invalid readonly value"))
			}
		}
		if ro {
			mount.Options[1] = "ro"
		}
	default:
		return key, errors.Wrap(errors.Errorf("unsupported mount field %q", key))
	}
	return key, nil
}

func processWorkingDirectory(image *ManifestConfig, options runOptions) (string, error) {
	cwd := image.Config.WorkingDir
	if cwd == "" {
		cwd = "/"
	}
	if options.workdir != "" {
		cwd = options.workdir
	}
	if !path.IsAbs(cwd) || strings.ContainsRune(cwd, 0) {
		return "", errors.Wrap(errors.Errorf("working directory must be absolute"))
	}
	return cwd, nil
}

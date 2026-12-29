package cmd

import (
	context "context"
	io "io"
	iofs "io/fs"
	slog "log/slog"
	os "os"
	time "time"

	spec "github.com/opencontainers/runtime-spec/specs-go"
	cobra "github.com/spf13/cobra"
)

type ContainerMetadata = containerMetadata
type ExitStatusError = exitStatusError

func NewExitStatusError(code int) *ExitStatusError { return &exitStatusError{code: code} }

type RunOptions struct {
	Network, Entrypoint, Workdir, User string
	Env, EnvFiles, Mounts, Volumes     []string
	Interactive, Terminal, Readonly    bool
	EntrypointSet                      bool
}

func (value RunOptions) internal() runOptions {
	return runOptions{
		network:       value.Network,
		entrypoint:    value.Entrypoint,
		workdir:       value.Workdir,
		user:          value.User,
		env:           value.Env,
		envFiles:      value.EnvFiles,
		mounts:        value.Mounts,
		volumes:       value.Volumes,
		interactive:   value.Interactive,
		terminal:      value.Terminal,
		readonly:      value.Readonly,
		entrypointSet: value.EntrypointSet,
	}
}

type RunDependencies struct {
	Platform string
	Runtime  func(bundle string) (string, error)
}

func (value RunDependencies) internal() runDependencies {
	return runDependencies{
		platform: value.Platform,
		runtime:  value.Runtime,
	}
}

func ContainerState(ctx context.Context, bin, bundle string) (string, error) {
	return containerState(ctx, bin, bundle)
}

func ExecCmd(ctx context.Context, bin string, args ...string) (string, error) {
	return execCmd(ctx, bin, args...)
}

func ExecCmdInteract(ctx context.Context, dir string, bin string, args ...string) error {
	return execCmdInteract(ctx, dir, bin, args...)
}

func ExecuteCommand(command *cobra.Command) { execute(command) }

func ExitCode(err error) int { return exitCode(err) }

func ExtractRuntime(bundle string) (string, error) { return extractRuntime(bundle) }

func ExtractRuntimeData(bundle string, data iofs.ReadFileFS) (string, error) {
	return extractRuntimeData(bundle, data)
}

func FileExists(filename string) bool { return fileExists(filename) }

func FinishContainer(root, bundle, bin string, autoRemove bool, runErr error) error {
	return finishContainer(root, bundle, bin, autoRemove, runErr)
}

func LoadImage(ctx context.Context, filename, bundle string) (*ManifestConfig, error) {
	return loadImage(ctx, filename, bundle)
}

func LockDataRoot(root string) (*os.File, error) { return lockDataRoot(root) }

func LockFile(path string, nonblock bool) (*os.File, error) { return lockFile(path, nonblock) }

func MergeEnv(image, files, values []string) ([]string, error) { return mergeEnv(image, files, values) }

func NewContainer(root string) (string, *os.File, error) { return newContainer(root) }

func NewLifecycleCommand(name string, deps RunDependencies) *cobra.Command {
	return newLifecycleCommand(name, deps.internal())
}

func NewRootCommand(logger *slog.Logger) *cobra.Command { return newRootCommand(logger) }

func NewRunCommand(deps RunDependencies) *cobra.Command { return newRunCommand(deps.internal()) }

func ReadMetadata(root, id string) (ContainerMetadata, error) { return readMetadata(root, id) }

func ReadSpecConfig(data iofs.ReadFileFS) (spec.Spec, error) { return readSpecConfig(data) }

func RemoveContainer(ctx context.Context, bin, bundle string) error {
	return removeContainer(ctx, bin, bundle)
}

func RunRuntime(
	ctx context.Context,
	bundle, bin string,
	interactive, terminal bool,
	stdout, stderr io.Writer,
	stdin io.Reader,
	lease ...*os.File,
) error {
	return runRuntime(ctx, bundle, bin, interactive, terminal, stdout, stderr, stdin, lease...)
}

func RunnerActive(bundle string) (bool, error) { return runnerActive(bundle) }

func RuntimeCommand(ctx context.Context, bin, bundle string, args ...string) ([]byte, error) {
	return runtimeCommand(ctx, bin, bundle, args...)
}

func SetConsoleSize(process *spec.Process, options RunOptions, stdin, stdout, stderr *os.File) error {
	return setConsoleSize(process, options.internal(), stdin, stdout, stderr)
}

func StdinIsTerminal() bool { return stdinIsTerminal() }

func StopContainer(ctx context.Context, bin, bundle string, timeout time.Duration) error {
	return stopContainer(ctx, bin, bundle, timeout)
}

func StringToMount(value string) (spec.Mount, error) { return stringToMount(value) }

func ValidContainerID(id string) bool { return validContainerID(id) }

func VolumeMount(value string) (spec.Mount, error) { return volumeMount(value) }

func WaitStopped(ctx context.Context, bin, bundle string, timeout time.Duration) (bool, error) {
	return waitStopped(ctx, bin, bundle, timeout)
}

func WriteMetadata(bundle string, metadata ContainerMetadata) error {
	return writeMetadata(bundle, metadata)
}

func WriteSpec(bundle string, image *ManifestConfig, options RunOptions, command []string) error {
	return writeSpec(bundle, image, options.internal(), command)
}

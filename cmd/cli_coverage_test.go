package cmd_test

import (
	"context"
	"io"
	"os"
	"path/filepath"
	"syscall"
	"testing"
	"time"

	"github.com/creack/pty"
	"github.com/stretchr/testify/require"

	"github.com/exfly/bmc"
	"github.com/exfly/bmc/cmd"
)

//nolint:paralleltest,reassign // 正式入口读取进程参数和 stdout，测试结束前恢复，不能并行。
func TestExecuteVersionEntrypoint(t *testing.T) {
	// 修改进程参数和输出文件，不能与其他测试并行。
	output, err := os.CreateTemp(t.TempDir(), "version-output-")
	require.NoError(t, err)
	t.Cleanup(func() { _ = output.Close() })
	func() {
		args, stdout := os.Args, os.Stdout
		defer func() { os.Args, os.Stdout = args, stdout }()
		os.Args, os.Stdout = []string{"bmc", "--version"}, output
		cmd.Execute()
	}()

	raw, err := os.ReadFile(output.Name())
	require.NoError(t, err)
	require.Equal(t, "bmc version "+bmc.Version+"\n", string(raw))
}

//nolint:paralleltest,reassign // 生产代码从 stdout 找宿主终端，临时替换后恢复，不能并行。
func TestRuntimeResizeReachesNoninteractiveConsole(t *testing.T) {
	// 临时提供宿主输出终端，避免改动全局 stdin 或环境变量。
	master, slave, err := pty.Open()
	require.NoError(t, err)
	t.Cleanup(func() { _ = master.Close(); _ = slave.Close() })
	require.NoError(t, pty.Setsize(slave, &pty.Winsize{Rows: 24, Cols: 80}))
	stdout := os.Stdout
	os.Stdout = slave
	defer func() { os.Stdout = stdout }()

	bundle := t.TempDir()
	fixtureFile(t, bundle, "metadata.json", "keep startup metadata")
	bin := fixedRuntime(t, `printf ready > ready
while [ "$(stty size)" != '41 103' ]; do sleep 0.01; done
printf resized > resized
`)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() {
		done <- cmd.RunRuntime(ctx, bundle, bin, false, true, io.Discard, io.Discard, nil)
	}()
	defer func() {
		cancel()
		if done != nil {
			require.NoError(t, <-done)
		}
	}()
	require.Eventually(t, func() bool {
		_, statErr := os.Stat(filepath.Join(bundle, "ready"))
		return statErr == nil
	}, 3*time.Second, 10*time.Millisecond)
	require.NoError(t, pty.Setsize(slave, &pty.Winsize{Rows: 41, Cols: 103}))
	require.NoError(t, syscall.Kill(os.Getpid(), syscall.SIGWINCH))
	require.Eventually(t, func() bool {
		_, statErr := os.Stat(filepath.Join(bundle, "resized"))
		return statErr == nil
	}, 3*time.Second, 10*time.Millisecond)
	err = <-done
	done = nil
	require.NoError(t, err)
	metadata, err := os.ReadFile(filepath.Join(bundle, "metadata.json"))
	require.NoError(t, err)
	require.Equal(t, "keep startup metadata", string(metadata))
}

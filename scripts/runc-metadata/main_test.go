package main

import (
	"bytes"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/exfly/bmc/pkg/errors"
)

func TestRun(t *testing.T) {
	t.Parallel()
	digest := "sha256:" + strings.Repeat("a", 64)
	valid := `{"tag_name":"v1.6.1","assets":[{"name":"runc.amd64","digest":"` + digest + `"}]}`
	for _, tc := range []struct {
		name  string
		input string
		args  []string
		want  string
	}{
		{name: "valid", input: valid, args: []string{"v1.6.1", "runc.amd64"}, want: digest + "\n"},
		{name: "unknown fields", input: strings.Replace(valid, `"tag_name"`, `"extra":true,"tag_name"`, 1), args: []string{"v1.6.1", "runc.amd64"}, want: digest + "\n"},
		{name: "arguments", input: valid},
		{name: "tag mismatch", input: valid, args: []string{"v1.6.2", "runc.amd64"}},
		{name: "missing asset", input: valid, args: []string{"v1.6.1", "runc.arm64"}},
		{name: "duplicate asset", input: strings.Replace(valid, `}]}`, `},{"name":"runc.amd64","digest":"`+digest+`"}]}`, 1), args: []string{"v1.6.1", "runc.amd64"}},
		{name: "invalid JSON", input: `{`, args: []string{"v1.6.1", "runc.amd64"}},
		{name: "trailing JSON", input: valid + `{}`, args: []string{"v1.6.1", "runc.amd64"}},
		{name: "null release", input: `null`, args: []string{"v1.6.1", "runc.amd64"}},
		{name: "invalid assets", input: `{"tag_name":"v1.6.1","assets":{}}`, args: []string{"v1.6.1", "runc.amd64"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Parallel()
			var output bytes.Buffer
			err := run(tc.args, strings.NewReader(tc.input), &output)
			if tc.want == "" {
				require.Error(t, err)
				require.Contains(t, errors.Stacktrace(err), "main.go:")
				require.Empty(t, output.String())
				return
			}
			require.NoError(t, err)
			require.Equal(t, tc.want, output.String())
		})
	}
}

func TestRunInvalidDigest(t *testing.T) {
	t.Parallel()
	for _, digest := range []string{`null`, `123`, `true`, `{}`, `[]`, `""`, `"sha256:bad"`, `"sha512:` + strings.Repeat("a", 64) + `"`, `"sha256:` + strings.Repeat("A", 64) + `"`, `"sha256:` + strings.Repeat("a", 63) + `"`, `"sha256:` + strings.Repeat("a", 65) + `"`, `"sha256:` + strings.Repeat("a", 64) + `\n"`} {
		t.Run(digest, func(t *testing.T) {
			t.Parallel()
			input := `{"tag_name":"v1.6.1","assets":[{"name":"runc.amd64","digest":` + digest + `}]}`
			var output bytes.Buffer
			err := run([]string{"v1.6.1", "runc.amd64"}, strings.NewReader(input), &output)
			require.Error(t, err)
			require.Contains(t, errors.Stacktrace(err), "main.go:")
			require.Empty(t, output.String())
		})
	}
}

//nolint:paralleltest,reassign // 正式入口读取进程参数和标准输入输出，测试结束前恢复，不能并行。
func TestMainSuccess(t *testing.T) {
	input, err := os.CreateTemp(t.TempDir(), "input")
	require.NoError(t, err)
	t.Cleanup(func() { require.NoError(t, input.Close()) })
	output, err := os.CreateTemp(t.TempDir(), "output")
	require.NoError(t, err)
	t.Cleanup(func() { require.NoError(t, output.Close()) })
	digest := "sha256:" + strings.Repeat("a", 64)
	_, err = input.WriteString(`{"tag_name":"v1","assets":[{"name":"asset","digest":"` + digest + `"}]}`)
	require.NoError(t, err)
	_, err = input.Seek(0, io.SeekStart)
	require.NoError(t, err)
	args, stdin, stdout := os.Args, os.Stdin, os.Stdout
	t.Cleanup(func() { os.Args, os.Stdin, os.Stdout = args, stdin, stdout })
	os.Args, os.Stdin, os.Stdout = []string{"runc-metadata", "v1", "asset"}, input, output
	main()
	_, err = output.Seek(0, io.SeekStart)
	require.NoError(t, err)
	data, err := io.ReadAll(output)
	require.NoError(t, err)
	require.Equal(t, digest+"\n", string(data))
}

func TestMainFailure(t *testing.T) {
	t.Parallel()
	executable := filepath.Join(t.TempDir(), "runc-metadata")
	buildOutput, err := exec.CommandContext(t.Context(), "go", "build", "-o", executable, ".").CombinedOutput()
	require.NoError(t, err, "%s", buildOutput)
	cmd := exec.CommandContext(t.Context(), executable, "v1", "asset")
	cmd.Stdin = strings.NewReader(`{"tag_name":"v1","assets":[{"name":"asset","digest":"private-context-marker"}]}`)
	var stdout, stderr bytes.Buffer
	cmd.Stdout, cmd.Stderr = &stdout, &stderr
	err = cmd.Run()
	var exitError *exec.ExitError
	require.ErrorAs(t, err, &exitError)
	require.Equal(t, 1, exitError.ExitCode())
	require.Empty(t, stdout.String())
	require.Contains(t, stderr.String(), "release 摘要格式非法")
	require.Contains(t, stderr.String(), "main.go:")
	require.NotContains(t, stderr.String(), "private-context-marker")
	require.NotContains(t, stderr.String(), "Context")
}

type brokenIO struct{}

func (brokenIO) Read([]byte) (int, error)  { return 0, io.ErrUnexpectedEOF }
func (brokenIO) Write([]byte) (int, error) { return 0, io.ErrClosedPipe }

func TestRunIOErrors(t *testing.T) {
	t.Parallel()
	require.ErrorIs(t, run([]string{"v1", "asset"}, brokenIO{}, io.Discard), io.ErrUnexpectedEOF)
	input := `{"tag_name":"v1","assets":[{"name":"asset","digest":"sha256:` + strings.Repeat("0", 64) + `"}]}`
	require.ErrorIs(t, run([]string{"v1", "asset"}, strings.NewReader(input), brokenIO{}), io.ErrClosedPipe)
}

package bmc_test

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestRuntimeDownloadIsPinnedAndVerified(t *testing.T) {
	t.Parallel()

	raw, err := os.ReadFile("Dockerfile")
	require.NoError(t, err)
	text := string(raw)
	for _, required := range []string{"ARG GO_VERSION", "golang:${GO_VERSION}-alpine", "RUNC_VERSION=v1.6.1", "6365b6142b042ad76e8bee7e9d2e55713f6ff67e7a764590257fc70b1a63fac8", "ee5749fa3e7478e8579c4c74db8d83f1a3636ce89f9527a83b573b468ab6eca5", "sha256sum -c"} {
		require.Contains(t, text, required, "Dockerfile missing %q", required)
	}
}

func TestBakeTargets(t *testing.T) {
	t.Parallel()

	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("需要 Docker Buildx 检查 Bake 配置")
	}
	for _, version := range []string{"", "bake-test"} {
		t.Run("version="+version, func(t *testing.T) {
			t.Parallel()

			cmd := exec.Command("bash", "scripts/build.sh", "--print")
			for _, entry := range os.Environ() {
				if !strings.HasPrefix(entry, "VERSION=") {
					cmd.Env = append(cmd.Env, entry)
				}
			}
			if version != "" {
				cmd.Env = append(cmd.Env, "VERSION="+version)
			} else {
				version = "dev"
			}
			output, err := cmd.Output()
			require.NoError(t, err, "读取 Bake 配置失败: %v\n%s", err, output)
			var plan struct {
				Group map[string]struct {
					Targets []string `json:"targets"`
				} `json:"group"`
				Target map[string]struct {
					Context    string            `json:"context"`
					Dockerfile string            `json:"dockerfile"`
					Target     string            `json:"target"`
					Platforms  []string          `json:"platforms"`
					Args       map[string]string `json:"args"`
					Output     []struct {
						Type string `json:"type"`
						Dest string `json:"dest"`
					} `json:"output"`
				} `json:"target"`
			}
			require.NoError(t, json.Unmarshal(output, &plan))
			require.Equal(
				t,
				[]string{"build-amd64", "build-arm64"},
				plan.Group["default"].Targets,
				"默认构建目标错误: %+v",
				plan.Group,
			)
			for _, arch := range []string{"amd64", "arm64"} {
				target := plan.Target["build-"+arch]
				require.Equal(t, ".", target.Context, "%s 构建配置错误: %+v", arch, target)
				require.Equal(t, "Dockerfile", target.Dockerfile, "%s 构建配置错误: %+v", arch, target)
				require.Equal(t, "binary", target.Target, "%s 构建配置错误: %+v", arch, target)
				require.Equal(t, []string{"linux/" + arch}, target.Platforms, "%s 构建配置错误: %+v", arch, target)
				require.Equal(t, version, target.Args["VERSION"], "%s 构建配置错误: %+v", arch, target)
				require.Len(t, target.Output, 1, "%s 构建配置错误: %+v", arch, target)
				require.Equal(t, "local", target.Output[0].Type, "%s 构建配置错误: %+v", arch, target)
				require.Equal(t, ".", target.Output[0].Dest, "%s 构建配置错误: %+v", arch, target)
			}
		})
	}
}

func TestBakeMakeTargets(t *testing.T) {
	t.Parallel()

	tools := t.TempDir()
	require.NoError(
		t,
		os.WriteFile(
			filepath.Join(tools, "docker"),
			[]byte("#!/bin/sh\nprintf '%s\\n' \"$VERSION\" \"$@\"\nexit \"${BAKE_TEST_STATUS:-0}\"\n"),
			0755,
		),
	)
	for _, target := range []string{"build-amd64", "bake"} {
		for _, version := range []string{"", "bake-test"} {
			t.Run(target+"/version="+version, func(t *testing.T) {
				t.Parallel()

				args := []string{
					"--no-print-directory",
					"-s",
					target,
					"CI_COMMIT_REF_NAME=bake-branch",
					"CI_COMMIT_SHA=123456789abcdef",
				}
				wantVersion := "bake-branch-12345678"
				if version != "" {
					args = append(args, "VERSION="+version)
					wantVersion = version
				}
				want := wantVersion + "\nbuildx\nbake\n"
				if target == "build-amd64" {
					want += "build-amd64\n"
				}
				for _, status := range []string{"0", "23"} {
					checkBakeMakeCommand(t, args, tools, target, status, want)
				}
			})
		}
	}
}

func checkBakeMakeCommand(t *testing.T, args []string, tools, target, status, want string) {
	t.Helper()
	cmd := exec.Command("make", args...)
	cmd.Env = append(
		os.Environ(),
		"PATH="+tools+string(os.PathListSeparator)+os.Getenv("PATH"),
		"BAKE_TEST_STATUS="+status,
	)
	output, err := cmd.CombinedOutput()
	if status == "0" {
		require.NoError(t, err, "make %s 未调用预期 Bake 命令: %v\n%s", target, err, output)
		require.Equal(t, want, string(output), "make %s 未调用预期 Bake 命令", target)
	} else {
		require.Error(t, err, "make %s 忽略了构建失败", target)
	}
}

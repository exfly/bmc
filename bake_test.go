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
	require.NotContains(t, strings.Fields(text), "jq", "下载 runc 不应额外安装 jq")
	for _, required := range []string{"ARG GO_VERSION", "ARG DOCKER_REGISTRY=docker.1ms.run", "${BMC_DOCKER_REGISTRY%/}/library/golang:${GO_VERSION}-alpine", "rm -rf bin", "bash scripts/download-runc.sh"} {
		require.Contains(t, text, required, "Dockerfile missing %q", required)
	}
}

func TestBakeTargets(t *testing.T) {
	t.Parallel()

	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("需要 Docker Buildx 检查 Bake 配置")
	}
	for _, test := range []struct{ version, registry, wantRegistry string }{
		{"", "<unset>", "docker.1ms.run"}, {"bake-test", "<unset>", "docker.1ms.run"},
		{"", "", "docker.1ms.run"}, {"bake-test", "", "docker.1ms.run"},
		{"", "registry.example:5000", "registry.example:5000"}, {"bake-test", "registry.example:5000", "registry.example:5000"},
		{"", "docker.io", "docker.io"}, {"bake-test", "docker.io", "docker.io"},
		{"", "docker.1ms.run/", "docker.1ms.run"}, {"", "registry.example:5000///", "registry.example:5000"},
		{"", "docker.io///", "docker.io"},
	} {
		version, registry := test.version, test.registry
		t.Run("registry="+registry+"/version="+version, func(t *testing.T) {
			t.Parallel()

			cmd := exec.Command("bash", "scripts/build.sh", "--print")
			for _, entry := range os.Environ() {
				if !strings.HasPrefix(entry, "VERSION=") && !strings.HasPrefix(entry, "DOCKER_REGISTRY=") {
					cmd.Env = append(cmd.Env, entry)
				}
			}
			if version != "" {
				cmd.Env = append(cmd.Env, "VERSION="+version)
			} else {
				version = "dev"
			}
			if registry != "<unset>" {
				cmd.Env = append(cmd.Env, "DOCKER_REGISTRY="+registry)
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
				require.Equal(t, test.wantRegistry, target.Args["DOCKER_REGISTRY"])
				require.Equal(t, version, target.Args["VERSION"], "%s 构建配置错误: %+v", arch, target)
				require.Len(t, target.Output, 1, "%s 构建配置错误: %+v", arch, target)
				require.Equal(t, "local", target.Output[0].Type, "%s 构建配置错误: %+v", arch, target)
				require.Equal(t, ".", target.Output[0].Dest, "%s 构建配置错误: %+v", arch, target)
			}
		})
	}
}

func TestDirectBakeRegistry(t *testing.T) {
	t.Parallel()

	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("需要 Docker Buildx 检查 Bake 配置")
	}
	for _, registry := range []string{"docker.1ms.run/", "registry.example:5000///", "docker.io///"} {
		t.Run(registry, func(t *testing.T) {
			t.Parallel()

			cmd := exec.Command("docker", "buildx", "bake", "--print")
			cmd.Env = append(os.Environ(), "GO_VERSION=1.26.0", "DOCKER_REGISTRY="+registry)
			output, err := cmd.Output()
			require.NoError(t, err)
			var plan struct {
				Target map[string]struct {
					Args map[string]string `json:"args"`
				} `json:"target"`
			}
			require.NoError(t, json.Unmarshal(output, &plan))
			for _, arch := range []string{"amd64", "arm64"} {
				require.Equal(t, strings.TrimRight(registry, "/"), plan.Target["build-"+arch].Args["DOCKER_REGISTRY"])
			}
		})
	}
}

func TestDirectDockerfileRegistry(t *testing.T) {
	t.Parallel()

	for _, file := range []string{"Dockerfile", "Dockerfile.example"} {
		t.Run(file, func(t *testing.T) {
			t.Parallel()

			raw, err := os.ReadFile(file)
			require.NoError(t, err)
			for _, line := range []string{
				"ARG BMC_DOCKER_REGISTRY=${DOCKER_REGISTRY:-docker.1ms.run}",
				"ARG BMC_DOCKER_REGISTRY=${BMC_DOCKER_REGISTRY%%//*}",
				"${BMC_DOCKER_REGISTRY%/}/library/",
			} {
				require.Contains(t, string(raw), line)
			}
			t.Run("BuildKit", func(t *testing.T) {
				t.Parallel()

				if output, dockerErr := exec.Command("docker", "info").CombinedOutput(); dockerErr != nil {
					t.Skipf("需要可用的 Docker daemon 检查 BuildKit 参数展开: %v\n%s", dockerErr, output)
				}
				prefix, _, _ := strings.Cut(string(raw), "FROM ")
				probe := filepath.Join(t.TempDir(), "Dockerfile")
				content := prefix + "FROM scratch\nARG BMC_DOCKER_REGISTRY\nARG RESULT=${BMC_DOCKER_REGISTRY%/}\n"
				require.NoError(t, os.WriteFile(probe, []byte(content), 0600))
				for _, registry := range []string{
					"<unset>", "", "docker.1ms.run/", "registry.example:5000", "registry.example:5000///", "docker.io", "docker.io///",
				} {
					t.Run("registry="+registry, func(t *testing.T) {
						t.Parallel()

						checkDockerfileRegistry(t, probe, registry)
					})
				}
			})
		})
	}
}

func checkDockerfileRegistry(t *testing.T, probe, registry string) {
	t.Helper()

	args := []string{"buildx", "build", "--call=outline", "--file", probe}
	want := strings.TrimRight(registry, "/")
	if registry != "<unset>" {
		args = append(args, "--build-arg", "DOCKER_REGISTRY="+registry)
	}
	if registry == "<unset>" || registry == "" {
		want = "docker.1ms.run"
	}
	cmd := exec.Command("docker", append(args, filepath.Dir(probe))...)
	output, err := cmd.CombinedOutput()
	require.NoError(t, err, "%s", output)
	for line := range strings.SplitSeq(string(output), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 2 && fields[0] == "RESULT" {
			require.Equal(t, want, fields[1], registry)

			return
		}
	}
	t.Fatalf("BuildKit 未返回展开结果: %s", output)
}

func TestBakeMirrorArgs(t *testing.T) {
	t.Parallel()

	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("需要 Docker Buildx 检查 Bake 配置")
	}
	defaults := map[string]string{
		"GOPROXY":                     "https://goproxy.cn,direct",
		"GOSUMDB":                     "sum.golang.google.cn",
		"GITHUB_RELEASE_PROXY_PREFIX": "https://gh-proxy.org/",
		"ALPINE_MIRROR":               "https://mirrors.tuna.tsinghua.edu.cn/alpine",
	}
	for _, value := range []string{"<unset>", "", "https://mirror.example/path/"} {
		t.Run(value, func(t *testing.T) {
			t.Parallel()

			cmd := exec.Command("docker", "buildx", "bake", "--print")
			cmd.Env = bakeMirrorEnvironment(defaults, value)
			output, err := cmd.Output()
			require.NoError(t, err, "%s", output)
			var plan struct {
				Target map[string]struct {
					Args map[string]string `json:"args"`
				} `json:"target"`
			}
			require.NoError(t, json.Unmarshal(output, &plan))
			for _, arch := range []string{"amd64", "arm64"} {
				for key, fallback := range defaults {
					want := value
					if value == "<unset>" || (key == "ALPINE_MIRROR" && value == "") {
						want = fallback
					}
					require.Equal(t, want, plan.Target["build-"+arch].Args[key], key)
				}
			}
		})
	}
	cmd := exec.Command("docker", "buildx", "bake", "--print")
	cmd.Env = append(os.Environ(), "GO_VERSION=1.26.0", "ALPINE_MIRROR=")
	output, err := cmd.CombinedOutput()
	require.Error(t, err)
	require.Contains(t, string(output), "ALPINE_MIRROR")
}

func bakeMirrorEnvironment(defaults map[string]string, value string) []string {
	environment := make([]string, 0, len(os.Environ())+len(defaults)+1)
	for _, entry := range os.Environ() {
		key, _, _ := strings.Cut(entry, "=")
		if _, ok := defaults[key]; !ok && key != "GO_VERSION" {
			environment = append(environment, entry)
		}
	}
	environment = append(environment, "GO_VERSION=1.26.0")
	for key := range defaults {
		if value != "<unset>" && (key != "ALPINE_MIRROR" || value != "") {
			environment = append(environment, key+"="+value)
		}
	}

	return environment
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

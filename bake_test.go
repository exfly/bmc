package bmc

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func TestBakeTargets(t *testing.T) {
	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("需要 Docker Buildx 检查 Bake 配置")
	}
	for _, version := range []string{"", "bake-test"} {
		t.Run("version="+version, func(t *testing.T) {
			cmd := exec.Command("docker", "buildx", "bake", "--print")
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
			if err != nil {
				t.Fatalf("读取 Bake 配置失败: %v\n%s", err, output)
			}
			var plan struct {
				Group  map[string]struct{ Targets []string }
				Target map[string]struct {
					Context, Dockerfile, Target string
					Platforms                   []string
					Args                        map[string]string
					Output                      []struct{ Type, Dest string }
				}
			}
			if err := json.Unmarshal(output, &plan); err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(plan.Group["default"].Targets, []string{"build-amd64", "build-arm64"}) {
				t.Fatalf("默认构建目标错误: %+v", plan.Group)
			}
			for _, arch := range []string{"amd64", "arm64"} {
				target := plan.Target["build-"+arch]
				if target.Context != "." || target.Dockerfile != "Dockerfile" || target.Target != "binary" ||
					!reflect.DeepEqual(target.Platforms, []string{"linux/" + arch}) || target.Args["VERSION"] != version ||
					len(target.Output) != 1 || target.Output[0].Type != "local" || target.Output[0].Dest != "." {
					t.Errorf("%s 构建配置错误: %+v", arch, target)
				}
			}
		})
	}
}

func TestBakeMakeTargets(t *testing.T) {
	tools := t.TempDir()
	if err := os.WriteFile(filepath.Join(tools, "docker"), []byte("#!/bin/sh\nprintf '%s\\n' \"$VERSION\" \"$@\"\nexit \"${BAKE_TEST_STATUS:-0}\"\n"), 0755); err != nil {
		t.Fatal(err)
	}
	for _, target := range []string{"build-amd64", "bake"} {
		for _, version := range []string{"", "bake-test"} {
			t.Run(target+"/version="+version, func(t *testing.T) {
				args := []string{"--no-print-directory", "-s", target, "CI_COMMIT_REF_NAME=bake-branch", "CI_COMMIT_SHA=123456789abcdef"}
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
					cmd := exec.Command("make", args...)
					cmd.Env = append(os.Environ(), "PATH="+tools+string(os.PathListSeparator)+os.Getenv("PATH"), "BAKE_TEST_STATUS="+status)
					output, err := cmd.CombinedOutput()
					if status == "0" && (err != nil || string(output) != want) {
						t.Fatalf("make %s 未调用预期 Bake 命令: %v\n%s", target, err, output)
					}
					if status != "0" && err == nil {
						t.Fatalf("make %s 忽略了构建失败", target)
					}
				}
			})
		}
	}
}

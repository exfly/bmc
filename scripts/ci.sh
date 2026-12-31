#!/usr/bin/env bash
set -Eeuo pipefail

stack_error() {
    local status=$1 frame=0
    printf '[ci] 失败（退出码 %s）\n' "$status" >&2
    while caller "$frame" >&2; do frame=$((frame + 1)); done
    exit "$status"
}
trap 'stack_error "$?"' ERR
root=$(cd "$(dirname "$0")/.." && pwd -P)
[[ $# == 0 ]] || { printf '%s\n' '[ci] 不接受参数' >&2; stack_error 1; }
cd "$root"
printf '%s\n' '[ci] 校验配置'
golangci-lint config verify
printf '%s\n' '[ci] 运行静态检查'
bash scripts/lint.sh
printf '%s\n' '[ci] 运行单元测试'
bash scripts/test.sh
printf '%s\n' '[ci] 运行集成测试'
if [[ "$(uname -s)" == Linux && "$(id -u)" != 0 ]]; then
    # sudo 前读取 setup-go 的缓存路径，避免改用 root 的缓存。
    gopath=$(go env GOPATH)
    gomodcache=$(go env GOMODCACHE)
    gocache=$(go env GOCACHE)
    environment=("PATH=$PATH" "GOPATH=$gopath" "GOMODCACHE=$gomodcache" "GOCACHE=$gocache")
    for variable in GITHUB_ACTIONS GOSUMDB GOPROXY IMAGE_TAR BMC_BIN GITHUB_RELEASE_PROXY_PREFIX DOCKER_REGISTRY BMC_DISTRO_IMAGES BMC_RUNC_CACHE_DIR BMC_IMAGE_CACHE_DIR; do
        if declare -p "$variable" >/dev/null 2>&1; then environment+=("$variable=${!variable}"); fi
    done
    sudo env "${environment[@]}" bash scripts/test-integration.sh
else
    bash scripts/test-integration.sh
fi
printf '%s\n' '[ci] 检查通过'

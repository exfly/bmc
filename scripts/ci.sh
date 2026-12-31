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
integration=(bash scripts/test-integration.sh)
if [[ "$(uname -s)" == Linux && "$(id -u)" != 0 ]]; then
    # sudo 前读取 setup-go 的缓存路径，避免改用 root 的缓存。
    gopath=$(go env GOPATH)
    gomodcache=$(go env GOMODCACHE)
    gocache=$(go env GOCACHE)
    environment=("PATH=$PATH" "GOPATH=$gopath" "GOMODCACHE=$gomodcache" "GOCACHE=$gocache")
    for variable in GITHUB_ACTIONS GOSUMDB GOPROXY IMAGE_TAR BMC_BIN GITHUB_RELEASE_PROXY_PREFIX DOCKER_REGISTRY BMC_DISTRO_IMAGES BMC_RUNC_CACHE_DIR BMC_IMAGE_CACHE_DIR; do
        if declare -p "$variable" >/dev/null 2>&1; then environment+=("$variable=${!variable}"); fi
    done
    integration=(sudo env "${environment[@]}" bash scripts/test-integration.sh)
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-ci.XXXXXX")
pids=()
stages=(lint test test-integration)
cleanup() {
    local status=$? pid stage
    trap - EXIT
    trap '' INT TERM
    # 只通知脚本本身，集成脚本负责等独立会话中的真实测试完成清理。
    for pid in ${pids[@]+"${pids[@]}"}; do kill -TERM "$pid" 2>/dev/null || true; done
    for pid in ${pids[@]+"${pids[@]}"}; do wait "$pid" 2>/dev/null || true; done
    for stage in "${stages[@]}"; do
        if [[ -f "$work/$stage.log" ]]; then
            printf '[ci] 阶段日志：%s\n' "$stage"
            cat "$work/$stage.log"
        fi
    done
    rm -rf -- "$work"
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf '%s\n' '[ci] 运行静态检查' '[ci] 运行单元测试' '[ci] 运行集成测试'
# 独立进程组避免终端信号绕过脚本自己的清理逻辑。
set -m
bash scripts/lint.sh > "$work/lint.log" 2>&1 &
pids+=("$!")
bash scripts/test.sh > "$work/test.log" 2>&1 &
pids+=("$!")
"${integration[@]}" > "$work/test-integration.log" 2>&1 &
pids+=("$!")
set +m
status=0
for index in 0 1 2; do
    if wait "${pids[$index]}"; then
        printf '[ci] 阶段通过：%s\n' "${stages[$index]}"
    else
        code=$?
        printf '[ci] 阶段失败：%s（退出码 %s）\n' "${stages[$index]}" "$code" >&2
        if [[ "$status" == 0 ]]; then status=$code; fi
    fi
done
pids=()
if [[ "$status" != 0 ]]; then stack_error "$status"; fi
printf '%s\n' '[ci] 检查通过'

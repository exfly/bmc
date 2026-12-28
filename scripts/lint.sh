#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
fail() { printf '[lint] %s\n' "$*" >&2; exit 1; }
[[ $# == 0 ]] || fail '不接受参数，固定检查默认和 integration 构建标签'
for tool in golangci-lint mkdir touch rm; do
    command -v "$tool" >/dev/null 2>&1 || fail "缺少依赖：$tool"
done
created_runtime=0
trap 'if [[ "$created_runtime" == 1 ]]; then rm -f -- "$root/bin/runc"; fi' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'status=$?; printf "[lint] 失败（退出码 %s，第 %s 行）\n" "$status" "$LINENO" >&2; exit "$status"' ERR

cd "$root"
[[ ! -L bin && ! -L bin/runc ]] || fail 'bin 和 bin/runc 不能是符号链接，避免修改仓库外文件'
if [[ ! -e bin/runc ]]; then
    mkdir -p bin
    touch bin/runc
    created_runtime=1
fi
export GOOS=linux CGO_ENABLED=0
printf '%s\n' '[lint] 检查 Linux 默认构建及测试源码'
golangci-lint run --config .golangci.yml --build-tags= ./...
printf '%s\n' '[lint] 检查 Linux integration 构建及测试源码'
golangci-lint run --config .golangci.yml --build-tags=integration ./...
printf '%s\n' '[lint] 检查通过'

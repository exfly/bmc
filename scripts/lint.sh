#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
fail() { printf '[lint] %s\n' "$*" >&2; exit 1; }
[[ $# == 0 ]] || fail '不接受参数，固定检查默认和 integration 构建标签'
for tool in golangci-lint mktemp mkdir cp rm; do
    command -v "$tool" >/dev/null 2>&1 || fail "缺少依赖：$tool"
done
work=
trap 'if [[ -n "$work" ]]; then rm -rf -- "$work"; fi' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'status=$?; printf "[lint] 失败（退出码 %s，第 %s 行）\n" "$status" "$LINENO" >&2; exit "$status"' ERR

cd "$root"
[[ ! -L bin && ! -L bin/runc ]] || fail 'bin 和 bin/runc 不能是符号链接，避免修改仓库外文件'
if [[ ! -e bin/runc ]]; then
    work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-lint.XXXXXX")
    work=$(cd "$work" && pwd -P)
    mkdir "$work/bin"
    cp bindata.go "$work/bindata.go"
    printf '%s\n' '#!/bin/sh' 'exit 1' > "$work/bin/runc"
    json_path() {
        local value=$1
        value=${value//\\/\\\\}
        value=${value//\"/\\\"}
        value=${value//$'\n'/\\n}
        value=${value//$'\r'/\\r}
        value=${value//$'\t'/\\t}
        printf '"%s"' "$value"
    }
    printf '{"Replace":{%s:%s,%s:%s}}\n' \
        "$(json_path "$root/bindata.go")" "$(json_path "$work/bindata.go")" \
        "$(json_path "$root/bin/runc")" "$(json_path "$work/bin/runc")" > "$work/overlay.json"
    # GOFLAGS 按整体参数引用，允许临时目录含空格。
    if [[ "$work" != *'"'* ]]; then
        export GOFLAGS="${GOFLAGS:-} \"-overlay=$work/overlay.json\""
    elif [[ "$work" != *"'"* ]]; then
        export GOFLAGS="${GOFLAGS:-} '-overlay=$work/overlay.json'"
    else
        fail '临时目录不能同时包含单引号和双引号'
    fi
fi
export GOOS=linux CGO_ENABLED=0
printf '%s\n' '[lint] 检查 Linux 默认构建及测试源码'
golangci-lint run --config .golangci.yml --build-tags= ./...
printf '%s\n' '[lint] 检查 Linux integration 构建及测试源码'
golangci-lint run --config .golangci.yml --build-tags=integration ./...
printf '%s\n' '[lint] 检查通过'

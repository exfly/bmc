#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
fail() { printf '[runc] %s\n' "$*" >&2; exit 1; }
arch=${1:?需要 runc 架构}
case "$arch" in amd64|arm64) ;; *) fail "不支持的 runc 架构：$arch" ;; esac
version=$(awk '$1 == "github.com/opencontainers/runc" { print $2 } $1 == "require" && $2 == "github.com/opencontainers/runc" { print $3 }' "$root/tools/runc/go.mod")
[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'tools/runc/go.mod 的 runc 版本非法'
# 官方 API 摘要与二进制使用同一代理前缀，配置代理即信任其提供的内容。
metadata=$(curl -fsSL "${GITHUB_RELEASE_PROXY_PREFIX-}https://api.github.com/repos/opencontainers/runc/releases/tags/$version") || fail '官方 release 摘要下载失败'
checksum=$(printf '%s' "$metadata" | jq -er --arg tag "$version" --arg asset "runc.$arch" 'select(.tag_name == $tag) | [.assets[] | select(.name == $asset) | .digest] | select(length == 1) | .[0] | select(type == "string" and test("^sha256:[0-9a-f]{64}$"))') || fail '官方 release 版本或摘要非法'
checksum=${checksum#sha256:}
cd "$root"
[[ ! -L bin && ! -L bin/runc ]] || fail 'bin 和 bin/runc 不能是符号链接'
if [[ -e bin/runc ]]; then
    printf '%s  bin/runc\n' "$checksum" | sha256sum -c - || fail '已有 runc 校验失败；文件未修改'
    exit 0
fi
mkdir -p bin
temporary=$(mktemp bin/.runc.XXXXXX)
trap 'rm -f -- "$temporary"' EXIT
printf '[runc] 准备 %s（%s）\n' "$version" "$arch"
curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 -fsSL --output "$temporary" \
    "${GITHUB_RELEASE_PROXY_PREFIX-}https://github.com/opencontainers/runc/releases/download/$version/runc.$arch" || fail 'runc 下载失败'
printf '%s  %s\n' "$checksum" "$temporary" | sha256sum -c - || fail 'runc 校验失败'
chmod +x "$temporary"
ln "$temporary" bin/runc || fail 'runc 发布失败；已有目标未修改'

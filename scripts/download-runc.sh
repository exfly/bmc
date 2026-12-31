#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
fail() { printf '[runc] %s\n' "$*" >&2; exit 1; }
arch=${1:?需要 runc 架构}
case "$arch" in amd64|arm64) ;; *) fail "不支持的 runc 架构：$arch" ;; esac
version=$(awk '$1 == "github.com/opencontainers/runc" { print $2 } $1 == "require" && $2 == "github.com/opencontainers/runc" { print $3 }' "$root/tools/runc/go.mod")
[[ "$version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'tools/runc/go.mod 的 runc 版本非法'
cd "$root"
[[ ! -L bin && ! -L bin/runc ]] || fail 'bin 和 bin/runc 不能是符号链接'
[[ ! -e bin || -d bin ]] || fail 'bin 必须是目录'
[[ ! -e bin/runc || -f bin/runc ]] || fail '已有 runc 必须是普通文件；文件未修改'
cache=${BMC_RUNC_CACHE_DIR-${XDG_CACHE_HOME:-${HOME:?需要 HOME}}/bmc/runc}
[[ -n "$cache" ]] || fail 'BMC_RUNC_CACHE_DIR 不能为空'
[[ "$cache" == /* ]] || cache="$root/$cache"
# 拒绝路径中任何链接，不通过 realpath 隐藏链接。
path=/
IFS=/ read -r -a components <<< "$cache"
for component in "${components[@]}"; do
    [[ -n "$component" && "$component" != . ]] || continue
    [[ "$component" != .. ]] || fail 'runc 缓存路径不能包含 ..'
    path="${path%/}/$component"
    [[ ! -L "$path" ]] || fail 'runc 缓存路径不能包含符号链接'
done
(umask 077; mkdir -p "$cache") || fail '无法创建 runc 缓存目录'
[[ -d "$cache" && -O "$cache" ]] || fail 'runc 缓存目录必须归当前用户所有'
mode=$(stat -c %a "$cache" 2>/dev/null || stat -f %Lp "$cache")
(( (8#$mode & 0022) == 0 )) || fail 'runc 缓存目录不能允许其他用户写入'
export GITHUB_RELEASE_PROXY_PREFIX=${GITHUB_RELEASE_PROXY_PREFIX-https://gh-proxy.org/}
# 快照绑定首次获取时的来源策略，不代表离线重新向官方确认。
key=$(printf '%s\n' "$version" "$arch" "${GITHUB_RELEASE_PROXY_PREFIX-}" | sha256sum)
key=${key%% *}
digest_file="$cache/$key.sha256"
binary_file="$cache/$key.runc"
for file in "$digest_file" "$binary_file"; do
    [[ ! -L "$file" && ( ! -e "$file" || ( -f "$file" && -O "$file" ) ) ]] || fail 'runc 缓存项必须是当前用户的普通文件，不能是链接'
    if [[ -e "$file" ]]; then
        mode=$(stat -c %a "$file" 2>/dev/null || stat -f %Lp "$file")
        (( (8#$mode & 0022) == 0 )) || fail 'runc 缓存项不能允许其他用户写入'
    fi
done
temporary=$(mktemp "$cache/.tmp.XXXXXX")
curl_error=
trap 'rm -f -- "$temporary" "$curl_error"' EXIT
trap 'exit 1' HUP INT TERM
curl_error=$(mktemp "$cache/.tmp.XXXXXX")
download() {
    local result=0 line variable value userinfo='([[:alpha:]][[:alnum:]+.-]*://)[^[:space:]/]*@'
    curl --http1.1 --retry 3 --retry-all-errors --retry-delay 2 --retry-max-time 300 \
        --connect-timeout 10 --max-time 120 -fsSL "$@" 2> "$curl_error" || result=$?
    while IFS= read -r line || [[ -n "$line" ]]; do
        for variable in GITHUB_RELEASE_PROXY_PREFIX GITHUB_TOKEN HTTPS_PROXY HTTP_PROXY ALL_PROXY https_proxy http_proxy all_proxy FTP_PROXY ftp_proxy; do
            value=${!variable-}
            if [[ -n "$value" ]]; then line=${line//"$value"/[REDACTED]}; fi
        done
        while [[ "$line" =~ $userinfo ]]; do
            line=${line//"${BASH_REMATCH[0]}"/"${BASH_REMATCH[1]}[REDACTED]"}
        done
        printf '%s\n' "$line" >&2
    done < "$curl_error"
    return "$result"
}
if [[ -e "$digest_file" ]]; then
    checksum=$(< "$digest_file")
    [[ "$checksum" =~ ^[0-9a-f]{64}$ ]] || fail 'runc 缓存摘要非法'
else
    # 官方 API 摘要与二进制使用同一代理前缀，配置代理即信任其提供的内容。
    download --output "$temporary" "${GITHUB_RELEASE_PROXY_PREFIX-}https://api.github.com/repos/opencontainers/runc/releases/tags/$version" || fail '官方 release 摘要下载失败'
    checksum=$(go run ./scripts/runc-metadata "$version" "runc.$arch" < "$temporary" 2>/dev/null) || fail '官方 release 版本或摘要非法'
    checksum=${checksum#sha256:}
    [[ "$checksum" =~ ^[0-9a-f]{64}$ ]] || fail '官方 release 摘要格式非法'
    printf '%s\n' "$checksum" > "$temporary"
    chmod 600 "$temporary"
    if ! ln "$temporary" "$digest_file" 2>/dev/null; then
        [[ ! -L "$digest_file" && -f "$digest_file" && "$(< "$digest_file")" == "$checksum" ]] || fail 'runc 摘要发布失败；已有缓存未修改'
    fi
fi
if [[ -e "$binary_file" ]]; then
    printf '%s  %s\n' "$checksum" "$binary_file" | sha256sum -c - >/dev/null 2>&1 || fail 'runc 缓存二进制校验失败'
fi
if [[ -e bin/runc ]]; then
    printf '%s  bin/runc\n' "$checksum" | sha256sum -c - >/dev/null 2>&1 || fail '已有 runc 校验失败；文件未修改'
    exit 0
fi
mkdir -p bin
if [[ ! -e "$binary_file" ]]; then
    # 摘要与二进制不能共用已发布的 inode。
    rm -f -- "$temporary"
    temporary=$(mktemp "$cache/.tmp.XXXXXX")
    printf '[runc] 准备 %s（%s）\n' "$version" "$arch"
    download --output "$temporary" \
        "${GITHUB_RELEASE_PROXY_PREFIX-}https://github.com/opencontainers/runc/releases/download/$version/runc.$arch" || fail 'runc 下载失败'
    printf '%s  %s\n' "$checksum" "$temporary" | sha256sum -c - >/dev/null 2>&1 || fail 'runc 校验失败'
    chmod 700 "$temporary"
    if ! ln "$temporary" "$binary_file" 2>/dev/null; then
        [[ ! -L "$binary_file" && -f "$binary_file" ]] || fail 'runc 缓存发布失败；已有缓存未修改'
        printf '%s  %s\n' "$checksum" "$binary_file" | sha256sum -c - >/dev/null 2>&1 || fail 'runc 缓存发布冲突'
    fi
fi
# 单独复制后发布，修改 bin/runc 不会破坏缓存。
rm -f -- "$temporary"
temporary=$(mktemp "bin/.tmp.XXXXXX")
cp "$binary_file" "$temporary"
chmod 700 "$temporary"
ln "$temporary" bin/runc 2>/dev/null || fail 'runc 发布失败；已有目标未修改'

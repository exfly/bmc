#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d)
work=$(cd "$work" && pwd -P)
export BMC_RUNC_CACHE_DIR="$work/cache"
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/repo/scripts" "$work/repo/tools/runc" "$work/bin"
cp "$root/scripts/download-runc.sh" "$work/repo/scripts/"
cp -R "$root/scripts/runc-metadata" "$work/repo/scripts/"
mkdir -p "$work/repo/pkg/errors"
cp "$root/go.mod" "$root/go.sum" "$work/repo/"
cp "$root/pkg/errors/errors.go" "$work/repo/pkg/errors/"
export TEST_GO="$(command -v go)"
cat > "$work/bin/go" <<'SH'
#!/bin/bash
[[ "$1" == run && "$2" == ./scripts/runc-metadata ]] || exit 99
exec "$TEST_GO" "$@"
SH
cat > "$work/bin/jq" <<'SH'
#!/bin/bash
printf '下载流程不应依赖 jq\n' >&2
exit 99
SH
export PATH="$work/bin:$PATH" RECORD="$work/record" TEST_REPO="$work/repo"
unset GITHUB_RELEASE_PROXY_PREFIX GITHUB_TOKEN
cat > "$work/bin/curl" <<'SH'
#!/bin/bash
set -eu
url=${!#}
output= previous=
for argument in "$@"; do
    if [[ "$previous" == --output ]]; then output=$argument; fi
    previous=$argument
done
printf '%s\n' "$url" >> "$RECORD.urls"
if [[ "${CHECK_NETWORK:-0}" == 1 ]]; then
    printf '%s\n' "$@" >> "$RECORD.args"
    if [[ "${HTTP_FAIL:-0}" == 1 ]]; then
        printf 'curl: (22) The requested URL returned error: 503\n' >&2
        printf 'request: %s token: %s\n' "$url" "${GITHUB_TOKEN-}" >&2
        for variable in HTTPS_PROXY HTTP_PROXY ALL_PROXY https_proxy http_proxy all_proxy FTP_PROXY ftp_proxy; do
            printf 'curl: (5) Could not resolve proxy: %s\n' "${!variable-}" >&2
        done
        printf 'curl: (5) Could not resolve proxy: socks5h://other-user:other-secret@broken-proxy\n' >&2
        exit 22
    fi
fi
if [[ "$url" == https://api.github.com/* || "$url" == "${GITHUB_RELEASE_PROXY_PREFIX-}https://api.github.com/"* ]]; then
    [[ "${API_FAIL:-0}" == 0 ]] || exit 22
    if [[ -n "$output" ]]; then exec > "$output"; fi
    if [[ "${API_RETRY_PARTIAL:-0}" == 1 ]]; then
        printf '{"tag_name":"v1.6'
        printf 'curl: (18) end of response with bytes missing\n' >&2
        # curl 重试文件输出时回到开头并截断，stdout 则保留部分响应。
        if [[ -n "$output" ]]; then exec > "$output"; fi
        printf 'retried\n' > "$RECORD.retry"
    fi
    printf '{"tag_name":"%s","assets":[{"name":"runc.amd64","digest":"%s"},{"name":"runc.arm64","digest":"%s"}]}' "${API_TAG:-v1.6.1}" "${DIGEST:-sha256:$HASH}" "${DIGEST:-sha256:$HASH}"
else
    [[ "${DOWNLOAD_FAIL:-0}" == 0 ]] || exit 23
    while [[ "$1" != --output ]]; do shift; done
    printf '%s' "${CONTENT:-runtime}" > "$2"
    if [[ "${RACE:-0}" == 1 ]]; then printf 'existing' > "$TEST_REPO/bin/runc"; fi
fi
SH
chmod +x "$work/bin/"*
printf 'module fixture/tools/runc\n\ngo 1.26.0\n\nrequire github.com/opencontainers/runc v1.6.1\n\ntool github.com/opencontainers/runc\n' > "$work/repo/tools/runc/go.mod"
export HASH
HASH=$(printf runtime | shasum -a 256); HASH=${HASH%% *}
for arch in amd64 arm64; do
    rm -rf "$work/repo/bin"
    GITHUB_RELEASE_PROXY_PREFIX=https://mirror/ bash "$work/repo/scripts/download-runc.sh" "$arch"
    [[ "$(< "$work/repo/bin/runc")" == runtime && -x "$work/repo/bin/runc" ]]
    grep -Fxq 'https://mirror/https://api.github.com/repos/opencontainers/runc/releases/tags/v1.6.1' "$RECORD.urls"
    grep -Fxq "https://mirror/https://github.com/opencontainers/runc/releases/download/v1.6.1/runc.$arch" "$RECORD.urls"
    rm -f "$RECORD.urls"
    # 同一代理来源的暖缓存，无论目标是否存在都不应联网。
    for target in existing missing; do
        if [[ "$target" == missing ]]; then rm "$work/repo/bin/runc"; fi
        GITHUB_RELEASE_PROXY_PREFIX=https://mirror/ API_FAIL=1 DOWNLOAD_FAIL=1 bash "$work/repo/scripts/download-runc.sh" "$arch"
        [[ ! -e "$RECORD.urls" && "$(< "$work/repo/bin/runc")" == runtime && -x "$work/repo/bin/runc" ]]
    done
    # 默认国内代理不能复用自定义来源的摘要，但可检查已有目标。
    bash "$work/repo/scripts/download-runc.sh" "$arch"
    grep -Fxq 'https://gh-proxy.org/https://api.github.com/repos/opencontainers/runc/releases/tags/v1.6.1' "$RECORD.urls"
    if grep -q releases/download "$RECORD.urls"; then exit 1; fi
    rm -f "$work/repo/bin/runc" "$RECORD.urls"
    bash "$work/repo/scripts/download-runc.sh" "$arch"
    grep -Fxq "https://gh-proxy.org/https://github.com/opencontainers/runc/releases/download/v1.6.1/runc.$arch" "$RECORD.urls"
    rm -f "$RECORD.urls"
    GITHUB_RELEASE_PROXY_PREFIX=https://gh-proxy.org/ API_FAIL=1 DOWNLOAD_FAIL=1 bash "$work/repo/scripts/download-runc.sh" "$arch"
    [[ ! -e "$RECORD.urls" ]]
    # 显式空前缀使用独立直连缓存，不得混用默认代理缓存。
    GITHUB_RELEASE_PROXY_PREFIX= bash "$work/repo/scripts/download-runc.sh" "$arch"
    grep -Fxq 'https://api.github.com/repos/opencontainers/runc/releases/tags/v1.6.1' "$RECORD.urls"
    if grep -q releases/download "$RECORD.urls"; then exit 1; fi
    rm -f "$work/repo/bin/runc" "$RECORD.urls"
    GITHUB_RELEASE_PROXY_PREFIX= bash "$work/repo/scripts/download-runc.sh" "$arch"
    grep -Fxq "https://github.com/opencontainers/runc/releases/download/v1.6.1/runc.$arch" "$RECORD.urls"
    rm -f "$work/repo/bin/runc" "$RECORD.urls"
    GITHUB_RELEASE_PROXY_PREFIX= API_FAIL=1 DOWNLOAD_FAIL=1 bash "$work/repo/scripts/download-runc.sh" "$arch"
    [[ ! -e "$RECORD.urls" && "$(< "$work/repo/bin/runc")" == runtime && -x "$work/repo/bin/runc" ]]
done
# HTTP 错误必须保留原因、隐藏凭据，并在失败后清理且不发布运行时。
for stage in metadata binary; do
    rm -rf "$BMC_RUNC_CACHE_DIR" "$work/repo/bin"
    rm -f "$RECORD.args"
    if [[ "$stage" == binary ]]; then
        CHECK_NETWORK=1 GITHUB_RELEASE_PROXY_PREFIX=https://user:proxy-secret@mirror/ bash "$work/repo/scripts/download-runc.sh" amd64
        rm "$work/repo/bin/runc" "$BMC_RUNC_CACHE_DIR/"*.runc "$RECORD.args"
    fi
    if CHECK_NETWORK=1 HTTP_FAIL=1 GITHUB_TOKEN=token-secret GITHUB_RELEASE_PROXY_PREFIX=https://user:proxy-secret@mirror/ \
        HTTPS_PROXY=https://upper-user:upper-secret@proxy HTTP_PROXY=http://http-user:http-secret@proxy \
        ALL_PROXY=socks5://all-user:all-secret@proxy https_proxy=https://lower-user:lower-secret@proxy \
        http_proxy=http://plain-user:plain-secret@proxy all_proxy=socks5h://socks-user:socks-secret@proxy \
        FTP_PROXY=ftp://ftp-user:ftp-secret@proxy ftp_proxy=ftp://lowerftp-user:lowerftp-secret@proxy \
        bash "$work/repo/scripts/download-runc.sh" amd64 > "$work/http.log" 2>&1; then exit 1; fi
    grep -Fq 'curl: (22) The requested URL returned error: 503' "$work/http.log"
    grep -Fq 'curl: (5) Could not resolve proxy:' "$work/http.log"
    if grep -Eq 'secret|user:' "$work/http.log"; then
        printf 'curl 错误泄露了代理凭据\n' >&2; exit 1
    fi
    [[ ! -e "$work/repo/bin/runc" ]]
    [[ -z "$(find "$BMC_RUNC_CACHE_DIR" -name '.tmp.*' -print)" ]]
    for option in '--retry 3' '--retry-delay 2' '--retry-max-time 300' '--connect-timeout 10' '--max-time 120'; do
        # 参数逐行记录，检查选项和值相邻。
        awk -v option="$option" 'previous " " $0 == option { found=1 } { previous=$0 } END { exit !found }' "$RECORD.args"
    done
    grep -Fxq -- --retry-all-errors "$RECORD.args"
    if grep -Eqi 'authorization|token-secret' "$RECORD.args"; then exit 1; fi
done
# metadata 首次部分响应失败，curl 重试成功后只能解析完整的一份 JSON。
rm -rf "$BMC_RUNC_CACHE_DIR" "$work/repo/bin"
if ! API_RETRY_PARTIAL=1 bash "$work/repo/scripts/download-runc.sh" amd64 > "$work/retry.log" 2>&1; then
    printf 'metadata 部分响应重试后未能恢复\n' >&2; exit 1
fi
[[ "$(< "$RECORD.retry")" == retried && "$(< "$work/repo/bin/runc")" == runtime ]]
grep -Fq 'curl: (18) end of response with bytes missing' "$work/retry.log"
[[ -z "$(find "$BMC_RUNC_CACHE_DIR" -name '.tmp.*' -print)" ]]
rm -rf "$BMC_RUNC_CACHE_DIR"
# 工具模块升级后，摘要查询和二进制下载必须使用同一新版本。
rm -f "$work/repo/bin/runc" "$RECORD.urls"
printf 'module fixture\nrequire github.com/opencontainers/runc v1.6.2\n' > "$work/repo/tools/runc/go.mod"
API_TAG=v1.6.2 bash "$work/repo/scripts/download-runc.sh" amd64
grep -Fxq 'https://gh-proxy.org/https://api.github.com/repos/opencontainers/runc/releases/tags/v1.6.2' "$RECORD.urls"
grep -Fxq 'https://gh-proxy.org/https://github.com/opencontainers/runc/releases/download/v1.6.2/runc.amd64' "$RECORD.urls"
printf 'module fixture\nrequire github.com/opencontainers/runc v1.6.1\n' > "$work/repo/tools/runc/go.mod"
# 验证失败不能覆盖已有运行时，也不能留下临时文件。
printf existing > "$work/repo/bin/runc"
if bash "$work/repo/scripts/download-runc.sh" amd64; then exit 1; fi
[[ "$(< "$work/repo/bin/runc")" == existing ]]
rm "$work/repo/bin/runc"
for failure in 'DIGEST=sha256:bad' 'DIGEST=null' 'API_FAIL=1' 'DOWNLOAD_FAIL=1' 'CONTENT=corrupt' 'API_TAG=v9.9.9'; do
    rm -rf "$BMC_RUNC_CACHE_DIR"
    if env "$failure" bash "$work/repo/scripts/download-runc.sh" amd64; then exit 1; fi
    [[ -z "$(ls -A "$work/repo/bin")" ]]
    [[ -z "$(find "$BMC_RUNC_CACHE_DIR" -name '.tmp.*' -print)" ]]
done
rm -rf "$BMC_RUNC_CACHE_DIR"
if RACE=1 bash "$work/repo/scripts/download-runc.sh" amd64; then exit 1; fi
[[ "$(< "$work/repo/bin/runc")" == existing ]]
rm "$work/repo/bin/runc"
if bash "$work/repo/scripts/download-runc.sh" ppc64le; then exit 1; fi
printf 'module fixture\nrequire github.com/opencontainers/runc latest\n' > "$work/repo/tools/runc/go.mod"
if bash "$work/repo/scripts/download-runc.sh" amd64; then exit 1; fi
printf '%s\n' 'runc 下载测试通过'

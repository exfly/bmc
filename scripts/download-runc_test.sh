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
unset GITHUB_RELEASE_PROXY_PREFIX
cat > "$work/bin/curl" <<'SH'
#!/bin/bash
set -eu
url=${!#}
printf '%s\n' "$url" >> "$RECORD.urls"
if [[ "$url" == https://api.github.com/* || "$url" == "${GITHUB_RELEASE_PROXY_PREFIX-}https://api.github.com/"* ]]; then
    [[ "${API_FAIL:-0}" == 0 ]] || exit 22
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
    bash "$work/repo/scripts/download-runc.sh" "$arch"
    grep -Fxq 'https://api.github.com/repos/opencontainers/runc/releases/tags/v1.6.1' "$RECORD.urls"
    if grep -q releases/download "$RECORD.urls"; then exit 1; fi
    for prefix in unset ''; do
        rm -f "$work/repo/bin/runc" "$RECORD.urls"
        if [[ "$prefix" == unset ]]; then
            bash "$work/repo/scripts/download-runc.sh" "$arch"
        else
            GITHUB_RELEASE_PROXY_PREFIX= API_FAIL=1 DOWNLOAD_FAIL=1 bash "$work/repo/scripts/download-runc.sh" "$arch"
        fi
        if [[ "$prefix" == unset ]]; then
            if grep -q api.github.com "$RECORD.urls"; then exit 1; fi
            grep -Fxq "https://github.com/opencontainers/runc/releases/download/v1.6.1/runc.$arch" "$RECORD.urls"
        else
            [[ ! -e "$RECORD.urls" ]]
        fi
        [[ "$(< "$work/repo/bin/runc")" == runtime && -x "$work/repo/bin/runc" ]]
    done
done
# 工具模块升级后，摘要查询和二进制下载必须使用同一新版本。
rm -f "$work/repo/bin/runc" "$RECORD.urls"
printf 'module fixture\nrequire github.com/opencontainers/runc v1.6.2\n' > "$work/repo/tools/runc/go.mod"
API_TAG=v1.6.2 bash "$work/repo/scripts/download-runc.sh" amd64
grep -Fxq 'https://api.github.com/repos/opencontainers/runc/releases/tags/v1.6.2' "$RECORD.urls"
grep -Fxq 'https://github.com/opencontainers/runc/releases/download/v1.6.2/runc.amd64' "$RECORD.urls"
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

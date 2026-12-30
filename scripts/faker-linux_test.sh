#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-faker-linux-test.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
repo="$work/repo with spaces"
mkdir -p "$repo/scripts" "$work/tools" "$work/elsewhere" "$work/record"
[[ -x "$root/scripts/faker-linux.sh" ]] || { printf '启动脚本不存在或不可执行\n' >&2; exit 1; }
cp "$root/scripts/faker-linux.sh" "$repo/scripts/"
printf 'module fixture\n\ngo 1.25.0\n' > "$repo/go.mod"
cp "$root/scripts/download-runc.sh" "$repo/scripts/"
cp -R "$root/scripts/runc-metadata" "$repo/scripts/"
(cd "$root" && go build -o "$work/runc-metadata" ./scripts/runc-metadata)
export TEST_METADATA="$work/runc-metadata"
mkdir -p "$repo/tools/runc"
printf 'module fixture/tools/runc\n\ngo 1.26.0\n\nrequire github.com/opencontainers/runc v1.6.1\n' > "$repo/tools/runc/go.mod"
export TEST_RECORD="$work/record" PATH="$work/tools:$PATH"
export TEST_SHA256SUM=$(command -v sha256sum)
export BMC_RUNC_CACHE_DIR="$work/runc-cache" TMPDIR="$work"
unset DOCKER_REGISTRY GITHUB_RELEASE_PROXY_PREFIX GOSUMDB GOPROXY GOPATH GOMODCACHE GOCACHE
cat > "$work/tools/docker" <<'STUB'
#!/bin/bash
set -euo pipefail
printf '%s\0' "$@" > "$TEST_RECORD/docker"
[[ "${TEST_DOCKER_STATUS:-0}" == 0 ]] || exit "$TEST_DOCKER_STATUS"
shift
while [[ "$1" != "${DOCKER_REGISTRY:-docker.1ms.run}/library/golang:1.25.0" ]]; do
    case "$1" in
        --mount) source=${2#type=bind,src=}; source=${source%,dst=/src}; shift 2 ;;
        -e) export "$2"; shift 2 ;;
        --user|-w|-v) shift 2 ;;
        --rm|-it|--privileged) shift ;;
        *) printf '未预期的 docker 参数：%s\n' "$1" >&2; exit 1 ;;
    esac
done
shift
cd "$source"
exec "$@"
STUB
cat > "$work/tools/bash" <<'STUB'
#!/bin/bash
if [[ "$#" != 0 ]]; then exec /bin/bash "$@"; fi
[[ -x bin/runc ]] || { printf '默认 shell 启动前缺少 runc\n' >&2; exit 1; }
printf 'shell\n' > "$TEST_RECORD/command"
STUB
cat > "$work/tools/go" <<'STUB'
#!/bin/bash
if [[ "$1" == run && "$2" == ./scripts/runc-metadata ]]; then
    shift 2
    exec "$TEST_METADATA" "$@"
fi
if [[ "$*" == 'env GOARCH' ]]; then
    printf '%s\n' "${TEST_ARCH:-amd64}"
else
    [[ -x bin/runc && "${CGO_ENABLED:-}" == 0 ]] || { printf '构建前缺少 runc 或 CGO_ENABLED=0\n' >&2; exit 1; }
    printf '%s\0' "$@" > "$TEST_RECORD/command"
fi
STUB
cat > "$work/tools/curl" <<'STUB'
#!/bin/bash
url=${!#}
if [[ "$url" == https://api.github.com/* || "$url" == "${GITHUB_RELEASE_PROXY_PREFIX-}https://api.github.com/"* ]]; then
    printf '%s\n' "$url" > "$TEST_RECORD/api-url"
    while [[ "$1" != --output ]]; do shift; done
    exec > "$2"
    printf '{"tag_name":"v1.6.1","assets":[{"name":"runc.amd64","digest":"sha256:6365b6142b042ad76e8bee7e9d2e55713f6ff67e7a764590257fc70b1a63fac8"},{"name":"runc.arm64","digest":"sha256:ee5749fa3e7478e8579c4c74db8d83f1a3636ce89f9527a83b573b468ab6eca5"}]}'
    exit
fi
printf '%s\n' "$@" > "$TEST_RECORD/curl"
while [[ "$1" != --output ]]; do shift; done
printf '%s' "${TEST_DOWNLOAD_CONTENT:-${TEST_ARCH:-amd64}}" > "$2"
if [[ "${TEST_CREATE_RUNC_DURING_DOWNLOAD:-0}" == 1 ]]; then
    printf '%s' 并发创建 > bin/runc
fi
exit "${TEST_CURL_STATUS:-0}"
STUB
cat > "$work/tools/sha256sum" <<'STUB'
#!/bin/bash
[[ "$#" != 0 ]] || exec "$TEST_SHA256SUM"
[[ "$*" == '-c -' ]] || exit 1
read -r checksum file
printf '%s %s\n' "$checksum" "$file" >> "$TEST_RECORD/checksum"
case "$(< "$file")" in
    amd64) expected=6365b6142b042ad76e8bee7e9d2e55713f6ff67e7a764590257fc70b1a63fac8 ;;
    arm64) expected=ee5749fa3e7478e8579c4c74db8d83f1a3636ce89f9527a83b573b468ab6eca5 ;;
    *) exit 1 ;;
esac
[[ "$checksum" == "$expected" ]]
STUB
cat > "$work/tools/probe" <<'STUB'
#!/bin/bash
[[ -x bin/runc && "${CGO_ENABLED:-}" == 0 ]] || exit 1
printf '%s\0' "$@" > "$TEST_RECORD/command"
exit "${TEST_COMMAND_STATUS:-0}"
STUB
cat > "$work/tools/apt-get" <<'STUB'
#!/bin/bash
printf '%s\n' "$*" > "$TEST_RECORD/apt-get"
exit 99
STUB
chmod +x "$work/tools/"*
# 下载只使用镜像已有工具，不提供 jq 和包管理器。
for tool in dirname awk mkdir mktemp rm chmod ln stat cp; do
    ln -s "$(command -v "$tool")" "$work/tools/$tool"
done
cd "$work/elsewhere"
expected=(run --rm -it --privileged --user 0:0
    --mount "type=bind,src=$repo,dst=/src" -w /src
    -v bmc-linux-bin:/src/bin
    -v bmc-go-cache:/tmp/gocache
    -e GOSUMDB=sum.golang.google.cn -e GOPROXY=https://goproxy.cn,direct
    -e GOPATH=/tmp/gocache/go-mod -e GOMODCACHE=/tmp/gocache/go-mod
    -e GOCACHE=/tmp/gocache/go-cache -e CGO_ENABLED=0)

run() {
    local expected_status=$1 status=0
    shift
    rm -rf "$BMC_RUNC_CACHE_DIR"
    rm -f "$TEST_RECORD/command" "$TEST_RECORD/curl" "$TEST_RECORD/checksum"
    PATH="$work/tools" "$repo/scripts/faker-linux.sh" "$@" > "$work/output" 2>&1 || status=$?
    [[ ! -e "$TEST_RECORD/apt-get" ]]
    if [[ "$status" != "$expected_status" ]]; then
        printf '退出码未保留：预期 %s，实际 %s\n' "$expected_status" "$status" >&2
        /bin/cat "$work/output" >&2
        exit 1
    fi
}

for arch in amd64 arm64; do
    rm -rf "$repo/bin"
    TEST_ARCH=$arch run 0
    [[ "$(< "$TEST_RECORD/command")" == shell && "$(< "$repo/bin/runc")" == "$arch" ]]
    curl_args=()
    while IFS= read -r arg; do curl_args+=("$arg"); done < "$TEST_RECORD/curl"
    [[ "${curl_args[*]:0:14}" == '--http1.1 --retry 3 --retry-all-errors --retry-delay 2 --retry-max-time 300 --connect-timeout 10 --max-time 120 -fsSL --output' ]]
    grep -Fxq "https://gh-proxy.org/https://api.github.com/repos/opencontainers/runc/releases/tags/v1.6.1" "$TEST_RECORD/api-url"
    grep -Fxq "https://gh-proxy.org/https://github.com/opencontainers/runc/releases/download/v1.6.1/runc.$arch" "$TEST_RECORD/curl"
    docker_args=()
    while IFS= read -r -d '' arg; do docker_args+=("$arg"); done < "$TEST_RECORD/docker"
    prefix=("${expected[@]}" -e GITHUB_RELEASE_PROXY_PREFIX=https://gh-proxy.org/ "${DOCKER_REGISTRY:-docker.1ms.run}/library/golang:1.25.0")
    printf '%s\0' "${prefix[@]}" > "$work/expected"
    printf '%s\0' "${docker_args[@]:0:${#prefix[@]}}" > "$work/actual"
    cmp "$work/expected" "$work/actual"
    TEST_ARCH=$arch run 0 go build ./cmd/bmc
    [[ ! -e "$TEST_RECORD/curl" ]]
    printf '%s\0' build ./cmd/bmc > "$work/expected"
    cmp "$work/expected" "$TEST_RECORD/command"
done

for prefix in '' https://mirror.example/; do
    rm -f "$repo/bin/runc"
    GITHUB_RELEASE_PROXY_PREFIX=$prefix run 0 probe '参数 带空格' ''
    grep -Fxq "${prefix}https://api.github.com/repos/opencontainers/runc/releases/tags/v1.6.1" "$TEST_RECORD/api-url"
    grep -Fxq "${prefix}https://github.com/opencontainers/runc/releases/download/v1.6.1/runc.amd64" "$TEST_RECORD/curl"
    printf '%s\0' '参数 带空格' '' > "$work/expected"
    cmp "$work/expected" "$TEST_RECORD/command"
done
for value in custom ''; do
    GOSUMDB=$value GOPROXY=$value GOPATH=$value GOMODCACHE=$value GOCACHE=$value run 0 probe
    tr '\0' '\n' < "$TEST_RECORD/docker" > "$work/docker-env"
    for variable in GOSUMDB GOPROXY GOPATH GOMODCACHE GOCACHE; do
        grep -Fxq "$variable=$value" "$work/docker-env"
    done
done
TEST_COMMAND_STATUS=37 run 37 probe
TEST_DOCKER_STATUS=38 run 38 probe
[[ ! -e "$TEST_RECORD/command" ]]

rm -f "$repo/bin/runc"
printf '保留\n' > "$repo/bin/keep"
TEST_ARCH=ppc64le run 1 probe
[[ ! -e "$TEST_RECORD/command" && ! -e "$TEST_RECORD/curl" && ! -e "$repo/bin/runc" ]]
grep -q '不支持.*ppc64le' "$work/output"

for failure in download checksum; do
    if [[ "$failure" == download ]]; then
        TEST_CURL_STATUS=22 run 1 probe
        grep -q '下载.*失败' "$work/output"
    else
        TEST_DOWNLOAD_CONTENT=损坏 run 1 probe
        grep -q '校验.*失败' "$work/output"
    fi
    [[ ! -e "$TEST_RECORD/command" && ! -e "$repo/bin/runc" && "$(< "$repo/bin/keep")" == 保留 ]]
    shopt -s nullglob dotglob
    remaining=("$repo/bin/"*)
    [[ "${#remaining[@]}" == 1 && "${remaining[0]}" == "$repo/bin/keep" ]]
done

TEST_CREATE_RUNC_DURING_DOWNLOAD=1 run 1 probe
[[ ! -e "$TEST_RECORD/command" && "$(< "$repo/bin/runc")" == 并发创建 ]]
remaining=("$repo/bin/"*)
[[ "${#remaining[@]}" == 2 && -e "$repo/bin/keep" ]]
grep -q '发布.*失败' "$work/output"

for content in 损坏 arm64; do
    printf '%s' "$content" > "$repo/bin/runc"
    run 1 probe
    [[ ! -e "$TEST_RECORD/command" && ! -e "$TEST_RECORD/curl" && "$(< "$repo/bin/runc")" == "$content" ]]
    grep -q '校验.*失败' "$work/output"
done
# 只检查镜像参数，不执行下载夹具。
for registry in '<unset>' '' docker.1ms.run/ registry.example:5000 registry.example:5000/// docker.io docker.io///; do
    expected=${registry:-docker.1ms.run}
    if [[ "$registry" == '<unset>' ]]; then expected=docker.1ms.run; fi
    while [[ "$expected" == */ ]]; do expected=${expected%/}; done
    if [[ "$registry" == '<unset>' ]]; then
        (unset DOCKER_REGISTRY; TEST_DOCKER_STATUS=38 run 38 probe)
    else
        DOCKER_REGISTRY=$registry TEST_DOCKER_STATUS=38 run 38 probe
    fi
    tr '\0' '\n' < "$TEST_RECORD/docker" > "$work/docker-registry"
    grep -Fxq "$expected/library/golang:1.25.0" "$work/docker-registry"
done
printf '%s\n' 'faker-linux 测试通过'

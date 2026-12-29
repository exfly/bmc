#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
caller=$PWD
work=
container=
child=
linux_test=
cleanup() {
    status=$?
    trap - EXIT
    trap '' INT TERM
    if [[ -n "$container" ]]; then docker rm -f "$container" >/dev/null 2>&1 || true; fi
    if [[ -n "$child" ]]; then
        if [[ -n "$linux_test" ]]; then
            printf '%s\n' '[integration] 正在等待测试正常结束并完成清理（go test 超时为 600s）' >&2
        else
            kill -TERM -- "-$child" 2>/dev/null || true
        fi
        wait "$child" 2>/dev/null || true
    fi
    if [[ -n "$work" ]]; then rm -rf -- "$work"; fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'status=$?; printf "[integration] 失败（退出码 %s，第 %s 行）\n" "$status" "$LINENO" >&2; exit "$status"' ERR

fail() { printf '[integration] %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || fail "缺少依赖：$1"; }
run() {
    # 独立进程组隔开终端中断，准备命令仍可按组终止。
    set -m
    "$@" <&0 &
    child=$!
    set +m
    wait "$child"
    child=
}
absolute_file() {
    local file=$1
    [[ "$file" == /* ]] || file="$caller/$file"
    [[ -f "$file" && -r "$file" && -s "$file" ]] || fail "文件不存在、为空或不可读：$file"
    printf '%s/%s\n' "$(cd "$(dirname "$file")" && pwd -P)" "${file##*/}"
}
need uname
os=$(uname -s)
case "$os" in
    Linux)
        need id
        [[ "$(id -u)" == 0 ]] || fail 'Linux 集成测试必须以 root 运行'
        need bash
        need go
        ;;
    Darwin)
        [[ -z "${BMC_BIN:-}" ]] || fail 'Darwin 不接受宿主 BMC_BIN，请使用容器内的 Linux 二进制'
        ;;
    *) fail "不支持的平台：$os" ;;
esac

need mktemp
need rm
work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-integration.XXXXXX")
if [[ "$os" == Darwin || -z "${IMAGE_TAR:-}" ]]; then
    need docker
    printf '%s\n' '[integration] 检查 Docker'
    run docker info >/dev/null
fi
distro_images=
if [[ -n "${IMAGE_TAR:-}" ]]; then
    IMAGE_TAR=$(absolute_file "$IMAGE_TAR")
else
    DOCKER_REGISTRY=${DOCKER_REGISTRY:-docker.1ms.run}
    image="${DOCKER_REGISTRY}/library/alpine:3.20.3"
    printf '%s\n' '[integration] 准备 alpine:3.20.3 镜像'
    run docker pull "$image"
    run docker save -o "$work/image.tar" "$image"
    IMAGE_TAR=$(absolute_file "$work/image.tar")
    distro_images="$work/images"
    mkdir -p "$distro_images"
    for tag in rockylinux:9 rockylinux:10 debian:13 alpine:edge ubuntu:26.04; do
        image="${DOCKER_REGISTRY}/library/$tag"
        printf '[integration] 准备 %s 镜像\n' "$tag"
        run docker pull "$image"
        run docker save -o "$distro_images/${tag/:/-}.tar" "$image"
        absolute_file "$distro_images/${tag/:/-}.tar" >/dev/null
    done
fi
if [[ -n "${BMC_BIN:-}" ]]; then
    BMC_BIN=$(absolute_file "$BMC_BIN")
    [[ -x "$BMC_BIN" ]] || fail "BMC_BIN 不可执行：$BMC_BIN"
fi

GITHUB_RELEASE_PROXY_PREFIX=${GITHUB_RELEASE_PROXY_PREFIX-https://gh-proxy.org/}
executor=(bash -s -- "$root" "$IMAGE_TAR" "${BMC_BIN:-}" "$work" "$GITHUB_RELEASE_PROXY_PREFIX" "$distro_images")
if [[ "$os" == Darwin ]]; then
    container="bmc-integration-${work##*/}"
    executor=(docker run --rm -i --name "$container" --privileged --user 0:0
        --mount "type=bind,src=$root,dst=/src,readonly"
        --mount "type=bind,src=$IMAGE_TAR,dst=/image.tar,readonly")
    if [[ -n "$distro_images" ]]; then
        executor+=(--mount "type=bind,src=$distro_images,dst=/images,readonly")
    fi
    go_version=$(awk '$1 == "go" { print $2 }' "$root/go.mod")
    [[ "$go_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'go.mod 的 Go 版本必须是完整版本号'
    executor+=(-v bmc-go-cache:/tmp/gocache
        "golang:$go_version" bash -s -- /src /image.tar '' /tmp "$GITHUB_RELEASE_PROXY_PREFIX" "${distro_images:+/images}")
fi
printf '%s\n' '[integration] 在 Linux root 环境编译并运行集成测试'
# BMC/runc 会创建独立会话，Linux 中断时需等原测试完成清理。
[[ "$os" != Linux ]] || linux_test=1
run "${executor[@]}" <<'BASH'
set -euo pipefail
for tool in id go cp mkdir rm; do
    command -v "$tool" >/dev/null 2>&1 || { printf '[integration] 缺少依赖：%s\n' "$tool" >&2; exit 1; }
done
[[ "$(id -u)" == 0 ]] || { printf '[integration] 集成测试必须以 root 运行\n' >&2; exit 1; }
export CGO_ENABLED=0 GOOS=linux
if [[ "${GITHUB_ACTIONS:-}" != true ]]; then
    export GOSUMDB=sum.golang.google.cn
    export GOPROXY=https://goproxy.cn,direct
    export GOPATH=/tmp/gocache/go-mod
    export GOMODCACHE=/tmp/gocache/go-mod
    export GOCACHE=/tmp/gocache/go-cache
fi

export IMAGE_TAR=$2 BMC_BIN=$3 BMC_DISTRO_IMAGES=$6
GITHUB_RELEASE_PROXY_PREFIX=$5
mkdir -p "$4/source"
cp -R "$1/." "$4/source/"
cd "$4/source"
if [[ -z "$BMC_BIN" ]]; then
    for tool in curl sha256sum; do
        command -v "$tool" >/dev/null 2>&1 || { printf '[integration] 缺少依赖：%s\n' "$tool" >&2; exit 1; }
    done
    arch=$(go env GOARCH)
    case "$arch" in
        amd64) checksum=6365b6142b042ad76e8bee7e9d2e55713f6ff67e7a764590257fc70b1a63fac8 ;;
        arm64) checksum=ee5749fa3e7478e8579c4c74db8d83f1a3636ce89f9527a83b573b468ab6eca5 ;;
        *) printf '[integration] 不支持的 runc 架构：%s\n' "$arch" >&2; exit 1 ;;
    esac
    printf '%s\n' '[integration] 准备并检查真实 runc v1.6.1'
    rm -rf bin
    mkdir bin
    curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 -fsSL --output bin/runc \
        "${GITHUB_RELEASE_PROXY_PREFIX}https://github.com/opencontainers/runc/releases/download/v1.6.1/runc.$arch"
    printf '%s  bin/runc\n' "$checksum" | sha256sum -c -
    BMC_BIN="$4/bmc"
    go build -o "$BMC_BIN" cmd/bmc/main.go
fi
go test -tags=integration -v -count=1 -timeout=600s ./integration
BASH

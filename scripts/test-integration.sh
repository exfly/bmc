#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
caller=$PWD
docker_registry=${DOCKER_REGISTRY:-docker.1ms.run}
while [[ "$docker_registry" == */ ]]; do docker_registry=${docker_registry%/}; done
work=
container=
child=
linux_test=
archive_temporary=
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
    if [[ -n "$archive_temporary" ]]; then rm -f -- "$archive_temporary"; fi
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
# 缓存只接受当前用户不可被他人修改的普通文件和目录。
secure_path() {
    local path=/ component mode target=$1
    [[ "$target" == /* ]] || target="$caller/$target"
    local components
    IFS=/ read -r -a components <<< "$target"
    for component in "${components[@]}"; do
        [[ -n "$component" && "$component" != . ]] || continue
        [[ "$component" != .. ]] || fail '镜像缓存路径不能包含 ..'
        path="${path%/}/$component"
        [[ ! -L "$path" ]] || fail "镜像缓存不能包含符号链接：$path"
    done
    [[ -O "$target" ]] || fail "镜像缓存必须归当前用户所有：$target"
    mode=$(stat -c %a "$target" 2>/dev/null || stat -f %Lp "$target")
    (( (8#$mode & 0022) == 0 )) || fail "镜像缓存不能允许其他用户写入：$target"
}
archive_image() {
    local image=$1 destination=$2 identity key file checksum actual temporary
    if ! identity=$(docker image inspect --format '{{.Id}} {{.Architecture}} {{.Os}}' "$image" 2>/dev/null); then
        run docker pull "$image"
        identity=$(docker image inspect --format '{{.Id}} {{.Architecture}} {{.Os}}' "$image")
    fi
    [[ "$identity" =~ ^sha256:[0-9a-f]{64}\ [a-z0-9_]+\ linux$ ]] || fail "镜像身份非法：$image"
    key=$(printf '%s\n' "$image" "$identity" | sha256sum)
    key=${key%% *}
    for file in "$image_cache/$key"-*.tar; do
        [[ -e "$file" || -L "$file" ]] || continue
        [[ -f "$file" ]] || fail "镜像归档必须是普通文件：$file"
        secure_path "$file"
        checksum=${file##*/}; checksum=${checksum#"$key"-}; checksum=${checksum%.tar}
        [[ "$checksum" =~ ^[0-9a-f]{64}$ ]] || fail "镜像归档摘要非法：$file"
        actual=$(sha256sum "$file"); actual=${actual%% *}
        [[ "$actual" == "$checksum" ]] || fail "镜像归档校验失败：$file"
        ln "$file" "$destination" 2>/dev/null || cp "$file" "$destination"
        return
    done
    temporary=$(mktemp "$image_cache/.archive.XXXXXX")
    archive_temporary=$temporary
    run docker save -o "$temporary" "$image"
    [[ -f "$temporary" && ! -L "$temporary" && -s "$temporary" ]] || fail 'Docker 导出的镜像归档非法'
    chmod 600 "$temporary"
    checksum=$(sha256sum "$temporary"); checksum=${checksum%% *}
    file="$image_cache/$key-$checksum.tar"
    if ! ln "$temporary" "$file" 2>/dev/null; then
        [[ -f "$file" ]] || fail '镜像归档发布失败'
        secure_path "$file"
        actual=$(sha256sum "$file"); actual=${actual%% *}
        [[ "$actual" == "$checksum" ]] || fail '镜像归档发布冲突'
    fi
    ln "$file" "$destination" 2>/dev/null || cp "$file" "$destination"
    rm -f -- "$temporary"
    archive_temporary=
}
distro_images=${BMC_DISTRO_IMAGES:-}
if [[ -n "$distro_images" ]]; then
    [[ "$distro_images" == /* ]] || distro_images="$caller/$distro_images"
    [[ -d "$distro_images" ]] || fail "发行版镜像目录不存在：$distro_images"
    for tag in rockylinux:9 rockylinux:10 debian:13 alpine:edge ubuntu:26.04; do
        absolute_file "$distro_images/${tag/:/-}.tar" >/dev/null
    done
fi
if [[ -n "${IMAGE_TAR:-}" ]]; then
    IMAGE_TAR=$(absolute_file "$IMAGE_TAR")
else
    image="${docker_registry}/library/alpine:3.20.3"
    need sha256sum
    image_cache=${BMC_IMAGE_CACHE_DIR-${XDG_CACHE_HOME:-${HOME:?需要 HOME}}/bmc/images}
    [[ -n "$image_cache" ]] || fail 'BMC_IMAGE_CACHE_DIR 不能为空'
    [[ "$image_cache" == /* ]] || image_cache="$caller/$image_cache"
    # 先检查路径，防止 mkdir 沿已有链接写入其他位置。
    path=/
    IFS=/ read -r -a components <<< "$image_cache"
    for component in "${components[@]}"; do
        [[ -n "$component" && "$component" != . ]] || continue
        [[ "$component" != .. ]] || fail '镜像缓存路径不能包含 ..'
        path="${path%/}/$component"
        [[ ! -L "$path" ]] || fail '镜像缓存不能包含符号链接'
    done
    (umask 077; mkdir -p "$image_cache")
    [[ -d "$image_cache" ]] || fail '镜像缓存必须是目录'
    secure_path "$image_cache"
    printf '%s\n' '[integration] 准备 alpine:3.20.3 镜像'
    archive_image "$image" "$work/image.tar"
    IMAGE_TAR=$(absolute_file "$work/image.tar")
    if [[ -z "$distro_images" ]]; then
        distro_images="$work/images"
        mkdir -p "$distro_images"
        for tag in rockylinux:9 rockylinux:10 debian:13 alpine:edge ubuntu:26.04; do
            image="${docker_registry}/library/$tag"
            printf '[integration] 准备 %s 镜像\n' "$tag"
            archive_image "$image" "$distro_images/${tag/:/-}.tar"
        done
    fi
fi
if [[ -n "${BMC_BIN:-}" ]]; then
    BMC_BIN=$(absolute_file "$BMC_BIN")
    [[ -x "$BMC_BIN" ]] || fail "BMC_BIN 不可执行：$BMC_BIN"
fi

GITHUB_RELEASE_PROXY_PREFIX=${GITHUB_RELEASE_PROXY_PREFIX-https://gh-proxy.org/}
executor=(bash -s -- "$root" "$IMAGE_TAR" "${BMC_BIN:-}" "$work" "$GITHUB_RELEASE_PROXY_PREFIX" "$distro_images" "$os")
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
    for variable in GITHUB_ACTIONS GOSUMDB GOPROXY GOPATH GOMODCACHE GOCACHE; do
        if declare -p "$variable" >/dev/null 2>&1; then executor+=(-e "$variable=${!variable}"); fi
    done
    [[ -n "${BMC_RUNC_CACHE_DIR-/tmp/runc-cache}" && "${BMC_RUNC_CACHE_DIR-/tmp/runc-cache}" == /* ]] || fail 'Docker 的 BMC_RUNC_CACHE_DIR 必须是绝对路径'
    executor+=(-v "bmc-runc-cache:${BMC_RUNC_CACHE_DIR-/tmp/runc-cache}"
        -e "BMC_RUNC_CACHE_DIR=${BMC_RUNC_CACHE_DIR-/tmp/runc-cache}"
        -v bmc-go-cache:/tmp/gocache
        "${docker_registry}/library/golang:$go_version" bash -s -- /src /image.tar '' /tmp "$GITHUB_RELEASE_PROXY_PREFIX" "${distro_images:+/images}" "$os")
fi
printf '%s\n' '[integration] 在 Linux root 环境编译并运行集成测试'
# BMC/runc 会创建独立会话，Linux 中断时需等原测试完成清理。
[[ "$os" != Linux ]] || linux_test=1
run "${executor[@]}" <<'BASH'
set -euo pipefail
for tool in id go tar mkdir rm; do
    command -v "$tool" >/dev/null 2>&1 || { printf '[integration] 缺少依赖：%s\n' "$tool" >&2; exit 1; }
done
[[ "$(id -u)" == 0 ]] || { printf '[integration] 集成测试必须以 root 运行\n' >&2; exit 1; }
export CGO_ENABLED=0 GOOS=linux
export GOSUMDB=${GOSUMDB-sum.golang.google.cn}
export GOPROXY=${GOPROXY-https://goproxy.cn,direct}
if [[ "${GITHUB_ACTIONS:-}" != true ]]; then
    export GOPATH=${GOPATH-/tmp/gocache/go-mod}
    export GOMODCACHE=${GOMODCACHE-/tmp/gocache/go-mod}
    export GOCACHE=${GOCACHE-/tmp/gocache/go-cache}
fi

export IMAGE_TAR=$2 BMC_BIN=$3 BMC_DISTRO_IMAGES=$6
GITHUB_RELEASE_PROXY_PREFIX=$5
mkdir -p "$4/source"
tar -C "$1" --exclude='./.git' --exclude='./tmp' \
    --exclude='./example/ansible-docker/artifacts' -cf - . | tar -C "$4/source" -xf -
cd "$4/source"
if [[ -z "$BMC_BIN" ]]; then
    for tool in curl sha256sum; do
        command -v "$tool" >/dev/null 2>&1 || { printf '[integration] 缺少依赖：%s\n' "$tool" >&2; exit 1; }
    done
    arch=$(go env GOARCH)
    export GITHUB_RELEASE_PROXY_PREFIX
    bash scripts/download-runc.sh "$arch"
    BMC_BIN="$4/bmc"
    go build -o "$BMC_BIN" cmd/bmc/main.go
fi
go test -tags=integration -v -count=1 -timeout=600s ./integration
BASH

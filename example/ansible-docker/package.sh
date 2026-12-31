#!/usr/bin/env bash
set -Eeuo pipefail
stack_error() {
    local status=$1 frame=0
    printf '[ansible-docker] 失败（退出码 %s）\n' "$status" >&2
    while caller "$frame" >&2; do frame=$((frame + 1)); done
    exit "$status"
}
trap 'stack_error "$?"' ERR
fail() { printf '[ansible-docker] %s\n' "$*" >&2; stack_error 1; }
log() { printf '[ansible-docker] %s\n' "$*"; }
root=$(cd "$(dirname "$0")" && pwd -P)
project=$(cd "$root/../.." && pwd -P)
version=29.10.2
# 清华 HTTPS 下载内容的固定摘要，非 Docker 官方签名或独立来源证明。
key_checksum=7f517e9ca329b042228e9a35e74e1b260513ed9c786d5ebcc459e623855f2831
DOCKER_STATIC_MIRROR=${DOCKER_STATIC_MIRROR-https://mirrors.tuna.tsinghua.edu.cn/docker-ce/linux/static/stable}
ROCKY_MIRROR=${ROCKY_MIRROR-https://mirrors.aliyun.com/rockylinux}
ROCKY_FALLBACK_MIRROR=${ROCKY_FALLBACK_MIRROR-https://dl.rockylinux.org/pub/rocky}
DEBIAN_MIRROR=${DEBIAN_MIRROR-https://deb.debian.org/debian}
DEBIAN_SECURITY_MIRROR=${DEBIAN_SECURITY_MIRROR-https://deb.debian.org/debian-security}

check_prerequisites() {
    [[ $# -eq 0 ]] || fail 'package.sh 只接受零参数'
    local variable value
    for variable in DOCKER_STATIC_MIRROR ROCKY_MIRROR ROCKY_FALLBACK_MIRROR DEBIAN_MIRROR DEBIAN_SECURITY_MIRROR; do
        value=${!variable}
        [[ "$value" =~ ^https://[a-zA-Z0-9][a-zA-Z0-9.:-]*(/[a-zA-Z0-9._~%+/-]*)?$ ]] || fail "$variable 必须是非空 HTTPS 基地址，不能包含查询、空白或代码字符"
        while [[ "$value" == */ ]]; do value=${value%/}; done
        printf -v "$variable" '%s' "$value"
    done
    registry=${DOCKER_REGISTRY:-docker.1ms.run}
    while [[ "$registry" == */ ]]; do registry=${registry%/}; done
    source=$DOCKER_STATIC_MIRROR
    case "$(uname -m)" in
        x86_64|amd64)
            arch=amd64; rpm_arch=x86_64; machine_expected=3e00
            checksum=6813af07af22b513006ef8c5a06ce9de8e19342274fdd300999ebd11ef5501d9 ;;
        aarch64|arm64)
            arch=arm64; rpm_arch=aarch64; machine_expected=b700
            checksum=99b00c61e432feedd1c723fb95c9d8b639e7d46948d527346764f467611d205f ;;
        *) fail '不支持的宿主架构' ;;
    esac
    if [[ -n "${ROCKY_KERNEL_VERSION:-}" ]]; then
        [[ "$ROCKY_KERNEL_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+(\.[0-9]+)*\.el10(_[0-9]+)?\.$rpm_arch$ ]] || fail "Rocky 目标内核版本或架构非法：$ROCKY_KERNEL_VERSION"
    fi
    for tool in docker curl shasum tar od plutil; do command -v "$tool" > /dev/null || fail "缺少工具：$tool"; done
    docker info > /dev/null || fail 'Docker daemon 不可用'
    docker buildx version > /dev/null || fail '缺少 Docker Buildx'
    for directory in "$root/artifacts" "$root/artifacts/$arch"; do
        [[ ! -L "$directory" && ( ! -e "$directory" || -d "$directory" ) ]] || fail "产物目录不能是符号链接或普通文件：$directory"
    done
    destination="$root/artifacts/$arch"
    products=("bmc-$arch" "ansible-runtime-$arch.tar" "rocky-deps" "rocky-deps-10-$arch.tar.gz" "docker-offline-$version-$arch.tar.gz")
    for name in "${products[@]}"; do
        file="$destination/$name"
        [[ ! -L "$file" ]] || fail "拒绝产物符号链接：$file"
        if [[ "$name" == rocky-deps ]]; then
            [[ ! -e "$file" || -d "$file" ]] || fail "产物必须是目录：$file"
        else
            [[ ! -e "$file" || -f "$file" ]] || fail "产物必须是普通文件：$file"
        fi
    done
    mkdir -p "$destination"
}

build_bmc() {
    log "构建 bmc arch=$arch"
    local -a base_args=()
    if [[ -n "${go_base:-}" ]]; then base_args=(--set "build-$arch.contexts.$go_image=docker-image://$go_base"); fi
    bash "$project/scripts/build.sh" "build-$arch" ${base_args[@]+"${base_args[@]}"} --set "build-$arch.output=type=local,dest=$work/bmc" || fail 'bmc 构建失败'
    local binary="$work/bmc/bmc-$arch"
    [[ -f "$binary" && ! -L "$binary" && -x "$binary" &&
       "$(od -An -tx1 -N6 "$binary" | tr -d ' \n')" == 7f454c460201 &&
       "$(od -An -tx1 -j18 -N2 "$binary" | tr -d ' \n')" == "$machine_expected" ]] || fail 'bmc 必须是对应架构的 Linux ELF'
    mv "$binary" "$staging/bmc-$arch"
}

prepare_rpms() {
    log "准备 Rocky 10 RPM arch=$arch"
    deps="$staging/rocky-deps"
    mkdir -p "$deps/rpms"
    chmod 0700 "$deps"
    docker run --rm --platform "linux/$arch" --volume "$deps:/out" -i "${rocky_base:-$registry/library/rockylinux:10.3}" bash -s -- "$rpm_arch" "${ROCKY_KERNEL_VERSION:-}" "$ROCKY_MIRROR" "$ROCKY_FALLBACK_MIRROR" <<'SH' || fail 'Rocky RPM 准备失败'
set -euo pipefail
arch=$1
target_kernel=${2:-}
rocky_mirror=${3-https://mirrors.aliyun.com/rockylinux}
rocky_fallback_mirror=${4-https://dl.rockylinux.org/pub/rocky}
if [[ -n "$target_kernel" ]]; then
    [[ "$target_kernel" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+(\.[0-9]+)*\.el10(_[0-9]+)?\.$arch$ ]] || { echo "Rocky 目标内核版本或架构非法：$target_kernel" >&2; exit 1; }
fi
releasever=$(rpm -q --qf '%{VERSION}' rocky-release)
[[ "$releasever" =~ ^10\.[0-9]+$ ]] || { echo "Rocky 10 版本非法：$releasever" >&2; exit 1; }
echo "准备 Rocky $releasever RPM 源 arch=$arch"
# 仅修改一次性容器；不读取 Docker 宿主内核，也不连接目标 VM。
rm -f /etc/yum.repos.d/*.repo
for repository in BaseOS AppStream CRB extras; do
    cat >> /etc/yum.repos.d/offline.repo <<EOF
[offline-$repository]
name=Rocky $releasever $repository
baseurl=$rocky_mirror/$releasever/$repository/\$basearch/os/
enabled=1
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-10
sslverify=1
EOF
done
dnf --setopt=install_weak_deps=False -y install dnf-plugins-core createrepo_c
kernel=$target_kernel
if [[ -z "$kernel" ]]; then
    kernel=$(dnf -q repoquery --arch="$arch" --latest-limit=1 --qf '%{version}-%{release}.%{arch}' kernel-modules-extra)
fi
[[ "$kernel" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+(\.[0-9]+)*\.el10(_[0-9]+)?\.$arch$ ]] || { echo '无法选择唯一的 Rocky 内核模块版本或架构非法' >&2; exit 1; }
echo "准备 Rocky 内核模块 kernel=$kernel arch=$arch"
dnf download --resolve --alldeps --setopt=install_weak_deps=False --destdir=/out/rpms \
    iptables-nft nftables iproute kmod
if ! dnf download --resolve --alldeps --setopt=install_weak_deps=False --destdir=/out/rpms "kernel-modules-extra-$kernel"; then
    [[ -n "$target_kernel" ]] || { echo "Rocky 内核模块下载失败：$kernel" >&2; exit 1; }
    echo "仓库无法下载目标内核模块，尝试 Rocky 官方精确版本文件：$kernel"
    # 旧版模块可能仍在官方目录中，但已不在仓库元数据中；目标须已安装同版 core 包。
    for package in kernel-modules kernel-modules-extra; do
        file="/out/rpms/$package-$kernel.rpm"
        curl --fail --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 240 --retry 2 \
            --output "$file" "$rocky_fallback_mirror/$releasever/BaseOS/$arch/os/Packages/k/$package-$kernel.rpm"
        [[ "$(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "$file")" == "$package-$kernel" ]] || { echo "官方 RPM 版本不匹配：$file" >&2; exit 1; }
    done
fi
cp /etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-10 /out/
for rpm in /out/rpms/*.rpm; do
    signature=$(LC_ALL=C rpmkeys --checksig "$rpm")
    [[ "$signature" == *': digests signatures OK' ]] || { echo "RPM 签名检查失败：$rpm" >&2; exit 1; }
done
printf '%s\n' "$kernel" > /out/kernel-version
rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' /out/rpms/*.rpm | sort > /out/packages.txt
createrepo_c /out
SH
    printf '%s  %s\n' "$key_checksum" "$deps/RPM-GPG-KEY-Rocky-10" | shasum -a 256 -c - || fail 'Rocky 公钥校验失败'
    for package in iptables-nft nftables kernel-modules-extra; do
        compgen -G "$deps/rpms/$package-*.$rpm_arch.rpm" > /dev/null || fail "缺少 $package 离线 RPM"
    done
    for rpm in "$deps/rpms/"*.rpm; do
        [[ -f "$rpm" && ! -L "$rpm" ]] || fail 'RPM 必须是普通文件'
        case "$rpm" in *."$rpm_arch".rpm|*.noarch.rpm) ;; *) fail "RPM 架构错误：$rpm" ;; esac
    done
    for file in kernel-version packages.txt repodata/repomd.xml; do
        [[ -s "$deps/$file" && ! -L "$deps/$file" ]] || fail "RPM 材料缺失：$file"
    done
    (cd "$deps"; shasum -a 256 RPM-GPG-KEY-Rocky-10 kernel-version packages.txt rpms/*.rpm repodata/* > SHA256SUMS)
    tar -czf "$staging/rocky-deps-10-$arch.tar.gz" -C "$deps" .
}

build_runtime() {
    log "构建 Ansible runtime arch=$arch"
    local image="bmc-ansible-docker:$version-$arch" runtime="$staging/ansible-runtime-$arch.tar"
    # runtime Dockerfile 无 COPY；只送入 Dockerfile，避免上传离线大包。
    local -a base_args=()
    if [[ -n "${debian_base:-}" ]]; then base_args=(--build-context "$registry/library/debian:13=docker-image://$debian_base"); fi
    docker build --platform "linux/$arch" ${base_args[@]+"${base_args[@]}"} -t "$image" \
        --build-arg "DOCKER_REGISTRY=$registry" \
        --build-arg "DEBIAN_MIRROR=$DEBIAN_MIRROR" \
        --build-arg "DEBIAN_SECURITY_MIRROR=$DEBIAN_SECURITY_MIRROR" - < "$root/Dockerfile" || fail 'runtime 构建失败'
    docker save --output "$runtime" "$image" || fail 'runtime 保存失败'
    verify_runtime
}

verify_runtime() {
    local runtime="$staging/ansible-runtime-$arch.tar" manifest config
    tar -tf "$runtime" > /dev/null || fail 'runtime tar 归档损坏'
    manifest=$(tar -xOf "$runtime" manifest.json) || fail 'runtime 缺少 manifest.json'
    manifest="{\"manifest\":$manifest}"
    [[ "$(printf '%s' "$manifest" | plutil -extract manifest raw -expect array -o - -)" == 1 ]] || fail 'runtime 必须包含单个 Docker save manifest'
    config=$(printf '%s' "$manifest" | plutil -extract manifest.0.Config raw -expect string -o - -) || fail 'runtime manifest 缺少 config'
    [[ "$config" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ && "/$config/" != *'/../'* ]] || fail 'runtime config 路径非法'
    config=$(tar -xOf "$runtime" "$config") || fail 'runtime 缺少 config 文件'
    [[ "$(printf '%s' "$config" | plutil -extract os raw -expect string -o - -)" == linux &&
       "$(printf '%s' "$config" | plutil -extract architecture raw -expect string -o - -)" == "$arch" ]] || fail "runtime config 必须是 Linux/$arch"
}

package_docker() {
    log "下载 Docker version=$version arch=$arch"
    mkdir -m 0700 "$work/bundle" "$work/check"
    local archive="docker-$version.tgz" member entry binary magic machine file
    curl --fail --location --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 240 --retry 2 \
        --output "$work/bundle/$archive" "${source%/}/$rpm_arch/$archive" || fail 'Docker 下载失败'
    printf '%s  %s\n' "$checksum" "$work/bundle/$archive" | shasum -a 256 -c - || fail 'Docker 校验失败'
    local binaries='containerd containerd-shim-runc-v2 ctr docker docker-init docker-proxy dockerd runc'
    # 只接受已知文件，不解压路径穿越、符号链接或额外内容。
    tar -tzf "$work/bundle/$archive" > "$work/members" || fail 'Docker 归档损坏'
    while IFS= read -r member; do
        case " $binaries " in *" ${member#docker/} "*) [[ "$member" == docker/* ]] || fail '非法归档路径' ;; *) [[ "$member" == docker/ ]] || fail "未知归档成员：$member" ;; esac
    done < "$work/members"
    [[ $(wc -l < "$work/members") -eq 9 ]] || fail 'Docker 二进制数量错误'
    tar -tvzf "$work/bundle/$archive" | while IFS= read -r entry; do
        case "${entry:0:1}" in -|d) ;; *) fail 'Docker 归档只允许普通文件和目录' ;; esac
    done
    tar -xzf "$work/bundle/$archive" -C "$work/check" || fail 'Docker 解压失败'
    for binary in $binaries; do
        file="$work/check/docker/$binary"
        [[ -f "$file" && ! -L "$file" && -x "$file" ]] || fail "缺少 Docker 二进制：$binary"
        magic=$(od -An -tx1 -N6 "$file" | tr -d ' \n')
        machine=$(od -An -tx1 -j18 -N2 "$file" | tr -d ' \n')
        [[ "$magic" == 7f454c460201 && "$machine" == "$machine_expected" ]] || fail "Docker 二进制架构错误：$binary"
    done
    cp "$root/files/docker.service" "$root/files/daemon.json" "$work/bundle/"
    (cd "$work/bundle"; shasum -a 256 "$archive" docker.service daemon.json > SHA256SUMS)
    tar -czf "$staging/docker-offline-$version-$arch.tar.gz" -C "$work/bundle" .
}

verify_packages() {
    log '校验最终待发布归档'
    local directory
    for directory in docker rocky; do mkdir "$work/verify-$directory"; done
    tar -xzf "$staging/docker-offline-$version-$arch.tar.gz" -C "$work/verify-docker" || fail 'Docker 最终归档校验失败'
    (cd "$work/verify-docker"; shasum -a 256 -c SHA256SUMS &&
        printf '%s  %s\n' "$checksum" "docker-$version.tgz" | shasum -a 256 -c -) || fail 'Docker 最终归档校验失败'
    tar -xzf "$staging/rocky-deps-10-$arch.tar.gz" -C "$work/verify-rocky" || fail 'Rocky 最终归档校验失败'
    for directory in "$work/verify-rocky" "$staging/rocky-deps"; do
        (cd "$directory"; shasum -a 256 -c SHA256SUMS &&
            printf '%s  %s\n' "$key_checksum" RPM-GPG-KEY-Rocky-10 | shasum -a 256 -c -) || fail 'Rocky 最终产物校验失败'
    done
}

# 缓存只信任本脚本成功生成的私有快照，不读取 artifacts 建立记录。
check_cache_tree() {
    local base=$1 invalid
    invalid=$(find "$base" \( ! -uid "$EUID" -o ! \( -type d -o -type f \) \) -print) || fail '无法检查 package 缓存'
    [[ -z "$invalid" ]] || fail 'package 缓存必须是当前用户的普通文件或目录，不能是符号链接'
    invalid=$(find "$base" \( -perm -0040 -o -perm -0020 -o -perm -0010 -o \
        -perm -0004 -o -perm -0002 -o -perm -0001 \) -print) || fail '无法检查 package 缓存'
    [[ -z "$invalid" ]] || fail 'package 缓存权限必须仅允许当前用户访问'
}

prepare_cache() {
    cache=${BMC_PACKAGE_CACHE_DIR-${XDG_CACHE_HOME:-${HOME:?需要 HOME}}/bmc/package}
    [[ -n "$cache" ]] || fail 'BMC_PACKAGE_CACHE_DIR 不能为空'
    [[ "$cache" == /* ]] || cache="$project/$cache"
    local path=/ component
    local -a components
    IFS=/ read -r -a components <<< "$cache"
    for component in "${components[@]}"; do
        [[ -n "$component" && "$component" != . ]] || continue
        [[ "$component" != .. ]] || fail 'package 缓存路径不能包含 ..'
        path="${path%/}/$component"
        [[ ! -L "$path" ]] || fail 'package 缓存路径不能包含符号链接'
    done
    case "$cache/" in "$project/"*) fail 'package 缓存必须独立于源码目录' ;; esac
    (umask 077; mkdir -p "$cache") || fail '无法创建 package 缓存'
    check_cache_tree "$cache"
}

cache_input() {
    local go_version image identity digest candidate toolchain variable item builder context endpoint daemon daemon_arch
    rocky_base= debian_base= go_base= go_image=
    # 自定义 Bake 文件可能改变构建定义，不能使用默认定义的缓存。
    [[ -z "${BUILDX_BAKE_FILE:-}${BUILDX_BAKE_FILE_SEPARATOR:-}${BUILDX_BAKE_PATH_SEPARATOR:-}" ]] || return 1
    # shortcut: 仅支持当前 context 的单节点 docker builder，其他 builder 正常构建但不缓存。
    [[ ! ${BMC_DOCKER_REGISTRY+x} && ! ${DOCKER_HOST+x} ]] || return 1
    context=$(docker context show 2>/dev/null) || return 1
    [[ -n "$context" && "$context" != *[[:space:]]* ]] || return 1
    endpoint=$(docker context inspect --format '{{.Name}} {{.Endpoints.docker.Host}}' "$context" 2>/dev/null) || return 1
    [[ "$endpoint" == "$context "* && "$endpoint" != *$'\n'* && "${endpoint#* }" == unix:///* ]] || return 1
    builder=$(LC_ALL=C docker buildx inspect 2>/dev/null) || return 1
    builder=$(printf '%s\n' "$builder" | awk -v context="$context" -v endpoint="${endpoint#* }" '
        $1 == "Driver:" { drivers++; if ($2 != "docker" || NF != 2) bad=1 }
        /^Name:/ { names++; print }
        $1 == "Endpoint:" { nodes++; if (NF != 2 || ($2 != context && $2 != endpoint)) bad=1; print }
        $1 == "Status:" { statuses++; if ($2 != "running" || NF != 2) bad=1 }
        $1 == "BuildKit" && $2 == "version:" { versions++; print }
        END { if (bad || drivers != 1 || nodes != 1 || names != 2 || statuses != 1 || versions != 1) exit 1 }
    ') || return 1
    daemon=$(docker info --format '{{.ID}}' 2>/dev/null) || return 1
    [[ -n "$daemon" && "$daemon" != *[[:space:]]* ]] || return 1
    daemon_arch=$(docker info --format '{{.Architecture}}' 2>/dev/null) || return 1
    case "$daemon_arch" in
        x86_64|amd64) daemon_arch=amd64 ;;
        aarch64|arm64) daemon_arch=arm64 ;;
        *) return 1 ;;
    esac
    [[ "$daemon_arch" == "$arch" ]] || return 1
    printf '%s\n' "$context" "$endpoint" "$builder" "$daemon"
    go_version=$(awk '$1 == "go" { print $2 }' "$project/go.mod")
    [[ "$go_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    printf '%s\n' "$arch" "$version" "$checksum" "$key_checksum" "$registry" "$go_version"
    for variable in ROCKY_KERNEL_VERSION DOCKER_STATIC_MIRROR ROCKY_MIRROR ROCKY_FALLBACK_MIRROR DEBIAN_MIRROR DEBIAN_SECURITY_MIRROR GOPROXY GOSUMDB GITHUB_RELEASE_PROXY_PREFIX ALPINE_MIRROR VERSION BMC_DOCKER_REGISTRY DOCKER_CONTEXT DOCKER_HOST BUILDX_BUILDER; do
        printf '%s=%s\n' "$variable" "${!variable-}"
    done
    for image in "$registry/library/rockylinux:10.3" "$registry/library/debian:13" "$registry/library/golang:$go_version-alpine"; do
        if ! identity=$(docker image inspect --format '{{.Id}} {{.Os}} {{.Architecture}}' "$image" 2>/dev/null); then
            docker pull --platform "linux/$arch" "$image" >&2 || return 1
            identity=$(docker image inspect --format '{{.Id}} {{.Os}} {{.Architecture}}' "$image" 2>/dev/null) || return 1
        fi
        [[ "$identity" == sha256:*' linux '* && "$identity" != *$'\n'* ]] || return 1
        [[ "$identity" == *" linux $arch" ]] || return 1
        digest=$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$image" 2>/dev/null) || return 1
        candidate=
        while IFS= read -r item; do
            [[ "$item" == "${image%:*}@sha256:"* && "${item##*@sha256:}" =~ ^[a-f0-9]{64}$ ]] || continue
            candidate=$item
            break
        done <<< "$digest"
        [[ -n "$candidate" ]] || return 1
        [[ "$(docker image inspect --format '{{.Id}} {{.Os}} {{.Architecture}}' "$candidate" 2>/dev/null)" == "$identity" ]] || return 1
        case "$image" in
            */rockylinux:*) rocky_base=$candidate ;;
            */debian:*) debian_base=$candidate ;;
            */golang:*) go_base=$candidate; go_image=$image ;;
        esac
        printf '%s %s %s\n' "$image" "$identity" "$candidate"
    done
    toolchain=$(docker run --pull=never --rm --platform "linux/$arch" --network none --entrypoint go "$go_base" version 2>/dev/null) || return 1
    [[ "$toolchain" == 'go version go'*" linux/$arch" ]] || return 1
    printf '%s\n' "$toolchain"
    # 排除项与项目 .dockerignore 相同；嵌套同名目录仍可能是 go:embed 输入。
    find -L "$project" \( -path "$project/.git" -o -path "$project/tmp" -o -path "$root/artifacts" \) -prune -o \( -type f -o -type l \) -print0 > "$work/cache-files" || return 1
    LC_ALL=C sort -z "$work/cache-files" > "$work/cache-files-sorted" || return 1
    local modes sums mode sum i
    local -a items
    while :; do
        items=()
        for ((i=0; i<64; i++)); do
            IFS= read -r -d '' item || break
            [[ -f "$item" ]] || return 1
            items+=("$item")
        done
        [[ ${#items[@]} -gt 0 ]] || break
        modes=$(stat -c %a "${items[@]}" 2>/dev/null) || modes=$(stat -f %Lp "${items[@]}") || return 1
        sums=$(shasum -a 256 "${items[@]}") || return 1
        for item in "${items[@]}"; do
            IFS= read -r mode <&3 || return 1
            IFS= read -r sum <&4 || return 1
            printf '%s\0%s\n' "${item#"$project/"}" "$mode" || return 1
            if [[ -L "$item" ]]; then readlink "$item" || return 1; fi
            printf '%s\n' "$sum" || return 1
        done 3<<< "$modes" 4<<< "$sums" || return 1
    done < "$work/cache-files-sorted" || return 1
}

cache_manifest() {
    local base=$1 item sums sum i
    local -a items files
    while :; do
        items=() files=()
        for ((i=0; i<64; i++)); do
            IFS= read -r -d '' item || break
            items+=("$item")
            if [[ ! -d "$item" ]]; then files+=("$item"); fi
        done
        [[ ${#items[@]} -gt 0 ]] || break
        sums=
        if [[ ${#files[@]} -gt 0 ]]; then sums=$(shasum -a 256 -- "${files[@]}") || return 1; fi
        for item in "${items[@]}"; do
            printf '%s\0' "${item#"$base/"}"
            if [[ -d "$item" ]]; then
                printf 'directory\n'
            else
                IFS= read -r sum || return 1
                # shasum 对含换行或反斜杠的文件名加前导反斜杠；只取摘要，不解析文件名。
                sum=${sum#\\}
                printf '%s  -\n' "${sum%% *}"
            fi
        done <<< "$sums"
    done < <(find "$base" -mindepth 1 -print0 | LC_ALL=C sort -z)
}

restore_cache() {
    cache_key=
    cache_replace=
    if ! cache_input > "$work/cache-input"; then
        log 'builder、daemon、本地镜像或输入无法绑定，正常构建'
        return
    fi
    cache_key=$(shasum -a 256 "$work/cache-input"); cache_key=${cache_key%% *}
    local entry="$cache/$cache_key" name
    [[ -d "$entry" ]] || return 0
    check_cache_tree "$entry"
    cache_replace=$entry
    if ! { [[ -f "$entry/input" && -f "$entry/manifest" && -d "$entry/products" ]] &&
        cmp -s "$work/cache-input" "$entry/input" &&
        cache_manifest "$entry/products" > "$work/cache-manifest" &&
        cmp -s "$work/cache-manifest" "$entry/manifest"; }; then
        log 'package 缓存记录缺失或损坏，完整重建'
        return
    fi
    for name in "${products[@]}"; do
        if [[ "$name" == rocky-deps ]]; then
            [[ -d "$entry/products/$name" ]] || { log 'package 缓存目录缺失，完整重建'; return; }
        else
            [[ -f "$entry/products/$name" ]] || { log 'package 缓存文件缺失，完整重建'; return; }
        fi
    done
    local binary="$entry/products/bmc-$arch"
    [[ -x "$binary" && "$(od -An -tx1 -N6 "$binary" | tr -d ' \n')" == 7f454c460201 &&
       "$(od -An -tx1 -j18 -N2 "$binary" | tr -d ' \n')" == "$machine_expected" ]] || { log 'package 缓存 bmc ELF 无效，完整重建'; return; }
    for name in "${products[@]}"; do cp -Rp "$entry/products/$name" "$staging/"; done
    log "复用 package 缓存 arch=$arch"
    cache_hit=true
}

save_cache() {
    local key entry temporary
    [[ -n "$cache_key" ]] || return 0
    cache_input > "$work/cache-input-after" || return 0
    if [[ -n "$cache_key" ]]; then
        cmp -s "$work/cache-input" "$work/cache-input-after" || { log '构建期间输入变化，不保存缓存'; return; }
    fi
    key=$(shasum -a 256 "$work/cache-input-after"); key=${key%% *}
    entry="$cache/$key"
    [[ ! -e "$entry" || "$cache_replace" == "$entry" ]] || return 0
    temporary=$(mktemp -d "$cache/.tmp.XXXXXX")
    cache_temporary=$temporary
    cp -Rp "$staging" "$temporary/products"
    cp "$work/cache-input-after" "$temporary/input"
    cache_manifest "$temporary/products" > "$temporary/manifest"
    chmod -R go-rwx "$temporary"
    if [[ -e "$entry" ]]; then
        check_cache_tree "$entry"
        cache_replacing=$entry
        cache_previous=$(mktemp -d "$cache/.previous.XXXXXX")
        mv "$entry" "$cache_previous/entry"
    fi
    mv "$temporary" "$entry"
}

main() {
    check_prerequisites "$@"
    work=$(mktemp -d "$root/artifacts/.ansible-docker.XXXXXX")
    staging="$work/ready"
    mkdir "$staging" "$work/previous"
    publishing=false
    published=()
    cleanup() {
        local status=$? name
        trap - EXIT
        if "$publishing"; then
            for name in "${published[@]}"; do
                if [[ -e "$work/previous/$name" ]]; then
                    rm -rf -- "$destination/$name"
                    mv "$work/previous/$name" "$destination/$name" || exit 1
                elif [[ ! -e "$staging/$name" ]]; then
                    rm -rf -- "$destination/$name"
                fi
            done
        fi
        if [[ -n "${cache_previous:-}" ]]; then
            if [[ "$status" != 0 && -d "$cache_previous/entry" ]]; then
                rm -rf -- "$cache_replacing"
                mv "$cache_previous/entry" "$cache_replacing" || exit 1
            fi
            rm -rf -- "$cache_previous"
        fi
        if [[ -n "${cache_temporary:-}" ]]; then rm -rf -- "$cache_temporary"; fi
        rm -rf -- "$work"
        exit "$status"
    }
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    prepare_cache
    cache_hit=false
    restore_cache
    if "$cache_hit"; then
        verify_runtime
    else
        build_bmc
        prepare_rpms
        build_runtime
        package_docker
    fi
    verify_packages
    if ! "$cache_hit"; then save_cache; fi
    # 所有检查通过才替换；发布中途失败时还原已经替换的材料。
    check_prerequisites
    publishing=true
    for name in "${products[@]}"; do
        published+=("$name")
        if [[ -e "$destination/$name" ]]; then mv "$destination/$name" "$work/previous/$name"; fi
        mv "$staging/$name" "$destination/$name"
    done
    publishing=false
    log "完成 version=$version arch=$arch output=$destination"
}
main "$@"

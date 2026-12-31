#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
bash "$root/example/ansible-docker/tests/ansible-docker-version_test.sh"
bash "$root/example/ansible-docker/tests/ansible-docker-mirrors_test.sh"
bash "$root/example/ansible-docker/tests/ansible-docker-sources_test.sh"
bash "$root/example/ansible-docker/tests/ansible-docker-rpm_test.sh"
bash "$root/example/ansible-docker/tests/ansible-docker-kernel_test.sh"
bash "$root/example/ansible-docker/tests/ansible-docker-nftables_test.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/ansible-docker.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
mkdir -p "$work/project/example/ansible-docker/files" "$work/project/scripts" "$work/bin" "$work/fixture/docker"
example="$work/project/example/ansible-docker"
cp "$root/example/ansible-docker/"{package.sh,install.yaml,Dockerfile} "$example/"
cp -R "$root/example/ansible-docker/tasks" "$example/"
cp "$root/example/ansible-docker/files/"{daemon.json,docker.service} "$example/files/"
cp "$root/scripts/build.sh" "$work/project/scripts/"
cp "$root/"{go.mod,.dockerignore} "$work/project/"
original=$(< "$example/package.sh")
binaries='containerd containerd-shim-runc-v2 ctr docker docker-init docker-proxy dockerd runc'
cat > "$work/bin/curl" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "${!#}" >> "$RECORD"
[[ "${DOWNLOAD_FAIL:-0}" == 0 ]] || exit 22
while [[ "$1" != --output ]]; do shift; done
cp "$FIXTURE" "$2"
SH
cat > "$work/bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$RECORD"
case "$1 ${2:-}" in
    'info '*)
        case "$*" in
            *'{{.Architecture}}'*) printf '%s\n' "${DAEMON_ARCH:-$HOST_ARCH}" ;;
            *--format*) printf '%s\n' "${DAEMON_ID:-daemon-fixture}" ;;
        esac ;;
    'buildx version') exit 0 ;;
    'context show') printf '%s\n' fixture-context ;;
    'context inspect') printf '%s\n' 'fixture-context unix:///fixture.sock' ;;
    'buildx inspect')
        [[ "${BUILDER_INSPECT_FAIL:-0}" == 0 ]] || exit 1
        if [[ "${BUILDER_DEVICES:-0}" == 1 ]]; then
            /usr/bin/sed 's/desktop-linux/fixture-context/g' "$BUILDER_FIXTURE"
            exit 0
        fi
        printf 'Name: fixture-builder\nDriver: %s\n\nNodes:\nName: fixture-node\nEndpoint: %s\nStatus: running\nBuildKit version: %s\n' "${BUILDER_DRIVER:-docker}" "${BUILDER_ENDPOINT:-fixture-context}" "${BUILDKIT_VERSION:-v0.35.2}"
        [[ "${BUILDER_NODES:-1}" == 1 ]] || printf 'Name: second-node\nEndpoint: fixture-context\nStatus: running\n' ;;
    'pull --platform')
        [[ "${PULL_FAIL:-0}" == 0 ]] || exit 1
        [[ -n "${IMAGE_AVAILABLE_FILE:-}" ]] || exit 1
        touch "$IMAGE_AVAILABLE_FILE" ;;
    'image inspect')
        [[ "${CACHE_TEST:-0}" == 1 && "${IMAGE_MISSING:-0}" == 0 ]] || exit 1
        if [[ "$*" == *RepoDigests* ]]; then
            [[ "${DIGEST_MISSING:-0}" == 0 ]] || exit 1
            image=${!#}
            printf '%s@sha256:%064d\n' "${image%:*}" 1
            exit 0
        fi
        [[ -z "${IMAGE_AVAILABLE_FILE:-}" || -f "$IMAGE_AVAILABLE_FILE" ]] || exit 1
        case "${!#}" in
            *golang*) printf 'sha256:%s linux %s\n' "${IMAGE_ID:-fixture}" "${GO_IMAGE_ARCH:-$ARCH}" ;;
            *) printf 'sha256:%s linux %s\n' "${IMAGE_ID:-fixture}" "$ARCH" ;;
        esac ;;
    'run --pull=never') printf 'go version go%s linux/%s\n' "${TOOLCHAIN_VERSION:-1.26.0}" "${TOOLCHAIN_ARCH:-${GO_IMAGE_ARCH:-$ARCH}}" ;;
    'buildx bake')
        [[ "${BUILD_FAIL:-0}" == 0 ]] || exit 21
        if [[ -n "${IMAGE_AVAILABLE_FILE:-}" ]]; then touch "$IMAGE_AVAILABLE_FILE"; fi
        [[ "$*" == *"build-$ARCH"* ]] || exit 91
        dest=${*: -1}; dest=${dest##*dest=}
        mkdir -p "$dest"
        cp "$ELF" "$dest/bmc-$ARCH"; chmod +x "$dest/bmc-$ARCH"
        [[ "${BMC_BAD:-0}" == 0 ]] || printf broken > "$dest/bmc-$ARCH" ;;
    'run --rm')
        [[ "${RPM_FAIL:-0}" == 0 ]] || exit 23
        [[ "$*" == *"--platform linux/$ARCH"* && "$*" == *'rockylinux'* ]] || exit 92
        args=("$@")
        [[ "${args[${#args[@]}-3]}" == "${ROCKY_KERNEL_VERSION:-}" ]] || { echo '容器未收到目标内核' >&2; exit 94; }
        while [[ "$1" != --volume ]]; do shift; done
        dest=${2%:/out}; mkdir -p "$dest/rpms"
        cat > "$CONTAINER_SCRIPT"
        printf key > "$dest/RPM-GPG-KEY-Rocky-10"
        [[ "${KEY_BAD:-0}" == 0 ]] || printf bad > "$dest/RPM-GPG-KEY-Rocky-10"
        for package in iptables-nft nftables kernel-modules-extra; do
            [[ "${RPM_MISSING:-}" != "$package" ]] || continue
            printf rpm > "$dest/rpms/$package-fixture.$RPM_ARCH.rpm"
        done
        [[ "${RPM_BAD:-0}" == 0 ]] || printf wrong > "$dest/rpms/wrong.other.rpm"
        printf '6.12.0-fixture.%s\n' "$RPM_ARCH" > "$dest/kernel-version"
        printf 'fixture\n' > "$dest/packages.txt"
        mkdir "$dest/repodata"; printf fixture > "$dest/repodata/repomd.xml" ;;
    'build --platform') [[ "${RUNTIME_BUILD_FAIL:-0}" == 0 ]] || exit 24 ;;
    'save --output')
        [[ "${SAVE_FAIL:-0}" == 0 ]] || exit 25
        mkdir -p "$SAVE_FIXTURE"
        printf '[{"Config":"config.json","Layers":[]}]' > "$SAVE_FIXTURE/manifest.json"
        printf '{"os":"linux","architecture":"%s"}' "${RUNTIME_ARCH:-$ARCH}" > "$SAVE_FIXTURE/config.json"
        tar -cf "$3" -C "$SAVE_FIXTURE" manifest.json config.json ;;
    *) printf '未处理 docker mock: %s\n' "$*" >&2; exit 93 ;;
esac
SH
printf '#!/bin/sh\nprintf "%%s\\n" "$HOST_ARCH"\n' > "$work/bin/uname"
printf '#!/bin/sh\nprintf "禁止调用 Lima\\n" >&2\nexit 99\n' > "$work/bin/limactl"
cat > "$work/bin/mv" <<'SH'
#!/usr/bin/env bash
if [[ "${PUBLISH_FAIL:-0}" == 1 && "$1" == */ready/${PUBLISH_PRODUCT:-rocky-deps} ]]; then
    printf '模拟发布失败\n' >&2
    exit 26
fi
if [[ "$2" == */previous/${PUBLISH_PRODUCT:-rocky-deps} && "${SIGNAL_AT:-}" == before-backup ]]; then
    kill -s "$PUBLISH_SIGNAL" "$PPID"
    exit 0
fi
/bin/mv "$@" || exit "$?"
if [[ ( "$2" == */previous/${PUBLISH_PRODUCT:-rocky-deps} && "${SIGNAL_AT:-}" == after-backup ) ||
      ( "$1" == */ready/${PUBLISH_PRODUCT:-rocky-deps} && "${SIGNAL_AT:-}" == after-publish ) ]]; then
    kill -s "$PUBLISH_SIGNAL" "$PPID"
fi
SH
cat > "$work/bin/tar" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
/usr/bin/tar "$@"
if [[ "$1" == -czf && "$2" == */ready/${TAMPER_ARCHIVE:-none} ]]; then
    directory=$(mktemp -d)
    /usr/bin/tar -xzf "$2" -C "$directory"
    printf corrupt >> "$directory/$TAMPER_MEMBER"
    if [[ "${REHASH:-0}" == 1 ]]; then
        (cd "$directory"; shasum -a 256 "$TAMPER_MEMBER" > SHA256SUMS)
    fi
    /usr/bin/tar -czf "$2" -C "$directory" .
    rm -rf "$directory"
fi
SH
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" FIXTURE="$work/docker.tgz" RECORD="$work/commands"
export ELF="$work/elf" CONTAINER_SCRIPT="$work/container.sh" SAVE_FIXTURE="$work/save"
export HOST_ARCH=aarch64 ARCH=arm64 RPM_ARCH=aarch64
export BUILDER_FIXTURE="$root/example/ansible-docker/tests/fixtures/buildx-desktop-linux.txt"
export BMC_PACKAGE_CACHE_DIR="$(cd "$work" && pwd -P)/cache"
key_hash=$(printf key | shasum -a 256); key_hash=${key_hash%% *}
prepare() {
    tar -czf "$FIXTURE" -C "$work/fixture" docker
    hash=$(shasum -a 256 "$FIXTURE"); hash=${hash%% *}
    script=${original//99b00c61e432feedd1c723fb95c9d8b639e7d46948d527346764f467611d205f/$hash}
    script=${script//6813af07af22b513006ef8c5a06ce9de8e19342274fdd300999ebd11ef5501d9/$hash}
    script=${script//7f517e9ca329b042228e9a35e74e1b260513ed9c786d5ebcc459e623855f2831/$key_hash}
    printf '%s\n' "$script" > "$example/package.sh"
}
run_package() { (cd /; bash "$example/package.sh" "$@"); }
reject() {
    local expected=$1; shift
    if run_package "$@" > "$work/error" 2>&1; then fail "应当拒绝 $expected"; fi
    grep -q "$expected" "$work/error" || { cat "$work/error"; fail "错误原因应包含 $expected"; }
}
for HOST_ARCH in aarch64 arm64 x86_64 amd64; do
    case "$HOST_ARCH" in aarch64|arm64) ARCH=arm64; RPM_ARCH=aarch64; machine='\267';; *) ARCH=amd64; RPM_ARCH=x86_64; machine='\076';; esac
    for binary in $binaries; do
        printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000%b\000fixture' "$machine" > "$work/fixture/docker/$binary"
        chmod 755 "$work/fixture/docker/$binary"
    done
    cp "$work/fixture/docker/docker" "$ELF"
    prepare
    artifacts="$example/artifacts/$ARCH"
    rm -rf "$artifacts"
    output="$artifacts/docker-offline-29.10.2-$ARCH.tar.gz"
    : > "$RECORD"
    ROCKY_KERNEL_VERSION="6.12.0-264.16.1.el10_3.$RPM_ARCH" run_package > "$work/output" 2>&1 || { cat "$work/output"; fail '空 artifacts 应当完成全部准备，且不连接 Lima'; }
    for invalid in latest '6.12.0-264.16.1.el10_3.other' '../bad'; do
        : > "$RECORD"
        ROCKY_KERNEL_VERSION="$invalid" reject '内核版本或架构非法'
        [[ ! -s "$RECORD" ]] || fail '非法目标内核仍然调用构建或下载'
    done
    : > "$RECORD"
    run_package > "$work/output" 2>&1 || { cat "$work/output"; fail '无目标时默认打包失败'; }
    for file in "bmc-$ARCH" "ansible-runtime-$ARCH.tar" "rocky-deps/RPM-GPG-KEY-Rocky-10" "rocky-deps/kernel-version"; do
        [[ -f "$artifacts/$file" ]] || fail "缺少 $file"
    done
    grep -Fxq "https://mirrors.tuna.tsinghua.edu.cn/docker-ce/linux/static/stable/$RPM_ARCH/docker-29.10.2.tgz" "$RECORD"
    grep -Fq "build-$ARCH.output=type=local,dest=" "$RECORD" || fail '没有指定独立 Bake staging'
    for required in 'https://mirrors.aliyun.com/rockylinux' 'gpgcheck=1' 'dnf download' '--resolve' '--alldeps' 'install_weak_deps=False' 'rpmkeys --checksig' 'digests signatures OK' 'kernel-modules-extra' 'createrepo_c'; do
        grep -Fq -- "$required" "$CONTAINER_SCRIPT" || fail "缺少 RPM 准备约束 $required"
    done
    bash -n "$CONTAINER_SCRIPT"
    ! grep -Fq 'uname -r' "$CONTAINER_SCRIPT" || fail '容器不能用宿主内核选择模块'
    mkdir "$work/$HOST_ARCH"
    tar -xzf "$output" -C "$work/$HOST_ARCH"
    tar -tvzf "$output" | grep -Eq '^drwx------ .* \./$' || fail '归档根目录必须为 0700'
    for member in docker-29.10.2.tgz docker.service daemon.json SHA256SUMS; do
        [[ -f "$work/$HOST_ARCH/$member" ]] || fail "Docker 归档缺少 $member"
        [[ "$member" == SHA256SUMS ]] || grep -Fq "  $member" "$work/$HOST_ARCH/SHA256SUMS" || fail "摘要缺少 $member"
    done
    (cd "$work/$HOST_ARCH"; shasum -a 256 -c SHA256SUMS) > /dev/null
    for member in RPM-GPG-KEY-Rocky-10 kernel-version packages.txt rpms repodata; do
        [[ ! -e "$work/$HOST_ARCH/$member" ]] || fail "Docker 归档混入 Rocky 材料 $member"
    done
    rocky_archive="$artifacts/rocky-deps-10-$ARCH.tar.gz"
    tar -tvzf "$rocky_archive" | grep -Eq '^drwx------ .* \./$' || fail 'Rocky 归档根目录必须为 0700'
    mkdir "$work/$HOST_ARCH-rocky"
    tar -xzf "$rocky_archive" -C "$work/$HOST_ARCH-rocky"
    for member in RPM-GPG-KEY-Rocky-10 kernel-version packages.txt repodata/repomd.xml "rpms/iptables-nft-fixture.$RPM_ARCH.rpm"; do
        [[ -f "$work/$HOST_ARCH-rocky/$member" ]] || fail "Rocky 归档缺少 $member"
        grep -Fq "  $member" "$work/$HOST_ARCH-rocky/SHA256SUMS" || fail "Rocky 摘要缺少 $member"
    done
    [[ ! -e "$work/$HOST_ARCH-rocky/docker-29.10.2.tgz" ]] || fail 'Rocky 归档混入 Docker'
    (cd "$work/$HOST_ARCH-rocky"; shasum -a 256 -c SHA256SUMS) > /dev/null
    cmp "$artifacts/rocky-deps/SHA256SUMS" "$work/$HOST_ARCH-rocky/SHA256SUMS"
    [[ $(find "$artifacts" -maxdepth 1 -name 'docker-offline-*.tar.gz' | wc -l | tr -d ' ') == 1 ]] || fail '每架构应只生成一个 Docker 离线归档'
    [[ ! -e "$work/$HOST_ARCH/metadata" && ! -e "$artifacts/rocky-deps/metadata" ]] || fail '仍生成 metadata'
    ! grep -Fq metadata "$work/$HOST_ARCH/SHA256SUMS" || fail '摘要仍包含 metadata'
    [[ $(grep -c '^https://' "$RECORD") == 1 ]] || fail 'Docker 原始包重复下载'
    if [[ "$HOST_ARCH" == aarch64 ]]; then
        export CACHE_TEST=1
        export IMAGE_AVAILABLE_FILE="$work/image-available"
        : > "$RECORD"
        run_package > "$work/output" 2>&1 || { cat "$work/output"; fail '缓存首次构建失败'; }
        [[ -n "$(find "$BMC_PACKAGE_CACHE_DIR" -name manifest -print)" ]] || fail '首次补齐本地镜像后应写入缓存'
        [[ $(grep -c '^pull --platform linux/arm64 ' "$RECORD") == 1 ]] || fail '本地镜像缺失应明确平台且只拉取一次'
        digest=$(printf 'sha256:%064d' 1)
        grep -Fq "build-arm64.contexts.docker.1ms.run/library/golang:1.26.0-alpine=docker-image://docker.1ms.run/library/golang@$digest" "$RECORD" || fail 'bmc 未绑定已检查的 Go digest'
        grep -Fq -- "--build-context docker.1ms.run/library/debian:13=docker-image://docker.1ms.run/library/debian@$digest" "$RECORD" || fail 'runtime 未绑定已检查的 Debian digest'
        grep -Fq "docker.1ms.run/library/rockylinux@$digest bash" "$RECORD" || fail 'RPM 容器未绑定已检查的 Rocky digest'
        unset IMAGE_AVAILABLE_FILE
        run_package > "$work/output" 2>&1 || fail '镜像可查询后缓存构建失败'
        : > "$RECORD"
        run_package > "$work/output" 2>&1 || { cat "$work/output"; fail '缓存复用失败'; }
        ! grep -Eq '^pull |^buildx bake|^build --platform|^run --rm|^https://' "$RECORD" || fail '未变输入没有复用 package 缓存'
        export BUILDER_DEVICES=1
        run_package > "$work/output" 2>&1 || fail '真实 Devices builder 首次构建失败'
        : > "$RECORD"
        run_package > "$work/output" 2>&1 || fail '真实 Devices builder 缓存复用失败'
        ! grep -q '^buildx bake' "$RECORD" || fail 'Devices 的 Name 被误算成额外节点'
        unset BUILDER_DEVICES
        architecture_failures=0
        for mismatch in foreign-go daemon-arch unknown-daemon-arch toolchain-arch; do
            before_arch_cache=$(find "$BMC_PACKAGE_CACHE_DIR" -name manifest -print | sort)
            case "$mismatch" in
                foreign-go) export GO_IMAGE_ARCH=amd64 ;;
                daemon-arch) export DAEMON_ARCH=x86_64 ;;
                unknown-daemon-arch) export DAEMON_ARCH=unknown ;;
                toolchain-arch) export TOOLCHAIN_ARCH=amd64 ;;
            esac
            for attempt in 1 2; do
                : > "$RECORD"
                run_package > "$work/output" 2>&1 || { cat "$work/output"; fail "$mismatch 不应阻断正常构建"; }
                if ! grep -q '^buildx bake' "$RECORD"; then
                    printf 'FAIL: %s 第 %s 次仍复用缓存\n' "$mismatch" "$attempt" >&2
                    architecture_failures=$((architecture_failures + 1))
                fi
            done
            if [[ "$(find "$BMC_PACKAGE_CACHE_DIR" -name manifest -print | sort)" != "$before_arch_cache" ]]; then
                printf 'FAIL: %s 写入了不可信架构缓存\n' "$mismatch" >&2
                architecture_failures=$((architecture_failures + 1))
            fi
            unset GO_IMAGE_ARCH DAEMON_ARCH TOOLCHAIN_ARCH
        done
        [[ "$architecture_failures" == 0 ]] || fail '架构不匹配必须完整构建且不保存缓存'
        : > "$RECORD"
        DAEMON_ARCH=arm64 run_package > "$work/output" 2>&1 || fail 'daemon 原生架构别名无法复用缓存'
        ! grep -q '^buildx bake' "$RECORD" || fail 'daemon 原生架构别名破坏正常缓存命中'
        grep -Eq "^run --pull=never .*--platform linux/$ARCH .*golang@sha256:.* version$" "$RECORD" || fail 'Go 工具链 probe 未指定 BUILDPLATFORM'
        for unsupported in remote docker-container endpoint multiple inspect-failure registry-override host-override; do
            : > "$RECORD"
            case "$unsupported" in
                remote|docker-container) export BUILDER_DRIVER=$unsupported ;;
                endpoint) export BUILDER_ENDPOINT=another-context ;;
                multiple) export BUILDER_NODES=2 ;;
                inspect-failure) export BUILDER_INSPECT_FAIL=1 ;;
                registry-override) export BMC_DOCKER_REGISTRY=other.example ;;
                host-override) export DOCKER_HOST=unix:///another.sock ;;
            esac
            run_package > "$work/output" 2>&1 || { cat "$work/output"; fail "$unsupported 不应阻断正常构建"; }
            grep -q '^buildx bake' "$RECORD" || fail "$unsupported builder 或覆盖错误复用本地镜像缓存"
            unset BUILDER_DRIVER BUILDER_ENDPOINT BUILDER_NODES BUILDER_INSPECT_FAIL BMC_DOCKER_REGISTRY DOCKER_HOST
        done
        for identity_change in DAEMON_ID BUILDKIT_VERSION; do
            : > "$RECORD"
            export "$identity_change=changed"
            run_package > "$work/output" 2>&1 || fail "$identity_change 变化后构建失败"
            grep -q '^buildx bake' "$RECORD" || fail "$identity_change 未绑定缓存"
            unset "$identity_change"
        done
        before_cache_failure=$(find "$artifacts" -type f -exec cksum {} \; | sort)
        if PUBLISH_FAIL=1 run_package > "$work/output" 2>&1; then fail '缓存命中时发布失败未报告'; fi
        [[ "$(find "$artifacts" -type f -exec cksum {} \; | sort)" == "$before_cache_failure" ]] || fail '缓存命中时回滚破坏旧产物'
        ln -s "$work/project/assets-loop" "$work/project/assets-loop"
        : > "$RECORD"
        run_package > "$work/output" 2>&1 || fail '源码链接无法遍历时未正常构建'
        grep -q '^buildx bake' "$RECORD" || fail '源码遍历错误时仍信任不完整摘要'
        rm "$work/project/assets-loop"
        : > "$RECORD"
        IMAGE_MISSING=1 run_package > "$work/output" 2>&1 || fail '本地镜像缺失时没有正常构建'
        grep -q '^buildx bake' "$RECORD" || fail '本地镜像缺失仍使用缓存'
        [[ $(grep -c '^pull --platform ' "$RECORD") == 1 ]] || fail '镜像持续缺失时不应重复拉取'
        : > "$RECORD"
        PULL_FAIL=1 IMAGE_MISSING=1 run_package > "$work/output" 2>&1 || fail 'pull 失败时应正常构建'
        grep -q '^buildx bake' "$RECORD" || fail 'pull 失败仍复用缓存'
        : > "$RECORD"
        DIGEST_MISSING=1 run_package > "$work/output" 2>&1 || fail 'digest 缺失时应正常构建'
        grep -q '^buildx bake' "$RECORD" || fail 'digest 缺失仍复用缓存'
        printf corrupt > "$artifacts/bmc-$ARCH"
        run_package > "$work/output" 2>&1 || fail '缓存未修复 artifacts 篡改'
        cmp "$ELF" "$artifacts/bmc-$ARCH" || fail '从 artifacts 导入了信任'
        for change in source config embed nested-embed executable kernel mirror registry image toolchain version; do
            : > "$RECORD"
            case "$change" in
                source) printf source > "$work/project/main.go" ;;
                config) printf config > "$work/project/docker-bake.hcl" ;;
                embed) mkdir -p "$work/project/assets"; printf embed > "$work/project/assets/data.bin" ;;
                nested-embed) mkdir -p "$work/project/assets/tmp"; printf embed > "$work/project/assets/tmp/data.bin" ;;
                executable) chmod +x "$work/project/main.go" ;;
                kernel) export ROCKY_KERNEL_VERSION="6.12.0-264.16.1.el10_3.$RPM_ARCH" ;;
                mirror) export DEBIAN_MIRROR=https://example.org/debian ;;
                registry) export DOCKER_REGISTRY=example.org ;;
                image) export IMAGE_ID=changed ;;
                toolchain) export TOOLCHAIN_VERSION=1.26.1 ;;
                version) export VERSION=cache-test ;;
            esac
            run_package > "$work/output" 2>&1 || { cat "$work/output"; fail "$change 变化后构建失败"; }
            grep -q '^buildx bake' "$RECORD" || fail "$change 变化没有使缓存失效"
        done
        mkdir -p "$work/project/.git" "$work/project/tmp"
        printf ignored > "$work/project/.git/cache-log"
        printf ignored > "$work/project/tmp/cache-log"
        : > "$RECORD"
        run_package > "$work/output" 2>&1 || fail '忽略日志后复用失败'
        ! grep -q '^buildx bake' "$RECORD" || fail '无关日志使缓存失效'
        cached=$(find "$BMC_PACKAGE_CACHE_DIR" -type f -name "bmc-$ARCH" | /usr/bin/tail -n 1)
        [[ -n "$cached" ]] || fail '缓存缺少可信构建产物'
        while IFS= read -r cached; do printf corrupt > "$cached"; done < <(find "$BMC_PACKAGE_CACHE_DIR" -type f -name "bmc-$ARCH")
        before_corrupt_rebuild=$(find "$artifacts" -type f -exec cksum {} \; | sort)
        : > "$RECORD"
        if BUILD_FAIL=1 run_package > "$work/output" 2>&1; then fail '损坏缓存重建失败仍发布成功'; fi
        grep -q '^buildx bake' "$RECORD" || fail '损坏缓存未尝试完整重建'
        [[ "$(find "$artifacts" -type f -exec cksum {} \; | sort)" == "$before_corrupt_rebuild" ]] || fail '缓存损坏重建失败破坏旧产物'
        before_corrupt_cache=$(find "$BMC_PACKAGE_CACHE_DIR" -type f -exec cksum {} \; | sort)
        for failure in DOWNLOAD_FAIL PUBLISH_FAIL; do
            if env "$failure=1" bash "$example/package.sh" > "$work/output" 2>&1; then fail "$failure 未报告失败"; fi
            [[ "$(find "$artifacts" -type f -exec cksum {} \; | sort)" == "$before_corrupt_rebuild" ]] || fail "$failure 破坏旧产物"
            [[ "$(find "$BMC_PACKAGE_CACHE_DIR" -type f -exec cksum {} \; | sort)" == "$before_corrupt_cache" ]] || fail "$failure 未保留原缓存"
        done
        : > "$RECORD"
        run_package > "$work/output" 2>&1 || { cat "$work/output"; fail '损坏缓存没有自动恢复'; }
        grep -q '^buildx bake' "$RECORD" || fail '损坏缓存未完整重建'
        : > "$RECORD"
        run_package > "$work/output" 2>&1 || fail '修复后缓存不能复用'
        ! grep -q '^buildx bake' "$RECORD" || fail '重建后没有替换损坏缓存'
        for missing in input manifest products/bmc-$ARCH; do
            while IFS= read -r manifest; do rm -f "${manifest%/manifest}/$missing"; done < <(find "$BMC_PACKAGE_CACHE_DIR" -name manifest)
            : > "$RECORD"
            run_package > "$work/output" 2>&1 || { cat "$work/output"; fail "$missing 缺失未自动恢复"; }
            grep -q '^buildx bake' "$RECORD" || fail "$missing 缺失未完整重建"
            : > "$RECORD"
            run_package > "$work/output" 2>&1 || fail "$missing 恢复后不能复用"
            ! grep -q '^buildx bake' "$RECORD" || fail "$missing 恢复后缓存仍未替换"
        done
        cached=$(find "$BMC_PACKAGE_CACHE_DIR" -type f -name "bmc-$ARCH" | /usr/bin/tail -n 1)
        rm "$cached"; ln -s "$ELF" "$cached"
        if run_package > "$work/output" 2>&1; then fail '缓存链接未拒绝'; fi
        rm -rf "$BMC_PACKAGE_CACHE_DIR"; mkdir -m 0777 "$BMC_PACKAGE_CACHE_DIR"
        if run_package > "$work/output" 2>&1; then fail '不安全缓存权限未拒绝'; fi
        rm -rf "$BMC_PACKAGE_CACHE_DIR"
        unset CACHE_TEST ROCKY_KERNEL_VERSION DEBIAN_MIRROR DOCKER_REGISTRY IMAGE_ID TOOLCHAIN_VERSION VERSION
    fi
    ubuntu="$artifacts/docker-offline-29.10.2-ubuntu-26.04-$ARCH.tar.gz"
    printf historical > "$ubuntu"
    run_package > "$work/output" 2>&1 || { cat "$work/output"; fail '有历史 Ubuntu 包时打包失败'; }
    [[ $(< "$ubuntu") == historical ]] || fail '修改了历史 Ubuntu 归档'
    rm "$ubuntu"
    ! grep -Fq policycoreutils-python-utils "$CONTAINER_SCRIPT" || fail '仍下载纯标签依赖'
    before=$(find "$artifacts" -type f -exec cksum {} \; | sort)
    for TAMPER_ARCHIVE in "docker-offline-29.10.2-$ARCH.tar.gz" "rocky-deps-10-$ARCH.tar.gz"; do
        export TAMPER_ARCHIVE
        case "$TAMPER_ARCHIVE" in
            docker-*) members='docker.service daemon.json docker-29.10.2.tgz' ;;
            rocky-*) members="RPM-GPG-KEY-Rocky-10 kernel-version packages.txt repodata/repomd.xml rpms/nftables-fixture.$RPM_ARCH.rpm" ;;
        esac
        for TAMPER_MEMBER in $members; do
            TAMPER_MEMBER="$TAMPER_MEMBER" reject '校验失败'
            [[ "$(find "$artifacts" -type f -exec cksum {} \; | sort)" == "$before" ]] || fail '最终归档校验失败破坏旧材料'
        done
        case "$TAMPER_ARCHIVE" in docker-*) TAMPER_MEMBER=docker-29.10.2.tgz ;; rocky-*) TAMPER_MEMBER=RPM-GPG-KEY-Rocky-10 ;; esac
        REHASH=1 TAMPER_MEMBER="$TAMPER_MEMBER" reject '校验失败'
    done
    unset TAMPER_ARCHIVE
    for setting in BUILD_FAIL RPM_FAIL RUNTIME_BUILD_FAIL SAVE_FAIL DOWNLOAD_FAIL PUBLISH_FAIL; do
        export "$setting=1"
        reject '失败'
        unset "$setting"
        [[ "$(find "$artifacts" -type f -exec cksum {} \; | sort)" == "$before" ]] || fail "$setting 破坏旧材料"
    done
    for PUBLISH_PRODUCT in rocky-deps "rocky-deps-10-$ARCH.tar.gz"; do
        export PUBLISH_PRODUCT
        PUBLISH_FAIL=1 reject '失败'
        [[ "$(find "$artifacts" -type f -exec cksum {} \; | sort)" == "$before" ]] || fail "$PUBLISH_PRODUCT 发布失败破坏旧材料"
        for SIGNAL_AT in after-backup before-backup after-publish; do
            for PUBLISH_SIGNAL in TERM INT; do
                status=0
                SIGNAL_AT="$SIGNAL_AT" PUBLISH_SIGNAL="$PUBLISH_SIGNAL" run_package > "$work/error" 2>&1 || status=$?
                case "$PUBLISH_SIGNAL" in TERM) expected=143 ;; INT) expected=130 ;; esac
                [[ "$status" == "$expected" ]] || fail "$SIGNAL_AT $PUBLISH_SIGNAL 退出码应为 $expected，实际为 $status"
                [[ "$(find "$artifacts" -type f -exec cksum {} \; | sort)" == "$before" ]] || fail "$SIGNAL_AT $PUBLISH_SIGNAL 破坏旧材料"
            done
        done
        mv "$artifacts/$PUBLISH_PRODUCT" "$work/previous-deps"
        without_deps=$(find "$artifacts" -type f -exec cksum {} \; | sort)
        status=0
        SIGNAL_AT=after-publish PUBLISH_SIGNAL=TERM run_package > "$work/error" 2>&1 || status=$?
        [[ "$status" == 143 ]] || fail '首次发布后 TERM 退出码应为 143'
        [[ ! -e "$artifacts/$PUBLISH_PRODUCT" ]] || fail '首次发布被中断后未删除新材料'
        [[ "$(find "$artifacts" -type f -exec cksum {} \; | sort)" == "$without_deps" ]] || fail '首次发布被中断后破坏旧材料'
        mv "$work/previous-deps" "$artifacts/$PUBLISH_PRODUCT"
    done
    unset PUBLISH_PRODUCT
    BMC_BAD=1 reject 'ELF'
    RUNTIME_ARCH=wrong reject 'runtime'
    KEY_BAD=1 reject '公钥'
    RPM_BAD=1 reject 'RPM 架构'
    RPM_MISSING=iptables-nft reject 'iptables'
    printf corrupt > "$FIXTURE"
    reject '校验失败'
    [[ "$(find "$artifacts" -type f -exec cksum {} \; | sort)" == "$before" ]] || fail '校验失败破坏旧材料'
    prepare
    run_package > /dev/null
    for name in "docker-offline-29.10.2-$ARCH.tar.gz" "rocky-deps-10-$ARCH.tar.gz" "bmc-$ARCH" "ansible-runtime-$ARCH.tar" rocky-deps; do
        mv "$artifacts/$name" "$work/previous"
        printf untouched > "$work/sentinel"
        ln -s "$work/sentinel" "$artifacts/$name"
        reject '符号链接\|普通文件\|目录'
        [[ "$(< "$work/sentinel")" == untouched ]] || fail '覆盖了符号链接目标'
        rm "$artifacts/$name"
        if [[ "$name" == rocky-deps ]]; then printf conflict > "$artifacts/$name"; else mkdir "$artifacts/$name"; fi
        reject '普通文件\|目录'
        rm -rf "$artifacts/$name"
        mv "$work/previous" "$artifacts/$name"
    done
    mv "$artifacts" "$work/previous"
    ln -s "$work/previous" "$artifacts"
    reject '符号链接\|目录'
    rm "$artifacts"; mv "$work/previous" "$artifacts"
done
HOST_ARCH=s390x reject '不支持'
reject '零参数' arm64
rm "$work/fixture/docker/ctr"
prepare
reject '二进制'
printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000\267\000' > "$work/fixture/docker/ctr"
chmod 755 "$work/fixture/docker/ctr"
prepare
reject '架构'
rm "$work/fixture/docker/ctr"
ln -s /etc/passwd "$work/fixture/docker/ctr"
prepare
reject '普通文件'
# 用目标 facts 渲染正式上传路径；控制机 uname 故意不同。
cat > "$work/facts.yaml" <<'YAML'
- hosts: localhost
  connection: local
  gather_facts: false
  vars:
    source: "{{ lookup('file', source_playbook) | from_yaml | first }}"
    ansible_connection: ssh
    ansible_facts:
      system: Linux
      distribution: Rocky
      distribution_major_version: '10'
      architecture: "{{ target_arch }}"
      service_mgr: systemd
      selinux: {status: enabled, mode: enforcing}
  tasks:
    - ansible.builtin.set_fact:
        docker_platforms: "{{ source.vars.docker_platforms }}"
    - ansible.builtin.copy:
        content: "{{ source.pre_tasks | rejectattr('name', 'in', ['收集目标系统信息', '检查现有安装安全保护']) | list | to_nice_yaml }}"
        dest: "{{ fixture }}/selection.yaml"
      delegate_to: localhost
      vars:
        ansible_connection: local
    - ansible.builtin.include_tasks: "{{ fixture }}/selection.yaml"
    - ansible.builtin.assert:
        that:
          - docker_arch == expected_arch
          - docker_platforms[target_arch].machine == expected_machine
    - ansible.builtin.copy:
        content: "{{ ((lookup('file', source_playbook | dirname ~ '/tasks/rocky-dependencies.yaml') | from_yaml) | selectattr('name', 'equalto', '上传 Rocky 独立离线归档') | first)['ansible.builtin.copy'].src }}"
        dest: "{{ fixture }}/rocky.raw"
      delegate_to: localhost
      vars:
        ansible_connection: local
    - ansible.builtin.template:
        src: "{{ fixture }}/rocky.raw"
        dest: "{{ fixture }}/rocky.path"
      delegate_to: localhost
      vars:
        ansible_connection: local
    - ansible.builtin.assert:
        that:
          - lookup('file', fixture ~ '/rocky.path') == playbook_dir ~ '/artifacts/' ~ expected_arch ~ '/rocky-deps-10-' ~ expected_arch ~ '.tar.gz'
    - ansible.builtin.copy:
        content: "{{ (source.tasks | selectattr('name', 'equalto', '上传完整离线归档') | first)['ansible.builtin.copy'].src }}"
        dest: "{{ fixture }}/bundle.raw"
      delegate_to: localhost
      vars:
        ansible_connection: local
    - ansible.builtin.template:
        src: "{{ fixture }}/bundle.raw"
        dest: "{{ fixture }}/bundle.path"
      delegate_to: localhost
      vars:
        ansible_connection: local
    - ansible.builtin.assert:
        that:
          - lookup('file', fixture ~ '/bundle.path') == playbook_dir ~ '/artifacts/' ~ expected_arch ~ '/docker-offline-29.10.2-' ~ expected_arch ~ '.tar.gz'
YAML
for pair in 'x86_64 amd64' 'aarch64 arm64' 's390x unsupported'; do
    read -r target_arch expected_arch <<< "$pair"
    case "$target_arch" in
        x86_64) expected_machine=3e00 ;;
        *) expected_machine=b700 ;;
    esac
    if ANSIBLE_LOCAL_TEMP="$work/ansible-local" ansible-playbook -i localhost, "$work/facts.yaml" \
        -e "source_playbook=$root/example/ansible-docker/install.yaml" -e "fixture=$work" \
        -e "target_arch=$target_arch" -e "expected_arch=$expected_arch" \
        -e "expected_machine=$expected_machine" \
        -e 'ansible_python_interpreter={{ ansible_playbook_python }}' > "$work/facts.log" 2>&1; then
        [[ "$expected_arch" != unsupported ]] || fail '接受了不支持的目标架构'
    else
        if [[ "$expected_arch" != unsupported ]] || ! grep -q 'Rocky 10' "$work/facts.log"; then
            cat "$work/facts.log"; fail "目标 facts 选包失败 $target_arch"
        fi
    fi
done
playbook="$root/example/ansible-docker/install.yaml"
installation=("$playbook" "$root/example/ansible-docker/tasks/ubuntu-dependencies.yaml" "$root/example/ansible-docker/tasks/rocky-dependencies.yaml")
! grep -Fq docker_bundle "${installation[@]}" || fail '仍允许传入离线路径'
! grep -Eq 'get_url:|ansible.builtin.(uri|get_url|pip):|https?://' "${installation[@]}"
for required in 'backup: true' 'docker_payload: "{{ docker_stage }}/payload-{{ docker_uploaded.checksum }}"' 'test -r /sys/fs/cgroup/cgroup.controllers' 'export PATH="{{ docker_payload }}/docker:$PATH"' 'rpmkeys --import RPM-GPG-KEY-Rocky-10' 'validate: /usr/bin/env PATH=' '--validate' 'ansible_connection' 'localpkg_gpgcheck=1' '--disablerepo=*' '--noplugins' '/usr/lib/sysimage/rpm/ansible-docker-check.XXXXXX' 'ansible.builtin.meta: flush_handlers' 'file://' 'kernel-version'; do
    grep -Fq -- "$required" "${installation[@]}" || fail "缺少离线安装约束 $required"
done
! grep -Eq 'install rpms/\*|map\(attribute=.path.\)' "${installation[@]}" || fail '不能强制安装全量基础库'
grep -Fq "mode: '0710'" "$playbook" || fail 'Docker 数据目录需保持 dockerd 自身的 0710 权限'
unit="$root/example/ansible-docker/files/docker.service"
grep -Fxq 'ExecStart=/usr/local/bin/dockerd' "$unit"
for setting in 'Delegate=yes' 'KillMode=process' 'Restart=always' 'Environment=PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'; do grep -Fxq "$setting" "$unit"; done
! grep -Eq 'containerd.service|docker.socket|--containerd|-H fd://' "$unit"
cat > "$work/daemon.json" <<'JSON'
{
    "data-root": "/data/docker",
    "firewall-backend": "nftables",
    "experimental": true,
    "live-restore": true,
    "registry-mirrors": [],
    "insecure-registries" : [],
    "log-driver": "json-file",
    "log-opts": {
        "max-size": "100m",
        "max-file": "20"
    }
}
JSON
cmp "$root/example/ansible-docker/files/daemon.json" "$work/daemon.json"
grep -q 'openssh-client' "$example/Dockerfile"
grep -q 'ansible-core' "$example/Dockerfile"
grep -Fxq '/example/ansible-docker/artifacts/' "$root/.dockerignore"
printf '%s\n' 'ansible-docker 测试通过'

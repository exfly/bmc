#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-integration-selfcheck.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
repo="$work/repo with spaces"
mkdir -p "$repo/scripts" "$repo/bin" "$work/tools" "$work/temp" "$work/record"
cp "$root/scripts/test-integration.sh" "$root/scripts/download-runc.sh" "$repo/scripts/"
cp -R "$root/scripts/runc-metadata" "$repo/scripts/"
(cd "$root" && go build -o "$work/runc-metadata" ./scripts/runc-metadata)
export TEST_METADATA="$work/runc-metadata"
mkdir -p "$repo/tools/runc"
printf 'module fixture/tools/runc\n\ngo 1.26.0\n\nrequire github.com/opencontainers/runc v1.6.1\n' > "$repo/tools/runc/go.mod"
printf 'image fixture\n' > "$repo/user image.tar"
printf '#!/bin/sh\nexit 0\n' > "$repo/user bmc"
printf 'user runtime\n' > "$repo/bin/keep"
printf 'go 1.25.0\n' > "$repo/go.mod"
chmod +x "$repo/user bmc"
export TEST_RECORD="$work/record" TEST_REPO="$repo" TMPDIR="$work/temp"
export TEST_SHA256SUM=$(command -v sha256sum)
export TEST_TAR=$(command -v tar)
export BMC_RUNC_CACHE_DIR="$work/runc-cache"
export BMC_IMAGE_CACHE_DIR="$work/image-cache"
export PATH="$work/tools:$PATH"
export TEST_OS=Linux TEST_UID=0
export BMC_BIN='./user bmc' IMAGE_TAR='./user image.tar'
unset GITHUB_RELEASE_PROXY_PREFIX DOCKER_REGISTRY GITHUB_ACTIONS
unset GOSUMDB GOPROXY GOPATH GOMODCACHE GOCACHE

cat > "$work/tools/uname" <<'STUB'
#!/bin/bash
printf '%s\n' "$TEST_OS"
STUB
cat > "$work/tools/id" <<'STUB'
#!/bin/bash
printf '%s\n' "$TEST_UID"
STUB
cat > "$work/tools/bash" <<'STUB'
#!/bin/bash
set -eu
[[ "${1:-}" != scripts/download-runc.sh ]] || exec /bin/bash "$@"
[[ "$1" == -s && "$2" == -- ]]
shift 2
cat > "$TEST_RECORD/linux-heredoc"
export TEST_LAUNCHER=$PPID
exec /bin/bash "$TEST_RECORD/linux-heredoc" "$@"
STUB
cat > "$work/tools/go" <<'STUB'
#!/bin/bash
set -eu
if [[ "$1" == run && "$2" == ./scripts/runc-metadata ]]; then
    shift 2
    exec "$TEST_METADATA" "$@"
fi
if [[ "$1" == env ]]; then
    case "$2" in
        GOARCH) printf '%s\n' "${TEST_ARCH:-amd64}" ;;
        GOPATH) printf '%s\n' '/home/runner/go' ;;
        GOMODCACHE) printf '%s\n' '/home/runner/go/pkg/mod' ;;
        GOCACHE) printf '%s\n' '/home/runner/.cache/go-build' ;;
        *) exit 99 ;;
    esac
    exit
fi
printf '%s\n' "$@" > "$TEST_RECORD/go-$1"
printf '%s\n' "${BMC_BIN:-}" "${IMAGE_TAR:-}" > "$TEST_RECORD/env"
printf '%s\n' "${BMC_DISTRO_IMAGES:-}" > "$TEST_RECORD/distro-env"
if [[ "$1" == test && -n "${TEST_EXPECT_DISTROS:-}" ]]; then
    [[ -n "${BMC_DISTRO_IMAGES:-}" ]] || { printf '缺少发行版镜像目录\n' >&2; exit 98; }
    for image in rockylinux:9 rockylinux:10 debian:13 alpine:edge ubuntu:26.04; do
        [[ "$(< "$BMC_DISTRO_IMAGES/${image/:/-}.tar")" == "saved $image" ]]
    done
fi
printf '%s\n' "${CGO_ENABLED:-}" "${GOOS:-}" > "$TEST_RECORD/build-env"
printf '%s\n' "${GOMODCACHE:-}" "${GOCACHE:-}" > "$TEST_RECORD/cache-env"
printf '%s\n' "${GOSUMDB-<unset>}" "${GOPROXY-<unset>}" "${GOPATH-<unset>}" \
    "${GOMODCACHE-<unset>}" "${GOCACHE-<unset>}" > "$TEST_RECORD/go-env"
[[ "$PWD" != "$TEST_REPO" && "$(< go.mod)" == 'go 1.25.0' ]]
printf '%s\n' "$PWD" > "$TEST_RECORD/source-copy"
if [[ -n "${TEST_SOURCE_FILTER:-}" ]]; then
    for path in .git tmp example/ansible-docker/artifacts; do
        [[ ! -e "$path" ]] || { printf '副本不应包含：%s\n' "$path" >&2; exit 97; }
        [[ -f "$TEST_REPO/$path/sentinel" ]]
    done
    for path in main.go go.sum integration/testdata/fixture scripts/fixture bin/runc example/keep; do
        cmp "$TEST_REPO/$path" "$path"
    done
    if [[ "$1" == test ]]; then printf 'changed copy\n' > integration/testdata/fixture; fi
fi
if [[ "$1" == build ]]; then
    [[ "$(< bin/runc)" == 'downloaded runtime' || ( -n "${TEST_EXISTING_RUNC:-}" && "$(< bin/runc)" == 'user runtime' ) ]]
    printf '#!/bin/sh\nexit 0\n' > "$3"
    chmod +x "$3"
fi
if [[ "${TEST_SIGNAL:-}" == "$1" ]]; then
    # shortcut: 同组子代只检查等待与清理，不模拟 BMC/runc 的独立会话。
    touch signal-task
    (sleep 0.3; rm signal-task; touch "$TEST_RECORD/survived-signal") &
    kill -"${TEST_SIGNAL_NAME:-TERM}" "$TEST_LAUNCHER"
    wait
    touch "$TEST_RECORD/test-cleanup"
fi
if [[ "${TEST_FAIL_COMMAND:-test}" == "$1" ]]; then exit "${TEST_GO_STATUS:-0}"; fi
STUB
cat > "$work/tools/curl" <<'STUB'
#!/bin/bash
set -eu
url=${!#}
if [[ "$url" == https://api.github.com/* || "$url" == "${GITHUB_RELEASE_PROXY_PREFIX-}https://api.github.com/"* ]]; then
    printf '%s\n' "$url" > "$TEST_RECORD/api-url"
    while [[ "$1" != --output ]]; do shift; done
    exec > "$2"
    printf '{"tag_name":"v1.6.1","assets":[{"name":"runc.amd64","digest":"sha256:6365b6142b042ad76e8bee7e9d2e55713f6ff67e7a764590257fc70b1a63fac8"},{"name":"runc.arm64","digest":"sha256:ee5749fa3e7478e8579c4c74db8d83f1a3636ce89f9527a83b573b468ab6eca5"}]}'
    exit
fi
printf '%s\n' "$@" > "$TEST_RECORD/curl"
if [[ "${TEST_CURL_STATUS:-0}" != 0 ]]; then exit "$TEST_CURL_STATUS"; fi
while [[ "$1" != --output ]]; do shift; done
printf 'downloaded runtime\n' > "$2"
STUB
cat > "$work/tools/sha256sum" <<'STUB'
#!/bin/bash
set -eu
[[ "$#" != 0 ]] || exec "$TEST_SHA256SUM"
[[ "$1" == -c ]] || exec "$TEST_SHA256SUM" "$@"
[[ "$1" == -c && "$2" == - ]]
cat >> "$TEST_RECORD/checksum"
exit "${TEST_CHECKSUM_STATUS:-0}"
STUB
cat > "$work/tools/tar" <<'STUB'
#!/bin/bash
set -eu
if [[ " $* " == *" ${TEST_TAR_FAIL_MODE:-<unset>} "* ]]; then
    if [[ "$TEST_TAR_FAIL_MODE" == -cf ]]; then "$TEST_TAR" "$@"; fi
    exit 39
fi
exec "$TEST_TAR" "$@"
STUB
cat > "$work/tools/apt-get" <<'STUB'
#!/bin/bash
set -eu
printf '%s\n' "$*" >> "$TEST_RECORD/apt-get"
exit 99
STUB
cat > "$work/tools/docker" <<'STUB'
#!/bin/bash
set -eu
printf '%s\n' "$@" >> "$TEST_RECORD/docker"
printf '%s\n' "$@" > "$TEST_RECORD/docker-$1"
case "$1" in
    info) exit "${TEST_DOCKER_INFO_STATUS:-0}" ;;
    image)
        [[ "$2" == inspect ]]
        tag=${!#}; tag=${tag##*/}
        [[ -e "$TEST_RECORD/local-${tag/:/-}" ]] || exit 1
        printf 'sha256:%064d %s linux\n' "${TEST_IMAGE_ID:-1}" "${TEST_IMAGE_ARCH:-amd64}"
        ;;
    pull)
        tag=${2##*/}
        touch "$TEST_RECORD/local-${tag/:/-}"

        if [[ "${TEST_SIGNAL:-}" == pull ]]; then
            (sleep 0.3; touch "$TEST_RECORD/survived-signal") &
            kill -TERM "$PPID"
            wait
        fi
        if [[ -z "${TEST_FAIL_IMAGE:-}" || "$2" == */"$TEST_FAIL_IMAGE" ]]; then
            exit "${TEST_PULL_STATUS:-0}"
        fi
        ;;
    save)
        [[ -z "${TEST_SAVE_DELAY:-}" ]] || sleep "$TEST_SAVE_DELAY"
        if [[ -n "${TEST_FAIL_IMAGE:-}" && "$4" == */"$TEST_FAIL_IMAGE" ]]; then
            exit "${TEST_SAVE_STATUS:-0}"
        fi
        printf 'saved %s\n' "${4##*/}" > "$3"
        ;;
    rm) rm -rf "$TEST_RECORD/container" ;;
    run)
        cat > "$TEST_RECORD/darwin-heredoc"
        shift
        source= image= distros=
        while [[ "$1" != */library/golang:* ]]; do
            if [[ "$1" == --mount ]]; then
                case "$2" in
                    *,dst=/src,readonly) source=${2#type=bind,src=}; source=${source%,dst=/src,readonly} ;;
                    *,dst=/image.tar,readonly) image=${2#type=bind,src=}; image=${image%,dst=/image.tar,readonly} ;;
                    *,dst=/images,readonly) distros=${2#type=bind,src=}; distros=${distros%,dst=/images,readonly} ;;
                esac
                shift
            fi
            shift
        done
        registry=${DOCKER_REGISTRY:-docker.1ms.run}
        while [[ "$registry" == */ ]]; do registry=${registry%/}; done
        [[ "$1" == "$registry/library/golang:1.25.0" && "$2" == bash && "$3" == -s && "$4" == -- ]] || exit 98
        [[ "$5" == /src && "$6" == /image.tar && -z "$7" && "$8" == /tmp ]]
        [[ -n "$source" && -n "$image" ]]
        export TEST_LAUNCHER=$PPID TEST_OS=Linux
        mkdir -p "$TEST_RECORD/container"
        trap 'rm -rf "$TEST_RECORD/container"' EXIT
        if [[ "${TEST_RUN_STATUS:-0}" != 0 ]]; then exit "$TEST_RUN_STATUS"; fi
        unset GITHUB_RELEASE_PROXY_PREFIX
        [[ "${10-}" == "${distros:+/images}" && "${11-}" == Darwin ]]
        /bin/bash "$TEST_RECORD/darwin-heredoc" "$source" "$image" '' "$TEST_RECORD/container" "${9-}" "$distros" "${11}"
        ;;
    *) printf '不允许的 Docker 命令\n' >&2; exit 99 ;;
esac
STUB
chmod +x "$work/tools/"*

run() {
    status=0
    rm -rf "$BMC_RUNC_CACHE_DIR"
    if [[ -z "${TEST_KEEP_IMAGES:-}" ]]; then
        rm -rf "$BMC_IMAGE_CACHE_DIR"
        rm -f "$TEST_RECORD"/local-*
    fi
    rm -f "$TEST_RECORD/survived-signal" "$TEST_RECORD/test-cleanup" \
        "$TEST_RECORD/docker-pull" "$TEST_RECORD/docker-save" "$TEST_RECORD/docker"
    (cd "$repo" && /bin/bash scripts/test-integration.sh) > "$work/output" 2>&1 || status=$?
    if [[ "$status" != "$1" ]]; then
        printf '预期退出码 %s，实际 %s\n%s\n' "$1" "$status" "$(< "$work/output")" >&2
        exit 1
    fi
    [[ -z "$(/bin/ls -A "$work/temp")" ]]
    [[ ! -e "$TEST_RECORD/container" ]]
    [[ "$(< "$repo/user image.tar")" == 'image fixture' ]]
    [[ "$(< "$repo/user bmc")" == $'#!/bin/sh\nexit 0' ]]
    [[ "$(< "$repo/bin/keep")" == 'user runtime' ]]
    [[ "$(< "$repo/go.mod")" == 'go 1.25.0' ]]
    [[ "$(/bin/ls -A "$repo")" == $'bin\ngo.mod\nscripts\ntools\nuser bmc\nuser image.tar' ]]
}

# 临时副本排除非构建目录，但保留真实输入，修改副本不能影响宿主。
mkdir -p "$repo/.git" "$repo/tmp" "$repo/example/ansible-docker/artifacts" \
    "$repo/integration/testdata"
for path in .git tmp example/ansible-docker/artifacts; do
    printf 'excluded\n' > "$repo/$path/sentinel"
done
for path in main.go go.sum integration/testdata/fixture scripts/fixture bin/runc example/keep; do
    printf 'source fixture\n' > "$repo/$path"
done
printf 'user runtime\n' > "$repo/bin/runc"
for platform in Linux Darwin; do
    status=0
    (cd "$repo" && TEST_SOURCE_FILTER=1 TEST_EXISTING_RUNC=1 TEST_OS=$platform BMC_BIN= /bin/bash scripts/test-integration.sh) > "$work/output" 2>&1 || status=$?
    [[ "$status" == 0 ]] || { /bin/cat "$work/output"; exit 1; }
    [[ "$(< "$repo/integration/testdata/fixture")" == 'source fixture' ]]
    [[ -z "$(/bin/ls -A "$work/temp")" && ! -e "$TEST_RECORD/container" ]]
done
rm -rf "$repo/.git" "$repo/tmp" "$repo/example" "$repo/integration"
rm "$repo/main.go" "$repo/go.sum" "$repo/scripts/fixture" "$repo/bin/runc"

# 非 CI 保留原默认值，CI 不覆盖调用方设置，也不新增未设置的变量。
run 0
printf '%s\n' sum.golang.google.cn https://goproxy.cn,direct \
    /tmp/gocache/go-mod /tmp/gocache/go-mod /tmp/gocache/go-cache > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/go-env"
GITHUB_ACTIONS=false GOSUMDB=custom GOPROXY=custom GOPATH=custom GOMODCACHE=custom GOCACHE=custom run 0
printf '%s\n' custom custom custom custom custom > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/go-env"
GITHUB_ACTIONS=true GOSUMDB=original-sum GOPROXY=original-proxy GOPATH='/home/runner/go path' \
    GOMODCACHE='/home/runner/module cache' GOCACHE='/home/runner/build cache' run 0
printf '%s\n' original-sum original-proxy '/home/runner/go path' \
    '/home/runner/module cache' '/home/runner/build cache' > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/go-env"
GITHUB_ACTIONS=true GOSUMDB= GOPROXY= GOPATH= GOMODCACHE= GOCACHE= run 0
printf '\n\n\n\n\n' > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/go-env"
rm -f "$TEST_RECORD/curl" "$TEST_RECORD/checksum" "$TEST_RECORD/go-build" "$TEST_RECORD/go-test"
GITHUB_ACTIONS=true BMC_BIN= GITHUB_RELEASE_PROXY_PREFIX= run 0
printf '%s\n' sum.golang.google.cn https://goproxy.cn,direct '<unset>' '<unset>' '<unset>' > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/go-env"
printf '%s\n' 0 linux > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/build-env"
grep -Fxq 'https://github.com/opencontainers/runc/releases/download/v1.6.1/runc.amd64' "$TEST_RECORD/curl"
grep -Fq '6365b6142b042ad76e8bee7e9d2e55713f6ff67e7a764590257fc70b1a63fac8  ' "$TEST_RECORD/checksum"
grep -Fxq 'cmd/bmc/main.go' "$TEST_RECORD/go-build"
grep -Fxq './integration' "$TEST_RECORD/go-test"

# 同一份 heredoc 包含构建和测试，并实际在临时副本执行。
run 0
[[ -s "$TEST_RECORD/linux-heredoc" ]] || { printf 'Linux 未通过 heredoc 执行\n' >&2; exit 1; }
grep -q 'go build' "$TEST_RECORD/linux-heredoc"
grep -q 'go test' "$TEST_RECORD/linux-heredoc"
printf '%s\n' test -tags=integration -v -count=1 -timeout=600s ./integration > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/go-test"
printf '%s\n' "$repo/user bmc" "$repo/user image.tar" > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/env"
[[ ! -e "$TEST_RECORD/docker" ]]
TEST_UID=1000 run 1
grep -q root "$work/output"
TEST_GO_STATUS=23 run 23
# 打包或解包失败都必须停止测试，并清理临时副本。
for mode in -cf -xf; do
    rm -f "$TEST_RECORD/go-test"
    TEST_TAR_FAIL_MODE=$mode run 39
    [[ ! -e "$TEST_RECORD/go-test" ]]
done
TEST_SIGNAL=test run 143
[[ -e "$TEST_RECORD/survived-signal" && -e "$TEST_RECORD/test-cleanup" ]]
grep -q '正在等待测试正常结束' "$work/output"
TEST_SIGNAL=test TEST_SIGNAL_NAME=INT run 130
[[ -e "$TEST_RECORD/survived-signal" && -e "$TEST_RECORD/test-cleanup" ]]
grep -q '正在等待测试正常结束' "$work/output"
BMC_BIN='./missing' run 1
IMAGE_TAR='./missing' run 1
chmod -x "$repo/user bmc"
run 1
chmod +x "$repo/user bmc"

BMC_BIN= run 0
printf '%s\n' 0 linux > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/build-env"
grep -Fxq 'cmd/bmc/main.go' "$TEST_RECORD/go-build"
grep -Fq 'v1.6.1/runc.amd64' "$TEST_RECORD/curl"
grep -Fq '6365b6142b042ad76e8bee7e9d2e55713f6ff67e7a764590257fc70b1a63fac8  ' "$TEST_RECORD/checksum"
TEST_ARCH=arm64 BMC_BIN= run 0
grep -Fq 'ee5749fa3e7478e8579c4c74db8d83f1a3636ce89f9527a83b573b468ab6eca5  ' "$TEST_RECORD/checksum"
TEST_ARCH=other BMC_BIN= run 1
TEST_CURL_STATUS=27 BMC_BIN= run 1
TEST_CHECKSUM_STATUS=28 BMC_BIN= run 1
TEST_FAIL_COMMAND=build TEST_GO_STATUS=24 BMC_BIN= run 24
TEST_SIGNAL=build BMC_BIN= run 143
[[ -e "$TEST_RECORD/survived-signal" && -e "$TEST_RECORD/test-cleanup" ]]

# 默认入口必须准备全部真实发行版，手工单镜像模式不启用矩阵。
TEST_EXPECT_DISTROS=1 IMAGE_TAR= run 0
run 0
[[ -z "$(< "$TEST_RECORD/distro-env")" ]]
IMAGE_TAR= run 0
TEST_PULL_STATUS=29 IMAGE_TAR= run 29
TEST_SIGNAL=pull IMAGE_TAR= run 143
sleep 0.5
[[ ! -e "$TEST_RECORD/survived-signal" ]]
# 隔离 PATH，确保缺失依赖时不会借用宿主工具。
mkdir "$work/minimal"
for tool in dirname uname id mktemp rm bash; do ln -s "$(command -v "$tool")" "$work/minimal/$tool"; done
PATH="$work/minimal" run 1
grep -q go "$work/output"

# Linux 和 Darwin 构建都不依赖 jq，也不安装额外软件包。
without_jq="$work/without-jq"
mkdir "$without_jq"
for tool in dirname uname id mktemp rm bash go cp tar mkdir curl sha256sum awk cat chmod ln stat apt-get docker; do
    ln -s "$(command -v "$tool")" "$without_jq/$tool"
done
for platform in Linux Darwin; do
    PATH="$without_jq" TEST_OS=$platform BMC_BIN= run 0
    [[ ! -e "$TEST_RECORD/apt-get" ]]
done

# Darwin 只读挂载源码及镜像，无镜像构建、Docker socket 或宿主二进制。
export TEST_OS=Darwin
run 1
grep -q BMC_BIN "$work/output"
export BMC_BIN=
rm -f "$TEST_RECORD/docker"
run 0
cmp "$TEST_RECORD/linux-heredoc" "$TEST_RECORD/darwin-heredoc"
for argument in --privileged --user 0:0 --rm -i "${DOCKER_REGISTRY:-docker.1ms.run}/library/golang:1.25.0"; do
    grep -Fxq -- "$argument" "$TEST_RECORD/docker"
done
grep -Fxq "type=bind,src=$repo,dst=/src,readonly" "$TEST_RECORD/docker"
grep -Fxq "type=bind,src=$repo/user image.tar,dst=/image.tar,readonly" "$TEST_RECORD/docker"
grep -A 1 -Fx -- -v "$TEST_RECORD/docker" | grep -Fxq 'bmc-go-cache:/tmp/gocache'
! grep -Fq "$repo/tmp/gocache" "$TEST_RECORD/docker"
printf '%s\n' /tmp/gocache/go-mod /tmp/gocache/go-cache > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/cache-env"
! grep -Eq 'docker.sock|^build$|--target|bmc-integration:local' "$TEST_RECORD/docker"
[[ "$(grep -c '^rm$' "$TEST_RECORD/docker")" == 1 ]]
TEST_RUN_STATUS=31 run 31
TEST_GO_STATUS=32 run 32
TEST_SIGNAL=test run 143
sleep 0.5
[[ ! -e "$TEST_RECORD/survived-signal" ]]
TEST_DOCKER_INFO_STATUS=37 run 37
IMAGE_TAR= run 0
# 两个平台的默认、自定义和空仓库值都用于完整的 pull/save 参数。
for TEST_OS in Linux Darwin; do
    TEST_FAIL_IMAGE=debian:13 TEST_PULL_STATUS=34 BMC_BIN= IMAGE_TAR= run 34
    ! grep -Fxq "${DOCKER_REGISTRY:-docker.1ms.run}/library/golang:1.25.0" "$TEST_RECORD/docker"
    TEST_FAIL_IMAGE=ubuntu:26.04 TEST_SAVE_STATUS=35 BMC_BIN= IMAGE_TAR= run 35
    ! grep -Fxq "${DOCKER_REGISTRY:-docker.1ms.run}/library/golang:1.25.0" "$TEST_RECORD/docker"
    for registry in default docker.io '' docker.1ms.run/ registry.example:5000///; do
        if [[ "$registry" == default ]]; then
            unset DOCKER_REGISTRY
        else
            export DOCKER_REGISTRY=$registry
        fi
        expected_registry=${DOCKER_REGISTRY:-docker.1ms.run}
        while [[ "$expected_registry" == */ ]]; do expected_registry=${expected_registry%/}; done
        image="$expected_registry/library/alpine:3.20.3"
        TEST_EXPECT_DISTROS=1 BMC_BIN= IMAGE_TAR= run 0
        [[ "$(grep -c '^pull$' "$TEST_RECORD/docker")" == 6 ]]
        [[ "$(grep -c '^save$' "$TEST_RECORD/docker")" == 6 ]]
        TEST_KEEP_IMAGES=1 TEST_EXPECT_DISTROS=1 BMC_BIN= IMAGE_TAR= run 0
        [[ ! -e "$TEST_RECORD/docker-pull" && ! -e "$TEST_RECORD/docker-save" ]]
        TEST_KEEP_IMAGES=1 TEST_IMAGE_ID=2 TEST_EXPECT_DISTROS=1 BMC_BIN= IMAGE_TAR= run 0
        [[ ! -e "$TEST_RECORD/docker-pull" ]]
        [[ "$(grep -c '^save$' "$TEST_RECORD/docker")" == 6 ]]
        TEST_EXPECT_DISTROS=1 BMC_BIN= IMAGE_TAR= run 0
        for tag in alpine:3.20.3 rockylinux:9 rockylinux:10 debian:13 alpine:edge ubuntu:26.04; do
            [[ "$(grep -Fxc "${image%alpine:3.20.3}$tag" "$TEST_RECORD/docker")" == 4 ]] || {
                printf '镜像参数未使用规范化仓库：%s\n' "${image%alpine:3.20.3}$tag" >&2
                exit 1
            }
        done
        ! grep -Fq docker.sock "$TEST_RECORD/docker"
        BMC_BIN= run 0
        [[ -z "$(< "$TEST_RECORD/distro-env")" ]]
        [[ ! -e "$TEST_RECORD/docker-pull" && ! -e "$TEST_RECORD/docker-save" ]]
    done
done
unset DOCKER_REGISTRY

# Docker 边界必须显式转发用户配置，不能依赖宿主继承。
for value in custom ''; do
    GITHUB_ACTIONS=false GOSUMDB=$value GOPROXY=$value GOPATH=$value GOMODCACHE=$value GOCACHE=$value run 0
    printf '%s\n' "$value" "$value" "$value" "$value" "$value" > "$work/expected"
    cmp "$work/expected" "$TEST_RECORD/go-env"
    for variable in GITHUB_ACTIONS GOSUMDB GOPROXY GOPATH GOMODCACHE GOCACHE; do
        if [[ "$variable" == GITHUB_ACTIONS ]]; then expected_value=false; else expected_value=$value; fi
        grep -Fxq "$variable=$expected_value" "$TEST_RECORD/docker-run"
    done
done

# 两个平台的同一份 heredoc 都接收默认、自定义和显式为空的代理前缀。
for TEST_OS in Linux Darwin; do
    for prefix in default 'https://proxy.example/releases/' ''; do
        if [[ "$prefix" == default ]]; then
            unset GITHUB_RELEASE_PROXY_PREFIX
            expected_prefix=https://gh-proxy.org/
        else
            export GITHUB_RELEASE_PROXY_PREFIX=$prefix
            expected_prefix=$prefix
        fi
        BMC_BIN= run 0
        printf '%s\n' --http1.1 --retry 5 --retry-all-errors --retry-delay 2 -fsSL --output bin/runc \
            "${expected_prefix}https://github.com/opencontainers/runc/releases/download/v1.6.1/runc.amd64" > "$work/expected"
        grep -Fxq "${expected_prefix}https://api.github.com/repos/opencontainers/runc/releases/tags/v1.6.1" "$TEST_RECORD/api-url"
        grep -Fxq "${expected_prefix}https://github.com/opencontainers/runc/releases/download/v1.6.1/runc.amd64" "$TEST_RECORD/curl"
        grep -Eq '/runc\.' "$TEST_RECORD/curl"
        grep -Fq '6365b6142b042ad76e8bee7e9d2e55713f6ff67e7a764590257fc70b1a63fac8  ' "$TEST_RECORD/checksum"
    done
done
rm -f "$TEST_RECORD/curl"
cp "$repo/bin/keep" "$repo/bin/runc"
TEST_EXISTING_RUNC=1 BMC_BIN= run 0
[[ ! -e "$TEST_RECORD/curl" ]] || { printf '已有 runc 不应被删掉后重新下载\n' >&2; exit 1; }
rm "$repo/bin/runc"
# 手工镜像和五发行版目录可以一起传入，两种平台都不能丢失。
mkdir "$work/user-distros"
for tag in rockylinux:9 rockylinux:10 debian:13 alpine:edge ubuntu:26.04; do
    printf 'saved %s\n' "$tag" > "$work/user-distros/${tag/:/-}.tar"
done
for TEST_OS in Linux Darwin; do
    TEST_EXPECT_DISTROS=1 BMC_DISTRO_IMAGES="$work/user-distros" run 0
    if [[ "$TEST_OS" == Darwin ]]; then
        grep -Fxq "type=bind,src=$work/user-distros,dst=/images,readonly" "$TEST_RECORD/docker-run"
        grep -Fxq "BMC_RUNC_CACHE_DIR=$BMC_RUNC_CACHE_DIR" "$TEST_RECORD/docker-run"
        grep -Fxq "bmc-runc-cache:$BMC_RUNC_CACHE_DIR" "$TEST_RECORD/docker-run"
    fi
done
export TEST_OS=Linux
BMC_DISTRO_IMAGES="$work/missing-distros" run 1
# 暖缓存仍检查摘要、类型、权限和路径链接，不能静默使用坏缓存。
IMAGE_TAR= run 0
archives=("$BMC_IMAGE_CACHE_DIR/"*.tar)
printf broken >> "${archives[0]}"
TEST_KEEP_IMAGES=1 IMAGE_TAR= run 1
grep -q '校验失败' "$work/output"
IMAGE_TAR= run 0
archives=("$BMC_IMAGE_CACHE_DIR/"*.tar)
chmod 666 "${archives[0]}"
TEST_KEEP_IMAGES=1 IMAGE_TAR= run 1
grep -q '其他用户写入' "$work/output"
IMAGE_TAR= run 0
archives=("$BMC_IMAGE_CACHE_DIR/"*.tar)
rm "${archives[0]}"
ln -s "$repo/user image.tar" "${archives[0]}"
TEST_KEEP_IMAGES=1 IMAGE_TAR= run 1
grep -q '符号链接' "$work/output"
IMAGE_TAR= run 0
rm -rf "$BMC_IMAGE_CACHE_DIR"
ln -s "$work/user-distros" "$BMC_IMAGE_CACHE_DIR"
TEST_KEEP_IMAGES=1 IMAGE_TAR= run 1
grep -q '符号链接' "$work/output"
rm "$BMC_IMAGE_CACHE_DIR"
TEST_SAVE_STATUS=35 TEST_FAIL_IMAGE=alpine:3.20.3 IMAGE_TAR= run 35
[[ -z "$(/bin/ls -A "$BMC_IMAGE_CACHE_DIR")" ]]
IMAGE_TAR= run 0
TEST_KEEP_IMAGES=1 TEST_IMAGE_ARCH=arm64 IMAGE_TAR= run 0
[[ ! -e "$TEST_RECORD/docker-pull" && "$(grep -c '^save$' "$TEST_RECORD/docker")" == 6 ]]
# 两个冷准备并发发布相同归档；结果完整且没有遗留临时文件。
rm -rf "$BMC_IMAGE_CACHE_DIR"
(cd "$repo"; TEST_SAVE_DELAY=0.05 IMAGE_TAR= BMC_BIN="$repo/user bmc" /bin/bash scripts/test-integration.sh) > "$work/concurrent-1" 2>&1 &
first=$!
(cd "$repo"; TEST_SAVE_DELAY=0.05 IMAGE_TAR= BMC_BIN="$repo/user bmc" /bin/bash scripts/test-integration.sh) > "$work/concurrent-2" 2>&1 &
second=$!
wait "$first" || { /bin/cat "$work/concurrent-1"; exit 1; }
wait "$second" || { /bin/cat "$work/concurrent-2"; exit 1; }
[[ "$(/bin/ls -A "$BMC_IMAGE_CACHE_DIR" | wc -l | tr -d ' ')" == 6 ]]
TEST_KEEP_IMAGES=1 IMAGE_TAR= run 0
[[ ! -e "$TEST_RECORD/docker-pull" && ! -e "$TEST_RECORD/docker-save" ]]
export TEST_OS=Other
run 1
printf '%s\n' '集成测试入口自检通过'

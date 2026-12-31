#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-build-test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/repo/scripts" "$work/bin"
cp "$root/scripts/build.sh" "$root/scripts/test.sh" "$root/scripts/test-integration.sh" "$root/scripts/faker-linux.sh" "$work/repo/scripts/"
export PATH="$work/bin:$PATH" RECORD="$work/record"
cat > "$work/bin/docker" <<'SH'
#!/bin/bash
printf '%s\n' "$GO_VERSION" "$@" > "$RECORD"
printf '%s\n' "$@" >> "$RECORD.images"
if [[ "$1" == build ]]; then
    printf '%s\t' "$@" >> "$RECORD.calls"
    printf '\n' >> "$RECORD.calls"
fi
exit "${DOCKER_STATUS:-0}"
SH
chmod +x "$work/bin/"*
printf 'module fixture\n\ngo 1.25.0\n' > "$work/repo/go.mod"
for version in 1.25.0 1.26.7; do
    printf 'module fixture\n\ngo %s\n' "$version" > "$work/repo/go.mod"
    GO_VERSION=wrong bash "$work/repo/scripts/build.sh" --print build-arm64
    printf '%s\n' "$version" buildx bake --print build-arm64 > "$work/expected"
    cmp "$work/expected" "$RECORD"
done
if DOCKER_STATUS=37 bash "$work/repo/scripts/build.sh"; then exit 1; else [[ $? == 37 ]]; fi
cat > "$work/bin/uname" <<'SH'
#!/bin/bash
printf 'Darwin\n'
SH
chmod +x "$work/bin/uname"
printf image > "$work/image.tar"
for version in 1.25.0 1.26.7; do
    printf 'module fixture\n\ngo %s\n' "$version" > "$work/repo/go.mod"
    for registry in default '' registry.example:5000 docker.io; do
        if [[ "$registry" == default ]]; then unset DOCKER_REGISTRY; else export DOCKER_REGISTRY=$registry; fi
        for script in test.sh test-integration.sh faker-linux.sh; do
            rm -f "$RECORD.images"
            IMAGE_TAR="$work/image.tar" BMC_BIN= GO_VERSION=wrong bash "$work/repo/scripts/$script"
            grep -Fxq "${DOCKER_REGISTRY:-docker.1ms.run}/library/golang:$version" "$RECORD.images"
        done
    done
done
cp "$root/Makefile" "$work/repo/"
for registry in default '' registry.example:5000 docker.io docker.1ms.run/ registry.example:5000///; do
    if [[ "$registry" == default ]]; then unset DOCKER_REGISTRY; else export DOCKER_REGISTRY=$registry; fi
    expected_registry=${DOCKER_REGISTRY:-docker.1ms.run}
    while [[ "$expected_registry" == */ ]]; do expected_registry=${expected_registry%/}; done
    rm -f "$RECORD.images" "$RECORD.calls"
    ALPINE_MIRROR=https://apk.example/alpine make -s -C "$work/repo" release VERSION=test CI_COMMIT_SHA=test CI_COMMIT_REF_NAME=test
    [[ "$(wc -l < "$RECORD.calls" | tr -d ' ')" == 2 ]]
    while IFS= read -r call; do
        printf '%s' "$call" | tr '\t' '\n' > "$work/call.args"
        grep -Fxq "DOCKER_REGISTRY=$expected_registry" "$work/call.args" || {
            printf 'release 构建缺少规范化镜像源：%s\n' "$expected_registry" >&2; exit 1;
        }
        grep -Fxq 'ALPINE_MIRROR=https://apk.example/alpine' "$work/call.args" || {
            printf 'release 构建缺少 ALPINE_MIRROR\n' >&2; exit 1;
        }
    done < "$RECORD.calls"
done
rm -f "$RECORD.calls"
DOCKER_REGISTRY=registry.example:5000/// ALPINE_MIRROR=https://apk.example/alpine make -s -C "$work/repo" builddemoimg
tr '\t' '\n' < "$RECORD.calls" > "$work/call.args"
grep -Fxq 'DOCKER_REGISTRY=registry.example:5000' "$work/call.args"
grep -Fxq 'ALPINE_MIRROR=https://apk.example/alpine' "$work/call.args"
unset DOCKER_REGISTRY
printf 'module fixture\n\ngo invalid\n' > "$work/repo/go.mod"
if bash "$work/repo/scripts/build.sh" > "$work/log" 2>&1; then exit 1; fi
grep -q go.mod "$work/log"
# 构建入口和 Make 保留显式空值，未设置时提供国内默认值。
cat > "$work/bin/docker" <<'SH'
#!/bin/bash
printf '%s\n' "$@" >> "$RECORD.args"
printf '%s\n' "${GOPROXY-<unset>}" "${GOSUMDB-<unset>}" \
    "${GITHUB_RELEASE_PROXY_PREFIX-<unset>}" "${ALPINE_MIRROR-<unset>}" > "$RECORD.env"
SH
printf 'module fixture\n\ngo 1.26.7\n' > "$work/repo/go.mod"
for entry in build bake release; do
    for value in default '' custom; do
        unset GOPROXY GOSUMDB GITHUB_RELEASE_PROXY_PREFIX ALPINE_MIRROR
        proxy=https://goproxy.cn,direct sum=sum.golang.google.cn prefix=https://gh-proxy.org/ alpine=https://mirrors.tuna.tsinghua.edu.cn/alpine
        if [[ "$value" != default ]]; then
            export GOPROXY=$value GOSUMDB=$value GITHUB_RELEASE_PROXY_PREFIX=$value
            proxy=$value sum=$value prefix=$value
            export ALPINE_MIRROR=https://mirror.example/alpine/
            alpine=$ALPINE_MIRROR
        fi
        if [[ "$entry" == build ]]; then
            bash "$work/repo/scripts/build.sh" --print
        else
            make -s -C "$work/repo" "$entry" VERSION=test CI_COMMIT_SHA=test CI_COMMIT_REF_NAME=test
        fi
        printf '%s\n' "$proxy" "$sum" "$prefix" "$alpine" > "$work/expected"
        cmp "$work/expected" "$RECORD.env"
    done
    if [[ "$entry" == build ]]; then
        if ALPINE_MIRROR= bash "$work/repo/scripts/build.sh" > "$work/log" 2>&1; then exit 1; fi
    else
        if ALPINE_MIRROR= make -s -C "$work/repo" "$entry" VERSION=test CI_COMMIT_SHA=test CI_COMMIT_REF_NAME=test > "$work/log" 2>&1; then exit 1; fi
    fi
    grep -q ALPINE_MIRROR "$work/log"
done
# release 的主 Dockerfile 必须收到全部参数。
make -s -C "$work/repo" release VERSION=test CI_COMMIT_SHA=test CI_COMMIT_REF_NAME=test
for variable in GOPROXY GOSUMDB GITHUB_RELEASE_PROXY_PREFIX ALPINE_MIRROR; do
    grep -q "^$variable=" "$RECORD.args"
done
# Alpine 配置直接执行 Dockerfile 中的 shell，检查尾斜杠和特殊字符不被当作代码。
! grep -q '^# syntax=' "$root/Dockerfile"
grep -Fxq 'FROM ${BMC_DOCKER_REGISTRY%/}/library/alpine:edge' "$root/Dockerfile"
grep -Fq 'ENV GOPROXY=${GOPROXY} GOSUMDB=${GOSUMDB}' "$root/Dockerfile"
grep -Fxq 'ARG ALPINE_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/alpine' "$root/Dockerfile"
mirror_run=$(awk '/^RUN .*ALPINE_MIRROR/ { printing=1 } printing { print; if ($0 !~ /\\$/) exit }' "$root/Dockerfile")
[[ -n "$mirror_run" ]]
mirror_run=${mirror_run#RUN }
mirror_run=${mirror_run//\/etc\/apk\/repositories/$work/repositories}
mirror_run=${mirror_run//\/tmp\/repositories/$work/repositories.new}
for alpine in https://dl-cdn.alpinelinux.org/alpine 'https://mirror.example/a&b|c/' 'https://mirror.example/$(touch forbidden)/'; do
    printf '%s\n' https://dl-cdn.alpinelinux.org/alpine/v3.22/main https://dl-cdn.alpinelinux.org/alpine/v3.22/community > "$work/repositories"
    ALPINE_MIRROR=$alpine /bin/sh -c "$mirror_run"
    printf '%s\n' "${alpine%/}/v3.22/main" "${alpine%/}/v3.22/community" > "$work/expected"
    cmp "$work/expected" "$work/repositories"
    [[ ! -e forbidden ]]
done
if ALPINE_MIRROR= /bin/sh -c "$mirror_run" > "$work/log" 2>&1; then exit 1; fi
grep -q ALPINE_MIRROR "$work/log"
printf '%s\n' 'Go 镜像构建测试通过'

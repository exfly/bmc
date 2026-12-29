#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/repo/scripts" "$work/bin"
cp "$root/scripts/build.sh" "$root/scripts/test.sh" "$root/scripts/test-integration.sh" "$root/scripts/faker-linux.sh" "$work/repo/scripts/"
export PATH="$work/bin:$PATH" RECORD="$work/record"
cat > "$work/bin/docker" <<'SH'
#!/bin/bash
printf '%s\n' "$GO_VERSION" "$@" > "$RECORD"
printf '%s\n' "$@" >> "$RECORD.images"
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
for registry in default '' registry.example:5000 docker.io; do
    if [[ "$registry" == default ]]; then unset DOCKER_REGISTRY; else export DOCKER_REGISTRY=$registry; fi
    rm -f "$RECORD.images"
    make -s -C "$work/repo" release VERSION=test CI_COMMIT_SHA=test CI_COMMIT_REF_NAME=test
    grep -Fxq "DOCKER_REGISTRY=${DOCKER_REGISTRY:-docker.1ms.run}" "$RECORD.images" || {
        printf 'release 缺少镜像源参数：%s\n' "${DOCKER_REGISTRY:-docker.1ms.run}" >&2
        exit 1
    }
done
printf 'module fixture\n\ngo invalid\n' > "$work/repo/go.mod"
if bash "$work/repo/scripts/build.sh" > "$work/log" 2>&1; then exit 1; fi
grep -q go.mod "$work/log"
printf '%s\n' 'Go 镜像构建测试通过'

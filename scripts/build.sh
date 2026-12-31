#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
GO_VERSION=$(awk '$1 == "go" { print $2 }' "$root/go.mod")
[[ "$GO_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'go.mod 的 Go 版本必须是完整版本号\n' >&2; exit 1; }
export GO_VERSION
export DOCKER_REGISTRY=${DOCKER_REGISTRY:-docker.1ms.run}
while [[ "$DOCKER_REGISTRY" == */ ]]; do DOCKER_REGISTRY=${DOCKER_REGISTRY%/}; done
export GOPROXY=${GOPROXY-https://goproxy.cn,direct}
export GOSUMDB=${GOSUMDB-sum.golang.google.cn}
export GITHUB_RELEASE_PROXY_PREFIX=${GITHUB_RELEASE_PROXY_PREFIX-https://gh-proxy.org/}
export ALPINE_MIRROR=${ALPINE_MIRROR-https://mirrors.tuna.tsinghua.edu.cn/alpine}
[[ -n "$ALPINE_MIRROR" ]] || { printf 'ALPINE_MIRROR 不能为空\n' >&2; exit 1; }
cd "$root"
exec docker buildx bake "$@"

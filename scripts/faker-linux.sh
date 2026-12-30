#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
go_version=$(awk '$1 == "go" { print $2 }' "$root/go.mod")
[[ "$go_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'go.mod 的 Go 版本必须是完整版本号\n' >&2; exit 1; }
registry=${DOCKER_REGISTRY:-docker.1ms.run}
while [[ "$registry" == */ ]]; do registry=${registry%/}; done
if [[ "$#" == 0 ]]; then set -- bash; fi
exec docker run --rm -it --privileged --user 0:0 \
    --mount "type=bind,src=$root,dst=/src" -w /src \
    -v bmc-linux-bin:/src/bin \
    -v bmc-go-cache:/tmp/gocache \
    -e "GOSUMDB=${GOSUMDB-sum.golang.google.cn}" -e "GOPROXY=${GOPROXY-https://goproxy.cn,direct}" \
    -e "GOPATH=${GOPATH-/tmp/gocache/go-mod}" -e "GOMODCACHE=${GOMODCACHE-/tmp/gocache/go-mod}" \
    -e "GOCACHE=${GOCACHE-/tmp/gocache/go-cache}" -e CGO_ENABLED=0 \
    -e "GITHUB_RELEASE_PROXY_PREFIX=${GITHUB_RELEASE_PROXY_PREFIX-https://gh-proxy.org/}" \
    "$registry/library/golang:$go_version" bash -c '
set -euo pipefail
bash scripts/download-runc.sh "$(go env GOARCH)"
exec "$@"
' bash "$@"

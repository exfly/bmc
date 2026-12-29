#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
go_version=$(awk '$1 == "go" { print $2 }' "$root/go.mod")
[[ "$go_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'go.mod 的 Go 版本必须是完整版本号\n' >&2; exit 1; }
if [[ "$#" == 0 ]]; then set -- bash; fi
exec docker run --rm -it --privileged --user 0:0 \
    --mount "type=bind,src=$root,dst=/src" -w /src \
    -v bmc-linux-bin:/src/bin \
    -v bmc-go-cache:/tmp/gocache \
    -e GOSUMDB=sum.golang.google.cn -e GOPROXY=https://goproxy.cn,direct \
    -e GOPATH=/tmp/gocache/go-mod -e GOMODCACHE=/tmp/gocache/go-mod \
    -e GOCACHE=/tmp/gocache/go-cache -e CGO_ENABLED=0 \
    -e "GITHUB_RELEASE_PROXY_PREFIX=${GITHUB_RELEASE_PROXY_PREFIX-https://gh-proxy.org/}" \
    "golang:$go_version" bash -c '
set -euo pipefail
command -v jq >/dev/null || { apt-get update && apt-get install -y --no-install-recommends jq; }
bash scripts/download-runc.sh "$(go env GOARCH)"
exec "$@"
' bash "$@"

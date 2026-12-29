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
arch=$(go env GOARCH)
case "$arch" in
    amd64) checksum=6365b6142b042ad76e8bee7e9d2e55713f6ff67e7a764590257fc70b1a63fac8 ;;
    arm64) checksum=ee5749fa3e7478e8579c4c74db8d83f1a3636ce89f9527a83b573b468ab6eca5 ;;
    *) printf "[faker-linux] 不支持的 runc 架构：%s\n" "$arch" >&2; exit 1 ;;
esac
if [[ -e bin/runc || -L bin/runc ]]; then
    if ! printf "%s  bin/runc\n" "$checksum" | sha256sum -c -; then
        printf "[faker-linux] 已有 bin/runc 校验失败，需要 runc v1.6.1（%s）；文件未修改\n" "$arch" >&2
        exit 1
    fi
else
    printf "[faker-linux] 准备 runc v1.6.1（%s）\n" "$arch"
    mkdir -p bin
    temporary=$(mktemp bin/.runc.XXXXXX)
    trap '\''rm -f -- "$temporary"'\'' EXIT
    if ! curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 -fsSL --output "$temporary" \
        "${GITHUB_RELEASE_PROXY_PREFIX}https://github.com/opencontainers/runc/releases/download/v1.6.1/runc.$arch"; then
        printf "[faker-linux] runc 下载失败\n" >&2
        exit 1
    fi
    if ! printf "%s  %s\n" "$checksum" "$temporary" | sha256sum -c -; then
        printf "[faker-linux] runc 校验失败\n" >&2
        exit 1
    fi
    chmod +x "$temporary"
    if ! ln "$temporary" bin/runc; then
        printf "[faker-linux] runc 发布失败；已有目标未修改\n" >&2
        exit 1
    fi
    rm -f -- "$temporary"
    trap - EXIT
fi
exec "$@"
' bash "$@"

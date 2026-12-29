#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
GO_VERSION=$(awk '$1 == "go" { print $2 }' "$root/go.mod")
[[ "$GO_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'go.mod 的 Go 版本必须是完整版本号\n' >&2; exit 1; }
export GO_VERSION
cd "$root"
exec docker buildx bake "$@"

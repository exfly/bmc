#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../../.." && pwd -P)
temp_root=${TMPDIR:-/tmp}
if [[ -n "${CLAUDE_JOB_DIR:-}" ]]; then temp_root=$CLAUDE_JOB_DIR/tmp; fi
scratch=$(mktemp -d "$temp_root/ansible-cache-manifest.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
script=$(< "$repo/example/ansible-docker/package.sh")
script=${script%main \"\$@\"*}
eval "$script"
test_fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
reference_manifest() {
    local base=$1 item
    while IFS= read -r -d '' item; do
        printf '%s\0' "${item#"$base/"}"
        if [[ -d "$item" ]]; then printf 'directory\n'; else command shasum -a 256 < "$item" || return 1; fi
    done < <(find "$base" -mindepth 1 -print0 | LC_ALL=C sort -z)
}
shasum() {
    printf 'call\n' >> "$scratch/calls"
    case "${hash_failure:-}" in
        empty) return 73 ;;
        partial) command shasum "$@"; return 73 ;;
        *) command shasum "$@" ;;
    esac
}
tree="$scratch/products"
mkdir -p "$tree/empty" "$tree/space dir" "$tree/"$'line\nbreak' "$tree/back\\slash"
for name in 'space name' $'line\nbreak' 'back\slash' $'mixed \\name\n' '-option' Z a; do
    printf '%s\000payload\n' "$name" > "$tree/space dir/$name"
done
for ((i=0; i<140; i++)); do printf '%s' "$i" > "$tree/file-$i"; done
reference_manifest "$tree" > "$scratch/expected"
cache_manifest "$tree" > "$scratch/actual"
cmp -s "$scratch/expected" "$scratch/actual" || test_fail 'manifest 字节不兼容或路径排序错误'
printf changed > "$tree/space dir/space name"
cache_manifest "$tree" > "$scratch/changed"
if cmp -s "$scratch/actual" "$scratch/changed"; then test_fail '文件篡改未改变 manifest'; fi
reference_manifest "$tree" > "$scratch/expected"
cmp -s "$scratch/expected" "$scratch/changed" || test_fail '篡改后的摘要不兼容'
rmdir "$tree/empty"
cache_manifest "$tree" > "$scratch/changed-again"
if cmp -s "$scratch/changed" "$scratch/changed-again"; then test_fail '删除空目录未改变 manifest'; fi
for hash_failure in empty partial; do
    if cache_manifest "$tree" > "$scratch/failed"; then test_fail '摘要工具失败未返回失败'; fi
done
unset hash_failure
mkdir "$scratch/empty-tree" "$scratch/directories"
mkdir -p "$scratch/directories/empty/nested"
for tree in "$scratch/empty-tree" "$scratch/directories"; do
    reference_manifest "$tree" > "$scratch/expected"
    cache_manifest "$tree" > "$scratch/actual"
    cmp -s "$scratch/expected" "$scratch/actual" || test_fail '空树或纯目录 manifest 不兼容'
done
: > "$scratch/calls"
cache_manifest "$scratch/products" > "$scratch/actual"
[[ $(wc -l < "$scratch/calls") -le 4 ]] || test_fail '摘要仍逐文件启动进程，未批量处理'
printf 'PASS: package 缓存 manifest 字节、路径、篡改、失败及批量摘要检查\n'

#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../../.." && pwd -P)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/ansible-cache-input.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
script=$(< "$repo/example/ansible-docker/package.sh")
script=${script%main \"\$@\"*}
eval "$script"
test_fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
# 只替换外部 Docker；输入身份和整个源码摘要仍经过真实 cache_input。
docker() {
    case "$1 ${2:-}" in
        'context show') printf 'fixture\n' ;;
        'context inspect') printf 'fixture unix:///fixture.sock\n' ;;
        'buildx inspect') printf 'Name: fixture\nDriver: docker\nName: node\nEndpoint: fixture\nStatus: running\nBuildKit version: v1\n' ;;
        'info --format') case "$3" in *Architecture*) printf 'arm64\n' ;; *) printf 'daemon\n' ;; esac ;;
        'image inspect')
            if [[ "$*" == *RepoDigests* ]]; then local image=${!#}; printf '%s@sha256:%064d\n' "${image%:*}" 1
            else printf 'sha256:fixture linux arm64\n'; fi ;;
        'run --pull=never') printf 'go version go1.26.0 linux/arm64\n' ;;
        *) return 91 ;;
    esac
}
# 用原逐文件算法作为字节基准，不解析或重建 shasum 的文件名。
reference_input() {
    (find() { return 0; }; cache_input) || return 1
    command find -L "$project" \( -path "$project/.git" -o -path "$project/tmp" -o -path "$root/artifacts" \) -prune -o \( -type f -o -type l \) -print0 > "$work/reference-files" || return 1
    LC_ALL=C command sort -z "$work/reference-files" > "$work/reference-sorted" || return 1
    local item
    while IFS= read -r -d '' item; do
        printf '%s\0' "${item#"$project/"}"
        stat -c %a "$item" 2>/dev/null || stat -f %Lp "$item" || return 1
        if [[ -L "$item" ]]; then readlink "$item" || return 1; fi
        [[ -f "$item" ]] || return 1
        command shasum -a 256 "$item" || return 1
    done < "$work/reference-sorted"
}
stat() {
    printf '%s\n' "$#" >> "$scratch/stat-calls"
    [[ "$*" != *' -L '* && "$1" != -L ]] || test_fail 'stat 不能跟随链接'
    case "${tool_failure:-}" in
        stat) printf 'partial mode\n'; return 71 ;;
        fallback) if [[ "$1" == -c ]]; then printf 'partial GNU output\n'; return 71; fi ;;
    esac
    if [[ "${stat_style:-bsd}" == gnu && "${tool_failure:-}" != fallback ]]; then command gstat "$@"
    elif [[ "$1" == -c ]]; then return 1
    else /usr/bin/stat "$@"; fi
}
shasum() {
    printf '%s\n' "$#" >> "$scratch/hash-calls"
    case "${tool_failure:-}" in
        hash) return 72 ;;
        hash-partial) command shasum "$@"; return 72 ;;
        *) command shasum "$@" ;;
    esac
}
readlink() {
    [[ -L "$1" ]] || test_fail 'readlink 只能处理链接'
    printf 'call\n' >> "$scratch/link-calls"
    [[ "${tool_failure:-}" != readlink ]] || return 73
    command readlink "$@"
}
find() {
    command find "$@" || return 1
    if [[ "${inject_fifo:-0}" == 1 ]]; then printf '%s\0' "$project/!fifo-link"; fi
    [[ "${tool_failure:-}" != find ]] || return 74
}
sort() {
    command sort "$@" || return 1
    [[ "${tool_failure:-}" != sort ]] || return 75
}
arch=arm64 version=fixture checksum=fixture key_checksum=fixture registry=fixture
unset BMC_DOCKER_REGISTRY DOCKER_HOST BUILDX_BAKE_FILE BUILDX_BAKE_FILE_SEPARATOR BUILDX_BAKE_PATH_SEPARATOR
work="$scratch/work"
mkdir "$work"
if [[ "${1:-}" == --benchmark ]]; then
    project=$repo root="$repo/example/ansible-docker"
    TIMEFORMAT='%3R'
    for i in 1 2 3; do time cache_input > "$scratch/benchmark-input"; done
    exit 0
fi
project="$scratch/project" root="$scratch/project/example/ansible-docker"
mkdir -p "$root/artifacts" "$project/.git" "$project/tmp" "$project/assets/tmp"
printf 'module fixture\ngo 1.26.0\n' > "$project/go.mod"
printf ignored > "$root/artifacts/ignored"
printf ignored > "$project/.git/ignored"
printf ignored > "$project/tmp/ignored"
printf embedded > "$project/assets/tmp/embedded"
for name in 'space name' $'line\nbreak' 'back\slash' $'mixed \\name\n' '-option' Z a; do
    printf '%s\000payload\n' "$name" > "$project/$name"
done
for ((i=0; i<140; i++)); do printf '%s' "$i" > "$project/file-$i"; done
chmod 0751 "$project/file-0"
chmod 0640 "$project/file-1"
ln -s 'file-0' "$project/link"
ln -s $'line\nbreak' "$project/line-link"
ln -s assets "$project/directory-link"
batch_failure=0
for stat_style in bsd gnu; do
    reference_input > "$scratch/expected"
    : > "$scratch/stat-calls"; : > "$scratch/hash-calls"; : > "$scratch/link-calls"
    cache_input > "$scratch/actual"
    cmp -s "$scratch/expected" "$scratch/actual" || test_fail "$stat_style 完整输入字节不兼容"
    expected_key=$(command shasum -a 256 < "$scratch/expected")
    actual_key=$(command shasum -a 256 < "$scratch/actual")
    [[ "$expected_key" == "$actual_key" ]] || test_fail 'cache key 不兼容'
    [[ $(wc -l < "$scratch/hash-calls") -eq 3 ]] || batch_failure=1
    [[ $(wc -l < "$scratch/stat-calls") -le 6 ]] || batch_failure=1
    while read -r count; do [[ "$count" -le 67 ]] || test_fail '摘要批次超过 64 路径'; done < "$scratch/hash-calls"
    while read -r count; do [[ "$count" -le 66 ]] || test_fail 'stat 批次超过 64 路径'; done < "$scratch/stat-calls"
    [[ $(wc -l < "$scratch/link-calls") -eq 2 ]] || test_fail 'readlink 调用数错误'
done
tool_failure=fallback cache_input > "$scratch/actual"
stat_style=bsd reference_input > "$scratch/expected"
cmp -s "$scratch/expected" "$scratch/actual" || batch_failure=1
for tool_failure in stat hash hash-partial readlink find sort; do
    if cache_input > "$scratch/failed" 2> "$scratch/error"; then test_fail "$tool_failure 失败未返回失败"; fi
done
unset tool_failure
cache_input > "$scratch/before-mode"
chmod 0700 "$project/file-0"
cache_input > "$scratch/after-mode"
if cmp -s "$scratch/before-mode" "$scratch/after-mode"; then test_fail '权限变化未改变输入'; fi
# 调用者已有的描述符必须继续可用。
{
    cache_input > "$scratch/actual"
    IFS= read -r fd3 <&3; IFS= read -r fd4 <&4
    [[ "$fd3" == caller3 && "$fd4" == caller4 ]] || test_fail '覆盖调用者描述符'
} 3<<< caller3 4<<< caller4
ln -s missing "$project/broken-link"
if cache_input > "$scratch/failed" 2> "$scratch/error"; then test_fail '失效链接未返回失败'; fi
rm "$project/broken-link"
mkfifo "$scratch/fifo"
ln -s "$scratch/fifo" "$project/!fifo-link"
inject_fifo=1
: > "$scratch/hash-calls"
if cache_input > "$scratch/failed" 2> "$scratch/error"; then test_fail 'FIFO 链接未返回失败'; fi
[[ ! -s "$scratch/hash-calls" ]] || batch_failure=1
[[ "$batch_failure" == 0 ]] || test_fail '未分批处理、GNU 部分输出混入结果，或普通文件检查晚于摘要'
printf 'PASS: cache_input 字节、批量、GNU/BSD、链接、权限及工具失败\n'

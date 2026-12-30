#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/../../.." && pwd -P)
temp_root=${TMPDIR:-/tmp}
if [[ -n "${CLAUDE_JOB_DIR:-}" ]]; then temp_root=$CLAUDE_JOB_DIR/tmp; fi
scratch=$(mktemp -d "$temp_root/ansible-cache-tree.XXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
# 直接执行正式函数，不运行构建、下载和摘要检查。
script=$(< "$repo/example/ansible-docker/package.sh")
script=${script%main \"\$@\"*}
eval "$script"
test_fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
find() {
    case "${find_failure:-}" in
        empty) return 73 ;;
        partial) "$find_binary" "$@"; return 73 ;;
        *) "$find_binary" "$@" ;;
    esac
}
accept() {
    (check_cache_tree "$1") > "$scratch/output" 2>&1 || { /bin/cat "$scratch/output"; test_fail "$2"; }
}
reject() {
    if (check_cache_tree "$1") > "$scratch/output" 2>&1; then test_fail "$2"; fi
    grep -Fq "$3" "$scratch/output" || { /bin/cat "$scratch/output"; test_fail "$2 错误信息不匹配"; }
}
for find_binary in /usr/bin/find "$(command -v gfind || true)"; do
    [[ -n "$find_binary" ]] || continue
    printf '检查缓存元数据：%s\n' "$find_binary"
    tree="$scratch/cache"
    (umask 077; mkdir -p "$tree/current-key" "$tree/other key/"$'line\nbreak'; printf data > "$tree/other key/"$'line\nbreak/file \t\n')
    file="$tree/other key/"$'line\nbreak/file \t\n'
    accept "$tree" '安全缓存被拒绝'
    USER=not-the-effective-user accept "$tree" '所有权检查使用了登录用户名'
    chmod 4700 "$file"
    accept "$tree" '仅用户可访问的特殊权限被拒绝'
    chmod 600 "$file"
    for target in "$tree" "$tree/other key" "$file"; do
        for mode in 010 020 040 001 002 004; do
            printf -v permissions '%o' "$((0700 | 8#$mode))"
            chmod "$permissions" "$target"
            reject "$tree" '遗漏全树 group/other 权限' 'package 缓存权限必须仅允许当前用户访问'
            chmod go-rwx "$target"
        done
    done
    for target in "$file" "$tree/current-key" "$scratch/missing"; do
        ln -s "$target" "$tree/other key/link"
        reject "$tree" '缓存符号链接未拒绝' 'package 缓存必须是当前用户的普通文件或目录，不能是符号链接'
        rm "$tree/other key/link"
    done
    ln -s "$tree" "$scratch/root-link"
    reject "$scratch/root-link" '缓存根符号链接未拒绝' 'package 缓存必须是当前用户的普通文件或目录，不能是符号链接'
    rm "$scratch/root-link"
    (umask 077; mkfifo "$tree/other key/fifo")
    reject "$tree" '缓存 FIFO 未拒绝' 'package 缓存必须是当前用户的普通文件或目录，不能是符号链接'
    rm "$tree/other key/fifo"
    if [[ $EUID -eq 0 ]]; then
        touch "$tree/other key/foreign"
        chown 1 "$tree/other key/foreign"
        reject "$tree" '其他 UID 文件未拒绝' 'package 缓存必须是当前用户的普通文件或目录，不能是符号链接'
        rm "$tree/other key/foreign"
    else
        [[ ! -O /usr/bin/true && -f /usr/bin/true && ! -L /usr/bin/true ]] || test_fail '缺少其他 UID 的普通文件测试材料'
        reject /usr/bin/true '其他 UID 文件未拒绝' 'package 缓存必须是当前用户的普通文件或目录，不能是符号链接'
    fi
    for find_failure in empty partial; do
        reject "$tree" 'find 失败未报告' 'package 缓存'
    done
    unset find_failure
    rm -rf "$tree"
done
printf 'PASS: package 缓存树元数据检查\n'

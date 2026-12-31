#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fail() { [[ ! -f "$work/output" ]] || cat "$work/output" >&2; printf 'FAIL: %s\n' "$*" >&2; exit 1; }
# 执行正式任务的 shell，只替换目标目录和系统元数据命令。
active=false shell=false
while IFS= read -r line; do
    if [[ "$line" == '    - name: 安装静态二进制，比较内容而非 creates' ]]; then active=true; continue; fi
    if "$active"; then
        [[ "$line" != '    - name: '* ]] || break
        printf '%s\n' "$line" >> "$work/task"
        if [[ "$line" == '      ansible.builtin.shell: |' ]]; then shell=true; continue; fi
        if "$shell"; then
            if [[ "$line" == '        '* ]]; then
                line=${line#        }
                printf '%s\n' "${line//\/usr\/local\/bin/\$DEST}" >> "$work/install.sh"
            else
                shell=false
            fi
        fi
    fi
done < "$root/example/ansible-docker/install.yaml"
[[ -s "$work/install.sh" ]] || fail '安装二进制仍逐项调用模块，缺少合并 shell'
! grep -Eq '^      loop:|sha256|checksum' "$work/task" || fail '合并任务仍有模块循环或安装期 hash'
grep -Fq 'chdir: "{{ docker_payload }}/docker"' "$work/task" || fail '未使用支持空白路径的材料目录'
grep -Fq 'executable: /bin/bash' "$work/task" || fail '未指定 Bash'
grep -Fq 'register: docker_installed' "$work/task" || fail '未记录安装结果'
grep -Fq "changed_when: \"'updated' in docker_installed.stdout_lines\"" "$work/task" || fail 'changed 条件不精确'
grep -Fq 'notify: 重启 Docker' "$work/task" || fail '遗漏重启通知'
if [[ "${1:-}" == --real ]]; then
    [[ $(uname -s) == Linux ]] || fail '真实 install 测试需要 Linux'
    export DEST="$work/destination with spaces"
    mkdir -p "$DEST" "$work/payload" "$work/bin"
    binaries=(containerd containerd-shim-runc-v2 ctr docker docker-init docker-proxy dockerd runc)
    # 只移除 root 属主参数，复制仍由真实 GNU install 完成，普通用户也能运行。
    cat > "$work/bin/install" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$*" == '-o root -g root -m 0755 -- '* ]] || exit 91
if [[ "${9}" != "$DEST/${8}" ]]; then
    [[ $(stat -c %a "${9%/*}") == 700 ]] || exit 93
    [[ $(stat -c %d "${9%/*}") == "$(stat -c %d "$DEST")" ]] || exit 94
fi
status=0
/usr/bin/install -m 0755 -- "${8}" "${9}" || status=$?
if [[ "$status" -ne 0 ]]; then
    stat -c %s "${9}" > "$WRITE_SIZE"
    exit "$status"
fi
if [[ -n "${RACE:-}" ]]; then
    rm -f -- "$DEST/containerd"
    if [[ "$RACE" == directory ]]; then mkdir "$DEST/containerd"; else ln -s "$SENTINEL" "$DEST/containerd"; fi
fi
SH
    chmod +x "$work/bin/install"
    export PATH="$work/bin:$PATH"
    cd "$work/payload"
    for binary in "${binaries[@]}"; do
        printf 'old %s\n' "$binary" > "$DEST/$binary"
        printf 'new %s\n' "$binary" > "$binary"
    done
    cp "$DEST/containerd" "$work/old"
    export WRITE_SIZE="$work/write-size"
    dd if=/dev/zero of=containerd bs=32768 count=1 2>/dev/null
    status=0
    (ulimit -f 8; bash "$work/install.sh") > "$work/output" 2>&1 || status=$?
    [[ "$status" -eq 153 ]] || fail "真实 install 未因文件大小限制中断，退出码 $status"
    [[ $(< "$WRITE_SIZE") -gt 0 && $(< "$WRITE_SIZE") -lt 32768 ]] || fail '真实 install 未在写入途中失败'
    /usr/bin/cmp -s "$work/old" "$DEST/containerd" || fail "真实 install 写入中断破坏旧目标，退出码 $status"
    ! grep -Fxq updated "$work/output" || fail '写入失败仍报告 changed'
    [[ -z $(find "$DEST" -mindepth 1 -type d -print) ]] || fail '写入失败遗留临时目录'
    printf '%s\n' "真实 install 写入中断退出码 $status，旧目标不变"
    printf replacement > containerd
    bash "$work/install.sh" > "$work/output" 2>&1 || fail '真实 install 恢复失败'
    grep -Fxq updated "$work/output" || fail '真实 install 成功未报告 changed'
    for binary in "${binaries[@]}"; do
        /usr/bin/cmp -s "$binary" "$DEST/$binary" || fail "真实 install 内容错误 $binary"
        [[ $(stat -c %a "$DEST/$binary") == 755 ]] || fail "真实 install 模式错误 $binary"
    done
    [[ -z $(find "$DEST" -mindepth 1 -type d -print) ]] || fail '成功后遗留临时目录'
    for race in directory symlink; do
        printf changed >> containerd
        export SENTINEL="$work/sentinel"
        printf sentinel > "$SENTINEL"
        if RACE="$race" bash "$work/install.sh" > "$work/output" 2>&1; then fail "接受替换前目标竞争 $race"; fi
        [[ $(< "$SENTINEL") == sentinel ]] || fail '修改了竞争符号链接指向的文件'
        if [[ "$race" == directory ]]; then
            [[ -z $(find "$DEST/containerd" -mindepth 1 -print) ]] || fail '将二进制移进竞争目录'
            rmdir "$DEST/containerd"
        else
            [[ -L "$DEST/containerd" ]] || fail '覆盖了竞争符号链接'
            rm "$DEST/containerd"
        fi
        [[ -z $(find "$DEST" -mindepth 1 -type d -print) ]] || fail "竞争失败遗留临时目录 $race"
    done
    cp /bin/sh "$DEST/containerd"
    chmod 755 "$DEST/containerd"
    "$DEST/containerd" -c 'while :; do :; done' &
    running=$!
    trap 'kill "$running" 2>/dev/null || :; rm -rf -- "$work"' EXIT
    cp /usr/bin/true containerd
    kill -0 "$running" || fail '替换前旧进程已退出'
    bash "$work/install.sh" > "$work/output" 2>&1 || fail '无法替换运行中可执行文件'
    kill -0 "$running" || fail '替换中断了旧进程'
    "$DEST/containerd" || fail '替换后新程序无法执行'
    [[ -z $(find "$DEST" -mindepth 1 -type d -print) ]] || fail '运行中替换遗留临时目录'
    printf '%s\n' 'ansible-docker 二进制真实 install 测试通过'
    exit 0
fi
export DEST="$work/destination with spaces" RECORD="$work/record" METADATA="$work/metadata"
mkdir -p "$DEST" "$METADATA" "$work/payload with spaces/docker" "$work/bin"
# 正式 Linux shell 需要 mv -T，mock 使用宿主已有 GNU 工具，保留目录竞争检查。
gnu_mv=$(command -v mv)
if ! "$gnu_mv" --version 2>/dev/null | grep -Fq 'GNU coreutils'; then
    gnu_mv=$(command -v gmv || true)
fi
[[ -n "$gnu_mv" ]] && "$gnu_mv" --version 2>/dev/null | grep -Fq 'GNU coreutils' || fail '缺少用于二进制安装 mock 测试的 GNU mv 或 gmv'
ln -s "$gnu_mv" "$work/bin/mv"
binaries=(containerd containerd-shim-runc-v2 ctr docker docker-init docker-proxy dockerd runc)
for binary in "${binaries[@]}"; do printf 'fixture %s\n' "$binary" > "$work/payload with spaces/docker/$binary"; done
printf unexpected > "$work/payload with spaces/docker/unexpected"
cat > "$work/bin/install" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$*" == '-o root -g root -m 0755 -- '* ]] || exit 91
source=${8} destination=${9}
[[ "${FAIL_TOOL:-}" != install ]] || exit 42
printf '%s\n' "$source" >> "$RECORD"
cp "$source" "$destination"
chmod 755 "$destination"
printf '0:0:755\n' > "$METADATA/${destination##*/}"
SH
cat > "$work/bin/stat" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "${FAIL_TOOL:-}" != stat ]] || exit 42
[[ "$1" == '-c' && "$2" == '%u:%g:%a' && "$3" == -- ]] || exit 92
cat "$METADATA/${4##*/}"
SH
cat > "$work/bin/cmp" <<'SH'
#!/usr/bin/env bash
[[ "${FAIL_TOOL:-}" != cmp ]] || exit 42
exec /usr/bin/cmp "$@"
SH
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH"
cd "$work/payload with spaces/docker"
run() { : > "$RECORD"; bash "$work/install.sh" > "$work/output" 2>&1; }
run || fail '首次安装失败'
[[ $(wc -l < "$RECORD" | tr -d ' ') == 8 ]] || fail '没有恰好安装八个允许的二进制'
[[ ! -e "$DEST/unexpected" ]] || fail '安装了允许集合外的文件'
grep -Fxq updated "$work/output" || fail '首次安装没有报告 changed'
for binary in "${binaries[@]}"; do cmp -s "$binary" "$DEST/$binary" || fail "内容不一致 $binary"; done
run || fail '重复安装失败'
[[ ! -s "$RECORD" && ! -s "$work/output" ]] || fail '重复安装仍写入或报告 changed'
printf changed >> ctr
run || fail '单文件升级失败'
[[ "$(< "$RECORD")" == ctr ]] || fail '单文件变化改写了其他文件'
grep -Fxq updated "$work/output" || fail '单文件变化未报告 changed'
for metadata in 0:0:644 99:0:755 0:99:755; do
    printf '%s\n' "$metadata" > "$METADATA/docker"
    run || fail '权限或所有权修复失败'
    [[ "$(< "$RECORD")" == docker && "$(< "$METADATA/docker")" == 0:0:755 ]] || fail '权限或所有权未精确修复'
    grep -Fxq updated "$work/output" || fail '权限或所有权修复未报告 changed'
done
for tool in cmp stat install; do
    if [[ "$tool" == install ]]; then printf changed >> containerd; fi
    if FAIL_TOOL="$tool" run; then fail "忽略 $tool 失败"; fi
    ! grep -Fxq updated "$work/output" || fail "$tool 失败仍报告成功变更"
    [[ ! -s "$RECORD" ]] || fail "$tool 失败后继续安装"
done
run || fail '失败后无法恢复'
rm containerd
if run; then fail '接受缺少候选文件'; fi
[[ ! -s "$RECORD" ]] || fail '缺少候选文件仍写入'
ln -s "$DEST/containerd" containerd
if run; then fail '接受候选符号链接'; fi
[[ ! -s "$RECORD" ]] || fail '候选符号链接仍写入'
rm containerd
cp "$DEST/containerd" containerd
mv "$DEST/containerd" "$work/sentinel"
ln -s "$work/sentinel" "$DEST/containerd"
if run; then fail '覆盖目标符号链接'; fi
[[ ! -s "$RECORD" ]] || fail '目标符号链接仍写入'
cmp -s containerd "$work/sentinel" || fail '修改了符号链接指向的文件'
rm "$DEST/containerd"
mkdir "$DEST/containerd"
if run; then fail '接受目录类型的目标'; fi
[[ ! -s "$RECORD" ]] || fail '目录类型目标仍写入'
printf '%s\n' 'ansible-docker 二进制安装 mock 测试通过'

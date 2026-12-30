#!/usr/bin/env bash
set -euo pipefail
fail() { printf '[ansible-docker-ci] %s\n' "$*" >&2; exit 1; }
log() { printf '[ansible-docker-ci] %s\n' "$*"; }
[[ $# -eq 0 ]] || fail 'ci.sh 只接受零参数'
root=$(cd "$(dirname "$0")" && pwd -P)
vm=lima-rocky-10
case "$(uname -m)" in
    x86_64|amd64) arch=amd64; machine_expected=3e00 ;;
    aarch64|arm64) arch=arm64; machine_expected=b700 ;;
    *) fail '不支持的宿主架构' ;;
esac
log '预检 VM、共享目录和单个 Lima identity'
command -v limactl > /dev/null || fail '缺少 limactl'
vm_arch=$(limactl list "$vm" --format '{{.Arch}}') || fail "缺少已有 VM：$vm"
case "$vm_arch" in
    x86_64|amd64) vm_arch=amd64 ;;
    aarch64|arm64) vm_arch=arm64 ;;
    *) fail "不支持的 VM 架构：$vm_arch" ;;
esac
[[ "$arch" == "$vm_arch" ]] || fail "宿主与 VM 架构不匹配：$arch / $vm_arch"
for file in package.sh inventory.ini install.yaml; do
    [[ -f "$root/$file" && -r "$root/$file" ]] || fail "缺少文件：$file"
done
identity=$(limactl list "$vm" --format '{{.IdentityFile}}') || fail '无法查询 Lima identity'
[[ "$identity" == /* && "$identity" != *$'\n'* && -f "$identity" && ! -L "$identity" && -r "$identity" ]] || fail 'Lima identity 必须是单个可读普通文件'
limactl shell "$vm" test -d /mnt/bmc/example/ansible-docker || fail 'VM 缺少 /mnt/bmc 项目共享'
log '准备 bmc、RPM、runtime 和 Docker 离线包'
bash "$root/package.sh"

log '检查新生成的产物'
runtime="$root/artifacts/$arch/ansible-runtime-$arch.tar"
bmc="$root/artifacts/$arch/bmc-$arch"
bundle="$root/artifacts/$arch/docker-offline-29.9.3-$arch.tar.gz"
[[ -f "$runtime" && ! -L "$runtime" && -r "$runtime" ]] || fail "缺少普通 runtime 文件：$runtime"
command -v plutil > /dev/null || fail 'runtime 预检缺少平台工具 plutil'
tar -tf "$runtime" > /dev/null || fail 'runtime tar 归档损坏'
manifest=$(tar -xOf "$runtime" manifest.json) || fail 'runtime 缺少 manifest.json'
# macOS plutil 直接解析顶层数组会崩溃，包进对象后只读解析。
manifest="{\"manifest\":$manifest}"
[[ "$(printf '%s' "$manifest" | plutil -extract manifest raw -expect array -o - -)" == 1 ]] || fail 'runtime 必须包含单个 Docker save manifest'
config=$(printf '%s' "$manifest" | plutil -extract manifest.0.Config raw -expect string -o - -) || fail 'runtime manifest 缺少 config'
[[ "$config" =~ ^[a-zA-Z0-9][a-zA-Z0-9._/-]*$ && "/$config/" != *'/../'* ]] || fail 'runtime config 路径非法'
config=$(tar -xOf "$runtime" "$config") || fail 'runtime 缺少 config 文件'
[[ "$(printf '%s' "$config" | plutil -extract os raw -expect string -o - -)" == linux &&
   "$(printf '%s' "$config" | plutil -extract architecture raw -expect string -o - -)" == "$arch" ]] || fail "runtime config 必须是 Linux/$arch"
[[ -f "$bmc" && ! -L "$bmc" && -x "$bmc" ]] || fail "缺少可执行 bmc：$bmc"
[[ "$(od -An -tx1 -N6 "$bmc" | tr -d ' \n')" == 7f454c460201 &&
   "$(od -An -tx1 -j18 -N2 "$bmc" | tr -d ' \n')" == "$machine_expected" ]] || fail 'bmc 必须是对应架构的 Linux ELF'
[[ -f "$bundle" && ! -L "$bundle" && -r "$bundle" ]] || fail "缺少普通 Docker 离线包：$bundle"
tar -tzf "$bundle" > /dev/null || fail 'Docker 离线包损坏'

check_shared() {
    limactl shell "$vm" test -d /mnt/bmc/example/ansible-docker || fail 'VM 缺少 /mnt/bmc 项目共享'
    limactl shell "$vm" test -x "/mnt/bmc/example/ansible-docker/artifacts/$arch/bmc-$arch" || fail 'VM 项目共享中缺少 bmc'
    limactl shell "$vm" test -f "/mnt/bmc/example/ansible-docker/artifacts/$arch/ansible-runtime-$arch.tar" || fail 'VM 项目共享中缺少 runtime'
}
check_shared
log "停止已有 VM：$vm"
limactl stop "$vm"
log "启动已有 VM：$vm"
limactl start "$vm"
check_shared
vm_user=$(limactl shell "$vm" id -un)
[[ "$vm_user" =~ ^[a-z_][a-z0-9_-]*\$?$ ]] || fail 'VM SSH 用户名非法'

log '准备临时 SSH 凭据'
credentials=$(limactl shell "$vm" mktemp -d /tmp/ansible-docker-ssh.XXXXXX)
[[ "$credentials" =~ ^/tmp/ansible-docker-ssh\.[a-zA-Z0-9]+$ ]] || fail 'VM 返回的临时目录非法，拒绝使用'
cleanup() {
    local status=$?
    trap - EXIT
    if ! limactl shell "$vm" rm -f -- "$credentials/identity" "$credentials/hosts" ||
       ! limactl shell "$vm" rmdir -- "$credentials" ||
       ! limactl shell "$vm" test ! -e "$credentials/identity"; then
        printf '[ansible-docker-ci] 临时凭据清理失败：%s\n' "$credentials" >&2
        if [[ "$status" == 0 ]]; then status=1; fi
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# 仅复制本 VM 已授权的单个 identity，临时文件不进入项目共享。
limactl shell "$vm" bash -c 'umask 077; cat > "$1/identity"' bash "$credentials" < "$identity"
# 公钥通过可信 Lima 连接读取，不读取宿主 known_hosts，不使用 ssh-keyscan。
limactl shell "$vm" bash -c \
    'umask 077; test -s /etc/ssh/ssh_host_ed25519_key.pub; awk '\''{print "127.0.0.1 " $1 " " $2}'\'' /etc/ssh/ssh_host_ed25519_key.pub > "$1/hosts"' \
    bash "$credentials"

log '通过 bmc 中的 Ansible 安装 Docker'
limactl shell "$vm" sudo "/mnt/bmc/example/ansible-docker/artifacts/$arch/bmc-$arch" run --rm --network=host \
    --data-root /var/lib/bmc-ansible-docker \
    --mount type=bind,src=/mnt/bmc/example/ansible-docker,dst=/example,readonly \
    --mount "type=bind,src=$credentials,dst=/ssh,readonly" \
    "/mnt/bmc/example/ansible-docker/artifacts/$arch/ansible-runtime-$arch.tar" \
    ansible-playbook -i /example/inventory.ini /example/install.yaml -e "ansible_user=$vm_user"
log '检查 Docker 版本和服务'
limactl shell "$vm" sudo bash -c \
    'set -euo pipefail; /usr/local/bin/docker version; /usr/local/bin/docker --version | grep -F "29.9.3"; systemctl is-active docker; systemctl is-enabled docker'
log '完成'

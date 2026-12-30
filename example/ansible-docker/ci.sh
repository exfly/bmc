#!/usr/bin/env bash
set -Eeuo pipefail
stack_error() {
    local status=$1 frame=0
    printf '[ansible-docker-ci] 失败（退出码 %s）\n' "$status" >&2
    while caller "$frame" >&2; do frame=$((frame + 1)); done
    exit "$status"
}
trap 'stack_error "$?"' ERR
fail() { printf '[ansible-docker-ci] %s\n' "$*" >&2; stack_error 1; }
log() { printf '[ansible-docker-ci] %s\n' "$*"; }
[[ $# -eq 0 ]] || fail 'ci.sh 只接受零参数'
root=$(cd "$(dirname "$0")" && pwd -P)
vms=(lima-rocky-10 lima-ubuntu-26.04)
case "$(uname -m)" in
    x86_64|amd64) arch=amd64; rpm_arch=x86_64; machine_expected=3e00 ;;
    aarch64|arm64) arch=arm64; rpm_arch=aarch64; machine_expected=b700 ;;
    *) fail '不支持的宿主架构' ;;
esac

check_prerequisites() {
    log '预检 VM、共享目录和单个 Lima identity'
    command -v limactl > /dev/null || fail '缺少 limactl'
    for file in package.sh inventory.ini install.yaml tasks/ubuntu-dependencies.yaml tasks/rocky-dependencies.yaml; do
        [[ -f "$root/$file" && -r "$root/$file" ]] || fail "缺少文件：$file"
    done
    for vm in "${vms[@]}"; do
        vm_arch=$(limactl list "$vm" --format '{{.Arch}}') || fail "缺少已有 VM：$vm"
        case "$vm_arch" in
            x86_64|amd64) vm_arch=amd64 ;;
            aarch64|arm64) vm_arch=arm64 ;;
            *) fail "不支持的 VM 架构：$vm_arch" ;;
        esac
        [[ "$arch" == "$vm_arch" ]] || fail "宿主与 VM 架构不匹配：$arch / $vm_arch"
        identity=$(limactl list "$vm" --format '{{.IdentityFile}}') || fail '无法查询 Lima identity'
        [[ "$identity" == /* && "$identity" != *$'\n'* && -f "$identity" && ! -L "$identity" && -r "$identity" ]] || fail 'Lima identity 必须是单个可读普通文件'
        limactl shell "$vm" test -d /mnt/bmc/example/ansible-docker || fail "VM 缺少 /mnt/bmc 项目共享：$vm"
    done
    kernel=$(limactl shell lima-rocky-10 uname -r) || fail '无法读取 Rocky 运行内核'
    [[ "$kernel" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+(\.[0-9]+)*\.el10(_[0-9]+)?\.$rpm_arch$ ]] || fail "Rocky 目标内核版本或架构非法：$kernel"
}

prepare_artifacts() {
    log "准备 bmc、RPM、runtime 和 Docker 离线包 kernel=$kernel"
    ROCKY_KERNEL_VERSION="$kernel" bash "$root/package.sh"
}

check_artifacts() {
    log '检查新生成的产物'
    runtime="$root/artifacts/$arch/ansible-runtime-$arch.tar"
    bmc="$root/artifacts/$arch/bmc-$arch"
    bundle="$root/artifacts/$arch/docker-offline-29.10.2-$arch.tar.gz"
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
    rocky_bundle="$root/artifacts/$arch/rocky-deps-10-$arch.tar.gz"
    [[ -f "$rocky_bundle" && ! -L "$rocky_bundle" && -r "$rocky_bundle" ]] || fail "缺少普通 Rocky 离线包：$rocky_bundle"
    tar -tzf "$rocky_bundle" > /dev/null || fail 'Rocky 离线包损坏'
}

check_shared() {
    limactl shell "$vm" test -d /mnt/bmc/example/ansible-docker || fail 'VM 缺少 /mnt/bmc 项目共享'
    limactl shell "$vm" test -x "/mnt/bmc/example/ansible-docker/artifacts/$arch/bmc-$arch" || fail 'VM 项目共享中缺少 bmc'
    limactl shell "$vm" test -f "/mnt/bmc/example/ansible-docker/artifacts/$arch/ansible-runtime-$arch.tar" || fail 'VM 项目共享中缺少 runtime'
}

prepare_credentials() {
    log '准备临时 SSH 凭据'
    credentials=$(limactl shell "$vm" mktemp -d /tmp/ansible-docker-ssh.XXXXXX)
    [[ "$credentials" =~ ^/tmp/ansible-docker-ssh\.[a-zA-Z0-9]+$ ]] || fail 'VM 返回的临时目录非法，拒绝使用'
    cleanup() {
        local status=$? stopped=1 remote_status=0
        trap - EXIT
        trap '' INT TERM
        if [[ "$status" == 130 || "$status" == 143 ]]; then
            # SSH 断开不能证明远端任务已停；停止确认与网络清理分别执行。
            log "中断清理 vm=${vm}；远端 Ansible 的宿主操作是否结束无法确认"
            if ! limactl shell "$vm" sudo bash -c '
                set -euo pipefail
                bmc=$1 root=$2
                ids=$("$bmc" ps -a -q --data-root "$root") || exit 1
                for id in $ids; do
                    "$bmc" stop --time 0 --data-root "$root" "$id" || exit 1
                    "$bmc" rm --data-root "$root" "$id" || exit 1
                done
                ids=$("$bmc" ps -a -q --data-root "$root") || exit 1
                test -z "$ids"
            ' bash "/mnt/bmc/example/ansible-docker/artifacts/$arch/bmc-$arch" "$data_root"; then
                stopped=0
                remote_status=1
                printf '[ansible-docker-ci] 无法确认远端 Ansible 已停止 vm=%s root=%s；保留临时凭据目录：%s；请恢复连接，确认本轮 Ansible 停止后删除该目录\n' "$vm" "$data_root" "$credentials" >&2
            fi
            if ! limactl shell "$vm" sudo bash -c '
                set -euo pipefail
                token=$1
                export PATH=/usr/local/bin:$PATH
                if ! command -v docker >/dev/null || ! docker info >/dev/null 2>&1; then
                    printf "Docker 不可用，网络资源清理无法确认\n" >&2
                    exit 1
                fi
                status=0
                if ids=$(docker ps -aq --filter "label=bmc-ci=$token"); then
                    for id in $ids; do docker rm -f "$id" || status=1; done
                else status=1; fi
                if ids=$(docker network ls -q --filter "label=bmc-ci=$token"); then
                    for id in $ids; do docker network rm "$id" || status=1; done
                else status=1; fi
                exit "$status"
            ' bash "$run_token"; then
                remote_status=1
            fi
            if [[ "$remote_status" != 0 ]]; then
                printf '[ansible-docker-ci] 本轮远端资源清理失败 vm=%s root=%s\n' "$vm" "$data_root" >&2
            fi
        fi
        if [[ "$stopped" == 1 ]] && {
           ! limactl shell "$vm" rm -f -- "$credentials/identity" "$credentials/hosts" ||
           ! limactl shell "$vm" rmdir -- "$credentials" ||
           ! limactl shell "$vm" test ! -e "$credentials/identity"; }; then
            printf '[ansible-docker-ci] 临时凭据清理失败：%s\n' "$credentials" >&2
            if [[ "$status" == 0 ]]; then status=1; fi
        fi
        exit "$status"
    }
    run_token=${credentials##*/}
    data_root="/var/lib/bmc-ansible-docker/$run_token"
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    # 仅复制本 VM 已授权的单个 identity，临时文件不进入项目共享。
    limactl shell "$vm" bash -c 'umask 077; cat > "$1/identity"' bash "$credentials" < "$identity"
    # 公钥通过可信 Lima 连接读取，不读取宿主 known_hosts，不使用 ssh-keyscan。
    limactl shell "$vm" bash -c \
        'umask 077; test -s /etc/ssh/ssh_host_ed25519_key.pub; awk '\''{print "127.0.0.1 " $1 " " $2}'\'' /etc/ssh/ssh_host_ed25519_key.pub > "$1/hosts"' \
        bash "$credentials"
}

install_and_verify() {
    log "通过单次 bmc 中的 Ansible 安装并逐遍验证 Docker vm=$vm"
    status=0
    output=$(limactl shell "$vm" sudo "/mnt/bmc/example/ansible-docker/artifacts/$arch/bmc-$arch" run --rm --network=host --interactive \
        --data-root "$data_root" \
        --mount type=bind,src=/mnt/bmc/example/ansible-docker,dst=/example,readonly \
        --mount "type=bind,src=$credentials,dst=/ssh,readonly" \
        "/mnt/bmc/example/ansible-docker/artifacts/$arch/ansible-runtime-$arch.tar" \
        bash -s -- "$vm_user" "$run_token" "$vm" <<'INSTALL'
set -Eeuo pipefail
stack_error() {
    local status=$1 frame=0
    printf '[ansible-docker-ci] 容器内失败（退出码 %s）\n' "$status" >&2
    while caller "$frame" >&2; do frame=$((frame + 1)); done
    exit "$status"
}
trap 'stack_error "$?"' ERR
for pass in 1 2; do
    printf '[ansible-docker-ci] ansible-playbook pass=%s\n' "$pass"
    status=0
    output=$(ansible-playbook -i /example/inventory.ini /example/install.yaml -e "ansible_user=$1") || status=$?
    printf '%s\n' "$output"
    printf '[ansible-docker-ci] ansible-playbook pass=%s status=%s\n' "$pass" "$status"
    [[ "$status" == 0 ]] || exit "$status"
    printf '%s\n' "$output" | awk -v pass="$pass" '
        /^[^[:space:]]+[[:space:]]+:[[:space:]]+ok=[0-9]+/ {
            seen++; if ((pass == 2 && $0 !~ /changed=0([[:space:]]|$)/) || $0 !~ /unreachable=0([[:space:]]|$)/ || $0 !~ /failed=0([[:space:]]|$)/) bad=1
        }
        END { exit (!seen || bad) }
    ' || { printf '第 %s 遍安装必须有 recap 且 failed=0 unreachable=0；第二遍还须 changed=0\n' "$pass" >&2; exit 1; }
    # 与 inventory 使用相同用户、identity 和可信 host 公钥；服务检查仍经 SSH。
    verification=$(ssh -F /dev/null -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/ssh/hosts \
        -o GlobalKnownHostsFile=/dev/null -o IdentitiesOnly=yes -o BatchMode=yes -o IdentityAgent=none \
        -i /ssh/identity -p 22 "$1@127.0.0.1" sudo bash -s <<'SERVICE'
set -euo pipefail
/usr/local/bin/docker version
test "$(/usr/local/bin/docker version --format "{{.Server.Version}}")" = 29.10.2; systemctl is-active docker
systemctl is-enabled docker
test "$(/usr/local/bin/docker info --format "{{.DockerRootDir}}")" = /data/docker
test -S /var/run/docker.sock
parent=$(systemctl show docker.service -p MainPID --value)
[[ "$parent" =~ ^[1-9][0-9]*$ ]] || exit 1
pgrep -P "$parent" -x containerd
printf 'BMC_DOCKER_PID=%s\n' "$parent"
SERVICE
    )
    printf '%s\n' "$verification"
    current_pid=$(printf '%s\n' "$verification" | awk -F= '/^BMC_DOCKER_PID=[1-9][0-9]*$/ {print $2}')
    [[ "$current_pid" =~ ^[1-9][0-9]*$ ]] || { printf 'Docker MainPID 无效\n' >&2; exit 1; }
    if [[ "$pass" == 1 ]]; then pid=$current_pid; else
        [[ "$pid" == "$current_pid" ]] || { printf '第二遍安装改变了 Docker MainPID\n' >&2; exit 1; }
    fi
    printf 'BMC_PASS_OK run=%s vm=%s pass=%s pid=%s\n' "$2" "$3" "$pass" "$current_pid"
done
INSTALL
    ) || status=$?
    printf '%s\n' "$output"
    [[ "$status" == 0 ]] || exit "$status"
    pid=$(printf '%s\n' "$output" | awk -v token="$run_token" -v vm="$vm" '
        /^BMC_PASS_OK([[:space:]]|$)/ {
            count++
            if (NF != 5 || $2 != "run=" token || $3 != "vm=" vm || $4 != "pass=" count || $5 !~ /^pid=[1-9][0-9]*$/) bad=1
            if (count == 1) pid=$5; else if (pid != $5) bad=1
        }
        END { if (count != 2 || bad) exit 1; sub(/^pid=/, "", pid); print pid }
    ') || fail "逐遍 Docker 验证回执无效或 MainPID 不一致：$vm"
    log "检查原生 nftables 表、本地容器 DNS/HTTP 和发布端口 vm=$vm"
    limactl shell "$vm" sudo bash -s -- "$arch" "$run_token" <<'SH'
set -euo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
nft list table ip docker-bridges
nft list table ip6 docker-bridges
test "$(sysctl -n net.ipv4.ip_forward)" = 1
test "$(sysctl -n net.ipv6.conf.all.forwarding)" = 1
docker load --input "/mnt/bmc/example/ansible-docker/artifacts/$1/ansible-runtime-$1.tar"
# 只复用离线 runtime；自定义 bridge 提供服务名 DNS，不访问公网。
image="bmc-ansible-docker:29.10.2-$1"
network="bmc-network-$$"
server="$network-server"
client="$network-client"
network_id= server_id= client_id=
cleanup_network() {
    status=$?
    trap - EXIT
    for container in "$client_id" "$server_id"; do
        [[ -n "$container" ]] || continue
        if ! docker rm -f "$container"; then
            echo "网络验收容器清理失败：$container" >&2
            if [[ "$status" == 0 ]]; then status=1; fi
        fi
    done
    if [[ -n "$network_id" ]] && ! docker network rm "$network_id"; then
        echo '网络验收 bridge 清理失败' >&2
        if [[ "$status" == 0 ]]; then status=1; fi
    fi
    exit "$status"
}
trap cleanup_network EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
network_id=$(docker network create --label "bmc-ci=$2" "$network")
response="bmc-network-ok-$network"
check_http() {
    local attempt status=1
    for attempt in {1..10}; do
        if timeout 5 bash -c '
            set -euo pipefail
            exec 3<>/dev/tcp/"$1"/"$2"
            printf "GET / HTTP/1.0\r\nHost: %s\r\n\r\n" "$1" >&3
            IFS= read -r status <&3
            [[ "$status" == $'\''HTTP/1.0 200 OK\r'\'' || "$status" == $'\''HTTP/1.1 200 OK\r'\'' ]]
            while IFS= read -r header <&3; do
                [[ "$header" != $'\''\r'\'' ]] || break
            done
            body=$(cat <&3)
            [[ "$body" == "$3" ]]
        ' bash "$1" "$2" "$3"; then
            return 0
        else
            status=$?
        fi
        sleep 0.2
    done
    echo "HTTP 验收失败：$1:$2" >&2
    return "$status"
}
server_id=$(docker create --label "bmc-ci=$2" --name "$server" --pull=never --network "$network" --network-alias http-service \
    --publish 127.0.0.1::8080 "$image" bash -c '
        set -euo pipefail
        mkdir -p /tmp/bmc-network
        printf "%s" "$1" > /tmp/bmc-network/index.html
        exec python3 -m http.server --directory /tmp/bmc-network --bind 0.0.0.0 8080
    ' bash "$response")
docker start "$server_id"
client_id=$(docker create --label "bmc-ci=$2" --name "$client" --pull=never --network "$network" "$image" \
    bash -c "$(declare -f check_http); check_http http-service 8080 \"\$1\"" bash "$response")
docker start -a "$client_id"
published=$(docker port "$server_id" 8080/tcp)
[[ "$published" =~ ^127\.0\.0\.1:([0-9]+)$ ]] || { echo "发布端口无效：$published" >&2; exit 1; }
check_http 127.0.0.1 "${BASH_REMATCH[1]}" "$response"
SH
    [[ "$boot_id" == "$(limactl shell "$vm" cat /proc/sys/kernel/random/boot_id)" ]] || fail "安装期间 VM 发生重启：$vm"
    log "完成 vm=$vm changed=0 MainPID=$pid boot_id=$boot_id"
}

run_vm() {
    # 只有 worker 建组；命令替换、limactl 及其后代留在同一个组。
    set +m
    trap 'exit 130' INT
    trap 'exit 143' TERM
    vm=$1
    check_shared
    identity=$(limactl list "$vm" --format '{{.IdentityFile}}') || fail '无法查询 Lima identity'
    [[ "$identity" == /* && "$identity" != *$'\n'* && -f "$identity" && ! -L "$identity" && -r "$identity" ]] || fail 'Lima identity 必须是单个可读普通文件'
    boot_id=$(limactl shell "$vm" cat /proc/sys/kernel/random/boot_id)
    [[ -n "$boot_id" ]] || fail 'VM boot ID 为空'
    vm_user=$(limactl shell "$vm" id -un)
    [[ "$vm_user" =~ ^[a-z_][a-z0-9_-]*\$?$ ]] || fail 'VM SSH 用户名非法'
    prepare_credentials
    install_and_verify
    # Bash 3.2 后台函数自然返回不运行 EXIT trap。
    exit 0
}

check_prerequisites
prepare_artifacts
check_artifacts
pids=()
interrupt() {
    local signal=$1 status=$2 pid
    trap '' INT TERM
    # 后台 Bash 可能继承忽略 INT；用 TERM 触发 worker 的 EXIT 清理。
    if [[ "$signal" == INT ]]; then signal=TERM; fi
    for pid in "${pids[@]}"; do kill -s "$signal" -- "-$pid" 2>/dev/null || :; done
    for pid in "${pids[@]}"; do wait "$pid" || :; done
    exit "$status"
}
trap 'interrupt INT 130' INT
trap 'interrupt TERM 143' TERM
# Bash 3.2 job control 为每个后台 worker 创建独立 PGID=$!，不影响父进程组。
set -m
for vm in "${vms[@]}"; do
    run_vm "$vm" &
    pids+=("$!")
done
set +m
status=0
for pid in "${pids[@]}"; do
    wait "$pid" || status=$?
done
[[ "$status" == 0 ]] || exit "$status"
log '两台 VM 验收完成'

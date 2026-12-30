#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/ansible-docker.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[[ -f "$root/example/ansible-docker/ci.sh" ]] || fail '缺少 ci.sh'
! grep -Eq 'python3[[:space:]]+(-[^[:space:]]+[[:space:]]+)*-c|python3[[:space:]]+-[[:space:]]|^(from|import|class) ' "$root/example/ansible-docker/ci.sh" || fail '网络验收禁止自定义 Python 代码'
mkdir -p "$work/project/example/ansible-docker/files" "$work/bin"
example="$work/project/example/ansible-docker"
cp "$root/example/ansible-docker/"{ci.sh,inventory.ini,install.yaml} "$example/"
cp -R "$root/example/ansible-docker/tasks" "$example/"
printf identity-fixture > "$work/identity"
cat > "$example/package.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ $# == 0 ]] || exit 99
printf 'package\n' >> "$RECORD"
[[ "${ROCKY_KERNEL_VERSION:-}" == "$VM_KERNEL" ]] || { echo '未传入 Rocky 目标内核' >&2; exit 86; }
[[ "${PACKAGE_STATUS:-0}" == 0 ]] || exit "$PACKAGE_STATUS"
[[ "${PACKAGE_EMPTY:-0}" == 0 ]] || exit 0
out="$(dirname "$0")/artifacts/$EXPECTED_ARCH"
mkdir -p "$out"
[[ ! -f "$RUNTIME_FIXTURE" ]] || cp "$RUNTIME_FIXTURE" "$out/ansible-runtime-$EXPECTED_ARCH.tar"
[[ ! -f "$BMC_FIXTURE" ]] || cp -p "$BMC_FIXTURE" "$out/bmc-$EXPECTED_ARCH"
cp "$BUNDLE_FIXTURE" "$out/docker-offline-29.10.2-$EXPECTED_ARCH.tar.gz"
rocky="$out/rocky-deps-10-$EXPECTED_ARCH.tar.gz"
rm -rf "$rocky"
case "${ROCKY_BUNDLE_KIND:-valid}" in
    valid) cp "$BUNDLE_FIXTURE" "$rocky" ;;
    missing) ;;
    corrupt) printf broken > "$rocky" ;;
    symlink) ln -s "$BUNDLE_FIXTURE" "$rocky" ;;
    directory) mkdir "$rocky" ;;
esac
SH
cat > "$work/bin/uname" <<'SH'
#!/bin/sh
printf '%s\n' "$HOST_ARCH"
SH
cat > "$work/bin/limactl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$RECORD"
[[ "$2" == lima-rocky-10 || "$2" == lima-ubuntu-26.04 ]] || exit 98
vm=$2
case "$1" in
    list)
        [[ "${MISSING_VM:-0}" == 0 ]] || exit 1
        case "$4" in
            '{{.Arch}}') printf '%s\n' "$VM_ARCH" ;;
            '{{.IdentityFile}}') printf '%s\n' "$IDENTITY" ;;
            *) exit 97 ;;
        esac ;;
    stop) exit "${STOP_STATUS:-0}" ;;
    start) exit "${START_STATUS:-0}" ;;
    shell)
        shift 2
        case "$*" in
            'uname -r')
                [[ "$vm" == lima-rocky-10 ]] || exit 85
                [[ "${KERNEL_STATUS:-0}" == 0 ]] || exit "$KERNEL_STATUS"
                printf '%s\n' "$VM_KERNEL" ;;
            'test -d /mnt/bmc/example/ansible-docker') exit "${SHARE_STATUS:-0}" ;;
            'test -x /mnt/bmc/example/ansible-docker/artifacts/'*'/bmc-'*) exit "${BMC_SHARE_STATUS:-0}" ;;
            'test -f /mnt/bmc/example/ansible-docker/artifacts/'*'/ansible-runtime-'*) exit "${RUNTIME_SHARE_STATUS:-0}" ;;
            'cat /proc/sys/kernel/random/boot_id')
                count=$(grep -c "shell $vm sudo /mnt/bmc/.* ansible-playbook " "$RECORD" || true)
                if [[ "$count" == 2 && "${BOOT_CHANGED:-0}" == 1 ]]; then printf 'other-boot\n'; else printf 'same-boot\n'; fi ;;
            'sudo systemctl show docker.service -p MainPID --value')
                count=$(grep -c "shell $vm sudo /mnt/bmc/.* ansible-playbook " "$RECORD" || true)
                if [[ "$count" == 2 && "${PID_CHANGED:-0}" == 1 ]]; then printf '456\n'; else printf '123\n'; fi ;;
            'id -un') printf '%s\n' "${VM_USER:-fixture}" ;;
            'mktemp -d /tmp/ansible-docker-ssh.XXXXXX')
                directory=$(mktemp -d /tmp/ansible-docker-ssh.XXXXXX)
                printf '%s\n' "$directory" > "$CREDENTIAL_RECORD"
                printf '%s\n' "$directory" ;;
            'bash -c '*)
                if [[ "$3" == *'cat >'* && "${UPLOAD_STATUS:-0}" != 0 ]]; then exit "$UPLOAD_STATUS"; fi
                if [[ "$3" == *'awk '* && "${HOSTKEY_STATUS:-0}" != 0 ]]; then exit "$HOSTKEY_STATUS"; fi
                "$@" ;;
            rmdir\ *) "$@"; exit "${CLEANUP_STATUS:-0}" ;;
            chmod\ *|rm\ *|test\ !\ -e\ *) "$@" ;;
            'sudo /mnt/bmc/example/ansible-docker/artifacts/'*'/bmc-'*)
                [[ "$*" == *' run --rm --network=host '* ]] || exit 96
                [[ "$*" == *'--mount type=bind,src=/mnt/bmc/example/ansible-docker,dst=/example,readonly'* ]] || exit 95
                [[ "$*" == *"/artifacts/$EXPECTED_ARCH/ansible-runtime-$EXPECTED_ARCH.tar ansible-playbook -i /example/inventory.ini /example/install.yaml -e ansible_user=fixture" ]] || exit 94
                credentials=$(< "$CREDENTIAL_RECORD")
                [[ "$*" == *"--mount type=bind,src=$credentials,dst=/ssh,readonly"* ]] || exit 93
                [[ "$(< "$credentials/identity")" == identity-fixture ]] || exit 92
                [[ -s "$credentials/hosts" ]] || exit 91
                [[ "$(ls -ld "$credentials")" == drwx------* ]] || exit 88
                [[ "$(ls -l "$credentials/identity")" == -rw-------* ]] || exit 87
                if [[ -n "${RUN_SIGNAL:-}" ]]; then kill -s "$RUN_SIGNAL" "$PPID"; fi
                count=$(grep -c "shell $vm sudo /mnt/bmc/.* ansible-playbook " "$RECORD" || true)
                if [[ "$count" == 2 ]]; then
                    printf 'localhost : ok=20 changed=%s unreachable=0 failed=0 skipped=0 rescued=0 ignored=0\n' "${SECOND_CHANGED:-0}"
                else
                    printf 'localhost : ok=20 changed=7 unreachable=0 failed=0 skipped=0 rescued=0 ignored=0\n'
                fi
                exit "${RUN_STATUS:-0}" ;;
            'sudo bash -s -- '*)
                script=$(cat)
                [[ "$script" == *'nft list table ip docker-bridges'* && "$script" == *'nft list table ip6 docker-bridges'* ]] || exit 81
                [[ "$script" == *'docker load'* && "$script" == *'--pull=never'* && "$script" != *'registry-1.docker.io'* ]] || exit 82
                [[ "${NETWORK_STATUS:-0}" == 0 ]] || exit "$NETWORK_STATUS"
                vm_path='export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
                script=${script/"$vm_path"/}
                [[ "$script" != *'/usr/local/sbin:'* ]] || { printf 'mock 未移除 VM PATH\n' >&2; exit 71; }
                PATH="$NETWORK_BIN:$PATH" bash -s -- "$EXPECTED_ARCH" <<< "$script" ;;
            'sudo bash -c '*) exit "${VERIFY_STATUS:-0}" ;;
            *) printf '未处理 mock 命令 %s\n' "$*" >&2; exit 90 ;;
        esac ;;
    *) exit 89 ;;
esac
SH
mkdir "$work/network-bin"
cat > "$work/network-bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'docker %s\n' "$*" >> "$RECORD"
case "$1" in
    load) [[ "$*" == "load --input /mnt/bmc/example/ansible-docker/artifacts/$EXPECTED_ARCH/ansible-runtime-$EXPECTED_ARCH.tar" ]] ;;
    network)
        case "$2" in
            create)
                if [[ "${NAME_CONFLICT:-}" == network ]]; then touch "$NETWORK_STATE.existing-network"; exit 46; fi
                [[ "${NETWORK_CREATE_STATUS:-0}" == 0 ]] || exit "$NETWORK_CREATE_STATUS"
                touch "$NETWORK_STATE.network"
                printf 'owned-network\n' ;;
            rm)
                if [[ "$3" != owned-network && -e "$NETWORK_STATE.existing-network" ]]; then
                    rm "$NETWORK_STATE.existing-network"
                else
                    [[ -e "$NETWORK_STATE.network" ]] || exit 80
                    rm "$NETWORK_STATE.network"
                fi
                exit "${NETWORK_CLEANUP_STATUS:-0}" ;;
            *) exit 75 ;;
        esac ;;
    create)
        [[ "$*" == *'--pull=never'* && "$*" == *"bmc-ansible-docker:29.10.2-$EXPECTED_ARCH"* ]] || exit 76
        [[ -f "$NETWORK_STATE.network" ]] || exit 77
        if [[ "$*" == *'--network-alias http-service'* ]]; then kind=server; else kind=client; fi
        if [[ "${NAME_CONFLICT:-}" == "$kind" ]]; then touch "$NETWORK_STATE.existing-$kind"; exit 46; fi
        [[ "${CONTAINER_CREATE_FAILURE:-}" != "$kind" ]] || exit 47
        touch "$NETWORK_STATE.$kind"
        if [[ "$kind" == server ]]; then
            [[ "$*" == *'--publish 127.0.0.1::8080'* ]] || exit 78
            [[ "$*" == *'printf'* && "$*" == *'/tmp/bmc-network/index.html'* && "$*" == *'python3 -m http.server --directory /tmp/bmc-network --bind 0.0.0.0 8080'* ]] || exit 78
            [[ "$*" == *'bmc-network-ok-'* ]] || exit 78
        else
            [[ "$*" == *'http-service 8080'* && "$*" == *'bmc-network-ok-'* ]] || exit 79
            while [[ "$1" != "bmc-ansible-docker:29.10.2-$EXPECTED_ARCH" ]]; do shift; done
            shift
            printf '%q ' "$@" > "$NETWORK_STATE.client-command"
        fi
        printf 'owned-%s\n' "$kind" ;;
    start)
        case "$*" in
            'start owned-server') [[ -e "$NETWORK_STATE.server" ]]; exit "${SERVER_STATUS:-0}" ;;
            'start -a owned-client')
                [[ -e "$NETWORK_STATE.client" ]] || exit 80
                [[ "${CLIENT_STATUS:-0}" == 0 ]] || exit "$CLIENT_STATUS"
                bash "$NETWORK_STATE.client-command" ;;
            *) exit 74 ;;
        esac ;;
    port)
        [[ -f "$NETWORK_STATE.server" ]] || exit 80
        printf '%s\n' "${PUBLISHED_PORT:-127.0.0.1:49152}" ;;
    rm)
        status=0
        shift 2
        for container in "$@"; do
            case "$container" in
                owned-server|owned-client) kind=${container#owned-} ;;
                existing-server|existing-client) kind=$container ;;
                *) exit 74 ;;
            esac
            [[ -e "$NETWORK_STATE.$kind" ]] || status=1
            rm -f "$NETWORK_STATE.$kind"
            if [[ "${CONTAINER_CLEANUP_STATUS:-0}" != 0 ]]; then status=$CONTAINER_CLEANUP_STATUS; fi
        done
        exit "$status" ;;
    *) exit 74 ;;
esac
SH
cat > "$work/network-bin/nft" <<'SH'
#!/usr/bin/env bash
[[ "$*" == 'list table ip docker-bridges' || "$*" == 'list table ip6 docker-bridges' ]]
SH
cat > "$work/network-bin/sysctl" <<'SH'
#!/usr/bin/env bash
printf '1\n'
SH
cat > "$work/network-bin/timeout" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1 $2 $3" == '5 bash -c' ]] || exit 73
probe=$4
host=$6
port=$7
expected=$8
[[ "$probe" == *'/dev/tcp/"$1"/"$2"'* && "$probe" == *'GET / HTTP/1.0'* ]] || exit 72
case "$host:$port" in
    http-service:8080) printf 'client-http\n' >> "$RECORD" ;;
    127.0.0.1:49152)
        printf 'host-http %s:%s\n' "$host" "$port" >> "$RECORD"
        [[ "${HOST_HTTP_STATUS:-0}" == 0 ]] || exit "$HOST_HTTP_STATUS" ;;
    *) exit 73 ;;
esac
[[ "${HTTP_TIMEOUT:-0}" == 0 ]] || exit 124
printf 'HTTP/1.0 %s\r\nContent-Type: text/html\r\n\r\n%s' "${HTTP_STATUS:-200 OK}" "${HTTP_BODY:-$expected}" > "$NETWORK_STATE.response"
socket='exec 3<>/dev/tcp/"$1"/"$2"'
probe=${probe/"$socket"/'exec 3< "$NETWORK_STATE.response"'}
probe=${probe/'>&3'/'> "$NETWORK_STATE.request"'}
# Bash 3.2 的 errexit 不处理独立 [[ ]]；mock 保留 VM 中 HTTP 状态检查的失败结果。
probe=${probe/$' ]]\n'/$' ]] || exit $?\n'}
[[ "$probe" != *'/dev/tcp/'* && "$probe" == *'exec 3< "$NETWORK_STATE.response"'* ]] || { printf 'mock 未替换 HTTP socket\n' >&2; exit 70; }
bash -c "$probe" bash "$host" "$port" "$expected"
grep -Fq "Host: $host" "$NETWORK_STATE.request"
SH
cat > "$work/network-bin/sleep" <<'SH'
#!/usr/bin/env bash
[[ "$*" == 0.2 ]]
SH
chmod +x "$work/network-bin/"*
export NETWORK_BIN="$work/network-bin" NETWORK_STATE="$work/network-state"
# 可信连接中的 host 公钥读取在 mock VM 上改为夹具，不接触宿主密钥。
original=$(< "$example/ci.sh")
printf '%s\n' "${original//\/etc\/ssh\/ssh_host_ed25519_key.pub/$work/host.pub}" > "$example/ci.sh"
printf 'ssh-ed25519 fixture-public-key fixture\n' > "$work/host.pub"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" RECORD="$work/commands" IDENTITY="$work/identity"
export CREDENTIAL_RECORD="$work/credentials" HOST_ARCH=arm64 VM_ARCH=aarch64 EXPECTED_ARCH=arm64
run_ci() { (cd /; bash "$example/ci.sh" "$@"); }
cleaned() {
    if [[ -f "$CREDENTIAL_RECORD" ]]; then
        [[ ! -e "$(< "$CREDENTIAL_RECORD")" ]] || fail '退出未清理凭据'
        rm "$CREDENTIAL_RECORD"
    fi
    [[ ! -e "$NETWORK_STATE.network" && ! -e "$NETWORK_STATE.server" && ! -e "$NETWORK_STATE.client" ]] || fail '退出未清理网络或容器'
    if [[ -n "${NAME_CONFLICT:-}" ]]; then
        [[ -e "$NETWORK_STATE.existing-$NAME_CONFLICT" ]] || fail "误删既有 $NAME_CONFLICT"
        rm "$NETWORK_STATE.existing-$NAME_CONFLICT"
    fi
    ! grep -Fq identity-fixture "$work/output" || fail '日志输出了私钥'
    ! grep -Eq '^((delete|create)|.*known_hosts|.*ssh-keyscan)' "$RECORD" || fail '操作了禁止资源'
}
reject() {
    local expected=$1 status; shift
    : > "$RECORD"
    if run_ci "$@" > "$work/output" 2>&1; then fail "应当失败 $expected"; else status=$?; fi
    [[ "$status" == "$expected" ]] || { cat "$work/output"; fail "退出码 $status != $expected"; }
    cleaned
}
runtime_fixture() {
    local architecture=${1:-$EXPECTED_ARCH} os=${2:-linux} kind=${3:-valid}
    mkdir -p "$work/save"
    printf '{"architecture":"%s","os":"%s","config":{},"rootfs":{"type":"layers","diff_ids":[]}}\n' "$architecture" "$os" > "$work/save/config.json"
    printf '[{"Config":"config.json","RepoTags":["fixture:latest"],"Layers":[]}]\n' > "$work/save/manifest.json"
    case "$kind" in
        multiple) printf '[{"Config":"config.json","Layers":[]},{"Config":"config.json","Layers":[]}]' > "$work/save/manifest.json" ;;
        empty) printf '[]' > "$work/save/manifest.json" ;;
        manifest) printf '{broken' > "$work/save/manifest.json" ;;
        config) printf '{broken' > "$work/save/config.json" ;;
        missing) rm "$work/save/config.json" ;;
    esac
    if [[ "$kind" == missing ]]; then
        tar -cf "$runtime" -C "$work/save" manifest.json
    else
        tar -cf "$runtime" -C "$work/save" manifest.json config.json
    fi
}
for HOST_ARCH in arm64 x86_64; do
    case "$HOST_ARCH" in arm64) EXPECTED_ARCH=arm64; VM_ARCH=aarch64; machine='\267';; *) EXPECTED_ARCH=amd64; VM_ARCH=x86_64; machine='\076';; esac
    export VM_KERNEL="6.12.0-264.16.1.el10_3.$VM_ARCH"
    KERNEL_STATUS=42 reject 1
    ! grep -q '^package$' "$RECORD" || fail '读取内核失败仍然打包'
    for invalid in '' 'latest' "6.12.0-264.16.1.el10_3.other" $'6.12.0-264.16.1.el10_3.aarch64\nextra'; do
        VM_KERNEL="$invalid" reject 1
        ! grep -q '^package$' "$RECORD" || fail '非法内核仍然打包'
    done
    runtime="$work/runtime.tar"
    bmc="$work/bmc"
    export RUNTIME_FIXTURE="$runtime" BMC_FIXTURE="$bmc" BUNDLE_FIXTURE="$work/bundle.tar.gz"
    tar -czf "$BUNDLE_FIXTURE" -C "$example/files" .
    rm -rf "$example/artifacts"
    runtime_fixture
    printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000%b\000' "$machine" > "$bmc"
    chmod +x "$bmc"
    for task in ubuntu-dependencies.yaml rocky-dependencies.yaml; do
        mv "$example/tasks/$task" "$work/$task"
        reject 1
        grep -Fq "缺少文件：tasks/$task" "$work/output" || { cat "$work/output"; fail "没有报告缺失的 tasks/$task"; }
        ! grep -q '^package$' "$RECORD" || fail "缺少 tasks/$task 仍然打包"
        ! grep -q ' mktemp -d ' "$RECORD" || fail "缺少 tasks/$task 仍然准备凭据"
        mv "$work/$task" "$example/tasks/$task"
    done
    PACKAGE_EMPTY=1 reject 1
    grep -q '^package$' "$RECORD" || fail '没有先准备产物'
    ! grep -Eq '^(stop|start)' "$RECORD" || fail '准备后缺材料仍然重启'
    : > "$RECORD"
    before=$(cksum < "$runtime")
    run_ci > "$work/output" 2>&1 || { cat "$work/output"; fail '正常 CI 失败'; }
    [[ "$(cksum < "$runtime")" == "$before" ]] || fail 'runtime 预检修改了归档'
    cleaned
    [[ $(grep -c '^package$' "$RECORD") == 1 ]] || fail '材料没有只准备一次'
    ! grep -Eq '^(stop|start) ' "$RECORD" || fail 'CI 不得停止或启动 VM'
    for vm in lima-rocky-10 lima-ubuntu-26.04; do
        [[ $(grep -c "shell $vm sudo /mnt/bmc/.* ansible-playbook " "$RECORD") == 2 ]] || fail "$vm 没有安装两遍"
        [[ $(grep -c "shell $vm cat /proc/sys/kernel/random/boot_id" "$RECORD") == 2 ]] || fail "$vm 未比较 boot ID"
        [[ $(grep -c "shell $vm sudo systemctl show docker.service -p MainPID --value" "$RECORD") == 2 ]] || fail "$vm 未比较 MainPID"
        [[ $(grep -c "shell $vm rmdir -- /tmp/ansible-docker-ssh" "$RECORD") == 1 ]] || fail "$vm 未独立清理凭据"
        [[ $(grep -c "shell $vm sudo bash -s -- " "$RECORD") == 1 ]] || fail "$vm 未检查 nftables 表和真实网络"
    done
    [[ $(grep -c '^docker network create ' "$RECORD") == 2 ]] || fail '未创建本地自定义 bridge'
    [[ $(grep -c '^host-http ' "$RECORD") == 2 ]] || fail '宿主未检查已发布 HTTP 端口'
    sequence=$(awk '
        /^list .* --format \{\{\.Arch\}\}$/ { print "preflight " $2 }
        /^shell .* uname -r$/ { print "kernel" }
        /^package$/ { print }
        /^shell .* mktemp -d / { print "credentials " $2 }
        /^shell .* ansible-playbook / { print "install " $2 }
        /^shell .* sudo bash -c / { print "verify " $2 }
        /^shell .* rmdir -- / { print "cleanup " $2 }
    ' "$RECORD")
    expected=$'preflight lima-rocky-10\npreflight lima-ubuntu-26.04\nkernel\npackage'
    for vm in lima-rocky-10 lima-ubuntu-26.04; do
        expected+=$'\n'"credentials $vm"$'\n'"install $vm"$'\n'"verify $vm"$'\n'"install $vm"$'\n'"verify $vm"$'\n'"cleanup $vm"
    done
    [[ "$sequence" == "$expected" ]] || fail '预检、打包、凭据、安装、验收和清理顺序错误'
    for kind in missing corrupt symlink directory; do
        ROCKY_BUNDLE_KIND="$kind" reject 1
        grep -Fq Rocky "$work/output" || fail "未报告 Rocky 包错误 $kind"
        ! grep -q " mktemp -d " "$RECORD" || fail "Rocky 包 $kind 仍然准备凭据"
        ! grep -q " ansible-playbook " "$RECORD" || fail "Rocky 包 $kind 仍然安装"
    done
    for conflict in network server client; do
        NAME_CONFLICT="$conflict" reject 46
        ! grep -q '^docker ps ' "$RECORD" || fail '清理仍按名称查找容器'
    done
    NETWORK_CREATE_STATUS=47 reject 47
    ! grep -Eq '^docker (rm|network rm) ' "$RECORD" || fail '创建网络失败仍清理未创建资源'
    for kind in server client; do
        CONTAINER_CREATE_FAILURE="$kind" reject 47
        ! grep -Fq "docker rm -f owned-$kind" "$RECORD" || fail '清理了创建失败的容器'
        grep -Fq 'docker network rm owned-network' "$RECORD" || fail '创建容器失败未按 ID 清理网络'
    done
    for failure in SERVER_STATUS CLIENT_STATUS HOST_HTTP_STATUS; do
        export "$failure=44"
        reject 44
        unset "$failure"
        grep -q '^docker rm -f ' "$RECORD" || fail "$failure 失败未清理容器"
        grep -q '^docker network rm ' "$RECORD" || fail "$failure 失败未清理网络"
    done
    [[ $(grep -c '^client-http$' "$RECORD" || true) == 1 ]] || fail '客户端没有通过服务名请求 HTTP'
    for bad_http in HTTP_STATUS HTTP_BODY HTTP_TIMEOUT; do
        case "$bad_http" in HTTP_STATUS) value='503 Unavailable' ;; HTTP_BODY) value=wrong ;; HTTP_TIMEOUT) value=1 ;; esac
        export "$bad_http=$value"
        if [[ "$bad_http" == HTTP_TIMEOUT ]]; then reject 124; else reject 1; fi
        unset "$bad_http"
        [[ $(grep -c '^client-http$' "$RECORD") == 10 ]] || fail 'HTTP 失败没有有界重试'
        ! grep -q '^host-http ' "$RECORD" || fail '客户端失败仍然检查宿主端口'
    done
    PUBLISHED_PORT=invalid reject 1
    NETWORK_CLEANUP_STATUS=45 reject 1
    CLIENT_STATUS=44 NETWORK_CLEANUP_STATUS=45 reject 44
    CONTAINER_CLEANUP_STATUS=45 reject 1
    CLIENT_STATUS=44 CONTAINER_CLEANUP_STATUS=45 reject 44
    grep -Fq 'docker rm -f owned-server' "$RECORD" || fail '清理客户端失败未继续清理服务端'
    grep -Fq 'docker network rm owned-network' "$RECORD" || fail '清理容器失败未继续清理网络'
    NETWORK_STATUS=43 reject 43
    [[ $(grep -c ' ansible-playbook ' "$RECORD") == 2 ]] || fail '网络失败后继续安装其他 VM'
    SECOND_CHANGED=1 reject 1
    PID_CHANGED=1 reject 1
    BOOT_CHANGED=1 reject 1
    PACKAGE_STATUS=31 reject 31
    ! grep -Eq '^(stop|start) ' "$RECORD" || fail '打包失败仍然重启'
    ! grep -q ' mktemp -d ' "$RECORD" || fail '打包失败仍然准备凭据'
    printf broken > "$BUNDLE_FIXTURE"
    reject 1
    ! grep -Eq '^(stop|start)' "$RECORD" || fail '生成离线包损坏仍然重启'
    ! grep -q ' mktemp -d ' "$RECORD" || fail '产物检查失败仍然准备凭据'
    tar -czf "$BUNDLE_FIXTURE" -C "$example/files" .
    RUN_STATUS=34 reject 34
    ! grep -q 'shell lima-rocky-10 sudo bash' "$RECORD" || fail '运行失败仍然检查服务'
    [[ $(grep -c ' ansible-playbook ' "$RECORD") == 1 ]] || fail '安装失败仍然继续安装'
    ! grep -q '^shell lima-ubuntu-26.04 mktemp ' "$RECORD" || fail '首台 VM 失败仍然运行第二台'
    VERIFY_STATUS=35 reject 35
    [[ $(grep -c ' ansible-playbook ' "$RECORD") == 1 ]] || fail '验收失败仍然继续安装'
    UPLOAD_STATUS=37 reject 37
    ! grep -q ' ansible-playbook ' "$RECORD" || fail '上传凭据失败仍然安装'
    HOSTKEY_STATUS=38 reject 38
    ! grep -q ' ansible-playbook ' "$RECORD" || fail '准备主机公钥失败仍然安装'
    RUN_SIGNAL=TERM reject 143
    CLEANUP_STATUS=39 reject 1
    grep -q '临时凭据清理失败' "$work/output" || fail '没有报告清理失败'
    RUN_STATUS=34 CLEANUP_STATUS=39 reject 34
    for missing in SHARE_STATUS BMC_SHARE_STATUS RUNTIME_SHARE_STATUS; do
        export "$missing=36"
        reject 1
        unset "$missing"
        ! grep -Eq '^(stop|start) ' "$RECORD" || fail '共享文件缺失仍然重启'
    done
    for kind in multiple empty manifest config missing; do
        runtime_fixture "$EXPECTED_ARCH" linux "$kind"
        reject 1
        ! grep -Eq '^(stop|start)' "$RECORD" || fail "runtime $kind 损坏仍然重启"
        grep -q 'runtime' "$work/output" || fail '没有报告 runtime 错误'
    done
    case "$EXPECTED_ARCH" in arm64) runtime_arch=amd64 ;; *) runtime_arch=arm64 ;; esac
    runtime_fixture "$runtime_arch"
    reject 1
    ! grep -Eq '^(stop|start)' "$RECORD" || fail 'runtime 跨架构仍然重启'
    runtime_fixture "$EXPECTED_ARCH" windows
    reject 1
    ! grep -Eq '^(stop|start)' "$RECORD" || fail '非 Linux runtime 仍然重启'
    printf 'not a tar archive' > "$runtime"
    reject 1
    ! grep -Eq '^(stop|start)' "$RECORD" || fail '坏归档仍然重启'
    runtime_fixture
    dd if="$runtime" of="$work/truncated.tar" bs=1 count=700 2>/dev/null
    mv "$work/truncated.tar" "$runtime"
    reject 1
    ! grep -Eq '^(stop|start)' "$RECORD" || fail '截断归档仍然重启'
    rm "$runtime" "$example/artifacts/$EXPECTED_ARCH/ansible-runtime-$EXPECTED_ARCH.tar"
    reject 1
    ! grep -Eq '^(stop|start)' "$RECORD" || fail '缺 runtime 仍然重启'
    runtime_fixture
    chmod -x "$bmc"
    reject 1
    ! grep -Eq '^(stop|start)' "$RECORD" || fail '缺 bmc 仍然重启'
    chmod +x "$bmc"
    VM_ARCH=s390x reject 1
    ! grep -Eq '^(package|stop|start)' "$RECORD" || fail '未知 VM 架构仍然打包或重启'
    case "$EXPECTED_ARCH" in arm64) other_arch=x86_64 ;; *) other_arch=aarch64 ;; esac
    VM_ARCH="$other_arch" reject 1
    ! grep -Eq '^(package|stop|start)' "$RECORD" || fail '跨架构仍然打包或重启'
    IDENTITY="$work/missing-identity" reject 1
    ! grep -Eq '^(package|stop|start)' "$RECORD" || fail '缺 identity 仍然打包或重启'
    MISSING_VM=1 reject 1
    ! grep -Eq '^(package|stop|start)' "$RECORD" || fail 'VM 缺失仍然打包或重启'
    VM_USER='unsafe user' reject 1
    ! grep -q 'sudo /mnt/bmc/example/ansible-docker/artifacts/' "$RECORD" || fail '接受非法用户名'
done
HOST_ARCH=s390x reject 1
reject 1 extra
! grep -Eq '^((delete|create)|.*known_hosts)' "$RECORD" || fail '操作了禁止资源'
grep -Fq 'ansible_host=127.0.0.1' "$example/inventory.ini"
grep -Fq 'ansible_port=22' "$example/inventory.ini"
grep -Fq 'ansible_connection=ssh' "$example/inventory.ini"
grep -Fq 'ansible_become=true' "$example/inventory.ini"
grep -Fq 'ansible_python_interpreter=/usr/bin/python3' "$example/inventory.ini"
grep -Fq 'ansible_ssh_private_key_file=/ssh/identity' "$example/inventory.ini"
for setting in 'StrictHostKeyChecking=yes' 'UserKnownHostsFile=/ssh/hosts' 'GlobalKnownHostsFile=/dev/null' 'IdentitiesOnly=yes' 'BatchMode=yes' 'IdentityAgent=none'; do
    grep -Fq "$setting" "$example/inventory.ini" || fail "缺少 SSH 约束 $setting"
done
printf '%s\n' 'ansible-docker CI mock 测试通过'

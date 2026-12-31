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
export CREDENTIAL_RECORD="$CREDENTIAL_RECORD.$vm" NETWORK_STATE="$NETWORK_STATE.$vm"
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
                count=$(grep -c "^install $vm " "$RECORD" || true)
                if [[ "$count" == 2 && "${BOOT_CHANGED:-0}" == 1 ]]; then printf 'other-boot\n'; else printf 'same-boot\n'; fi ;;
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
                [[ "$*" == *' --interactive '* ]] || { printf 'bash -s 必须保留容器 stdin\n' >&2; exit 96; }
                [[ "$*" == *'--mount type=bind,src=/mnt/bmc/example/ansible-docker,dst=/example,readonly'* ]] || exit 95
                [[ "$*" == *"/artifacts/$EXPECTED_ARCH/ansible-runtime-$EXPECTED_ARCH.tar bash -s -- fixture"* ]] || exit 94
                script=$(cat)
                credentials=$(< "$CREDENTIAL_RECORD")
                [[ "$*" == *"--mount type=bind,src=$credentials,dst=/ssh,readonly"* ]] || exit 93
                [[ "$(< "$credentials/identity")" == identity-fixture ]] || exit 92
                [[ -s "$credentials/hosts" ]] || exit 91
                [[ "$(ls -ld "$credentials")" == drwx------* ]] || exit 88
                [[ "$(ls -l "$credentials/identity")" == -rw-------* ]] || exit 87
                if [[ "${REQUIRE_OVERLAP:-0}" == 1 ]]; then
                    touch "$CREDENTIAL_RECORD.running"
                    other=lima-rocky-10
                    [[ "$vm" != "$other" ]] || other=lima-ubuntu-26.04
                    peer="${CREDENTIAL_RECORD%.$vm}.$other.running"
                    for attempt in {1..100}; do
                        [[ ! -e "$peer" ]] || break
                        sleep 0.02
                    done
                    [[ -e "$peer" ]] || { echo '两台 VM 未重叠运行' >&2; exit 69; }
                fi
                if [[ "${SIGNAL_HOLD:-0}" == 1 ]]; then
                    pgid=$(ps -o pgid= -p "$PPID" | tr -d ' ')
                    [[ "$pgid" != "$(ps -o pgid= -p "$(< "$CI_PID_RECORD")" | tr -d ' ')" ]] || exit 64
                    [[ "$(ps -o pid= -p "$pgid" | tr -d ' ')" == "$pgid" ]] || exit 63
                    printf '%s\n' "$PPID" > "$CREDENTIAL_RECORD.worker"
                    printf '%s\n' "$$" > "$CREDENTIAL_RECORD.limactl"
                    bash -c '
                        printf "%s\n" "$$" > "$CREDENTIAL_RECORD.child"
                        bash -c '\''
                            printf "%s\n" "$$" > "$CREDENTIAL_RECORD.grandchild"
                            mkfifo "$CREDENTIAL_RECORD.fifo"
                            exec 3<> "$CREDENTIAL_RECORD.fifo"
                            read -r -u 3 never
                        '\'' &
                        wait "$!"
                    ' &
                    wait "$!"
                fi
                export MOCK_VM="$vm"
                rm -f "$NETWORK_STATE.pass"
                if [[ "${RECEIPT_MODE:-}" == old-only ]]; then
                    printf 'BMC_PASS_OK pass=1 pid=123\nBMC_PASS_OK pass=2 pid=123\n'
                    exit 0
                fi
                while [[ "$1" != bash ]]; do shift; done
                shift 3
                PATH="$NETWORK_BIN:$PATH" bash -s -- "$@" <<< "$script" > "$NETWORK_STATE.output" || { status=$?; cat "$NETWORK_STATE.output"; exit "$status"; }
                awk -v mode="${RECEIPT_MODE:-}" -v missing="${MISSING_RECEIPT:-0}" '
                    /^BMC_PASS_OK / {
                        if (missing == 1 && / pass=1 /) next
                        if (mode == "duplicate") print
                        if (mode == "token") sub(/run=[^ ]+/, "run=wrong")
                        if (mode == "vm") sub(/vm=[^ ]+/, "vm=wrong")
                        if (mode == "pass") sub(/pass=2/, "pass=3")
                        if (mode == "order") sub(/pass=1/, "pass=2")
                        if (mode == "pid-zero") sub(/pid=[0-9]+/, "pid=0")
                        if (mode == "pid-change" && / pass=2 /) sub(/pid=[0-9]+/, "pid=456")
                    }
                    { print }
                ' "$NETWORK_STATE.output" ;;
            'sudo bash -s -- '*)
                script=$(cat)
                [[ "$script" == *'nft list table ip docker-bridges'* && "$script" == *'nft list table ip6 docker-bridges'* ]] || exit 81
                [[ "$script" == *'docker load'* && "$script" == *'--pull=never'* && "$script" != *'registry-1.docker.io'* ]] || exit 82
                [[ "${NETWORK_STATUS:-0}" == 0 ]] || exit "$NETWORK_STATUS"
                vm_path='export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
                script=${script/"$vm_path"/}
                [[ "$script" != *'/usr/local/sbin:'* ]] || { printf 'mock 未移除 VM PATH\n' >&2; exit 71; }
                PATH="$NETWORK_BIN:$PATH" bash -s -- "$EXPECTED_ARCH" "$(basename "$(< "$CREDENTIAL_RECORD")")" <<< "$script" ;;
            'sudo bash -c '*)
                if [[ "$4" == *'bmc=$1'* ]]; then
                    token=$(basename "$(< "$CREDENTIAL_RECORD")")
                    [[ "$7" == "/var/lib/bmc-ansible-docker/$token" ]] || exit 67
                    [[ "$4" == *'stop --time 0'* && "$4" == *'test -z '* ]] || exit 66
                    [[ -f "$(< "$CREDENTIAL_RECORD")/identity" ]] || exit 65
                    printf 'remote-cleanup %s\n' "$vm" >> "$RECORD"
                    if [[ "$4" == *'label=bmc-ci='* ]]; then printf 'remote-network-cleanup %s\n' "$vm" >> "$RECORD"; fi
                    PATH="$NETWORK_BIN:$PATH" bash -c "$4" bash "$NETWORK_BIN/bmc" "$7" "$token"
                elif [[ "$4" == *'label=bmc-ci='* ]]; then
                    token=$(basename "$(< "$CREDENTIAL_RECORD")")
                    [[ "$6" == "$token" ]] || exit 67
                    printf 'remote-network-cleanup %s\n' "$vm" >> "$RECORD"
                    cleanup_path='export PATH=/usr/local/bin:$PATH'
                    script=${4/"$cleanup_path"/}
                    [[ "$script" != *'export PATH='* ]] || exit 71
                    PATH="$NETWORK_BIN:$PATH" bash -c "$script" bash "$token"
                fi
                exit "${VERIFY_STATUS:-0}" ;;
            *) printf '未处理 mock 命令 %s\n' "$*" >&2; exit 90 ;;
        esac ;;
    *) exit 89 ;;
esac
SH
mkdir "$work/network-bin"
cat > "$work/network-bin/ansible-playbook" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ "$*" == '-i /example/inventory.ini /example/install.yaml -e ansible_user=fixture' ]] || exit 94
pass=1
[[ ! -f "$NETWORK_STATE.pass" ]] || pass=2
printf '%s\n' "$pass" > "$NETWORK_STATE.pass"
printf 'install %s %s\n' "$MOCK_VM" "$pass" >> "$RECORD"
if [[ -z "${FAIL_VM:-}" || "$MOCK_VM" == "$FAIL_VM" ]]; then
    if [[ "$pass" == "${FAIL_PASS:-1}" && "${RUN_STATUS:-0}" != 0 ]]; then exit "$RUN_STATUS"; fi
fi
changed=7
[[ "$pass" == 1 ]] || changed=${SECOND_CHANGED:-0}
if [[ "$pass" == "${RECAP_PASS:-2}" ]]; then
    [[ "${RECAP_MISSING:-0}" == 0 ]] || exit 0
    printf 'localhost : ok=20 changed=%s unreachable=%s failed=%s skipped=0 rescued=0 ignored=0\n' "$changed" "${RECAP_UNREACHABLE:-0}" "${RECAP_FAILED:-0}"
else
    printf 'localhost : ok=20 changed=%s unreachable=0 failed=0 skipped=0 rescued=0 ignored=0\n' "$changed"
fi
SH
cat > "$work/network-bin/ssh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
pass=$(< "$NETWORK_STATE.pass")
printf 'verify %s %s\n' "$MOCK_VM" "$pass" >> "$RECORD"
[[ "$*" == '-F /dev/null -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/ssh/hosts -o GlobalKnownHostsFile=/dev/null -o IdentitiesOnly=yes -o BatchMode=yes -o IdentityAgent=none -i /ssh/identity -p 22 fixture@127.0.0.1 sudo bash -s' ]] || exit 93
script=$(cat)
# 执行真实服务检查脚本，只替换 VM 的绝对路径。
script=${script//\/usr\/local\/bin\/docker/docker}
script=${script//\/var\/run\/docker.sock/$NETWORK_STATE.sock}
: > "$NETWORK_STATE.sock"
[[ "${SOCKET_MISSING:-0}" == 0 ]] || rm "$NETWORK_STATE.sock"
script=${script/'test -S '/'test -f '}
PATH="$NETWORK_BIN:$PATH" bash -s <<< "$script"
SH
cat > "$work/network-bin/systemctl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'service %s %s %s\n' "$MOCK_VM" "$(< "$NETWORK_STATE.pass")" "$*" >> "$RECORD"
[[ "${VERIFY_STATUS:-0}" == 0 ]] || exit "$VERIFY_STATUS"
case "$*" in
    'show docker.service -p MainPID --value')
        if [[ "$(< "$NETWORK_STATE.pass")" == 2 && "${PID_CHANGED:-0}" == 1 ]]; then printf '456\n'; else printf '%s\n' "${MAIN_PID:-123}"; fi ;;
    'is-active docker') exit "${ACTIVE_STATUS:-0}" ;;
    'is-enabled docker') exit "${ENABLED_STATUS:-0}" ;;
    *) exit 92 ;;
esac
SH
cat > "$work/network-bin/pgrep" <<'SH'
#!/usr/bin/env bash
[[ "$1" == -P && "$2" =~ ^[1-9][0-9]*$ && "$3 $4" == '-x containerd' ]] || exit 91
exit "${CONTAINERD_STATUS:-0}"
SH
cat > "$work/network-bin/bmc" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'bmc %s\n' "$*" >> "$RECORD"
case "$1" in
    ps)
        [[ "${BMC_QUERY_STATUS:-0}" == 0 ]] || exit "$BMC_QUERY_STATUS"
        if [[ ! -f "$NETWORK_STATE.stopped" || "${BMC_STILL_RUNNING:-0}" == 1 ]]; then printf 'owned-ansible\n'; fi ;;
    stop)
        [[ "${BMC_STOP_STATUS:-0}" == 0 ]] || exit "$BMC_STOP_STATUS"
        touch "$NETWORK_STATE.stopped" ;;
    rm) [[ "${BMC_REMOVE_STATUS:-0}" == 0 ]] || exit "$BMC_REMOVE_STATUS" ;;
    *) exit 74 ;;
esac
SH
cat > "$work/network-bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'docker %s\n' "$*" >> "$RECORD"
case "$1" in
    version)
        if [[ $# == 1 ]]; then printf 'Docker version fixture\n'; else printf '%s\n' "${SERVER_VERSION:-29.10.2}"; fi ;;
    info)
        if [[ $# == 1 ]]; then exit "${DOCKER_INFO_STATUS:-0}"; fi
        printf '%s\n' "${DOCKER_ROOT:-/data/docker}" ;;
    ps)
        [[ "$*" == "ps -aq --filter label=bmc-ci=$(basename "$(< "$CREDENTIAL_RECORD")")" ]] || exit 67
        touch "$NETWORK_STATE.server"
        printf 'owned-server\n' ;;
    load) [[ "$*" == "load --input /mnt/bmc/example/ansible-docker/artifacts/$EXPECTED_ARCH/ansible-runtime-$EXPECTED_ARCH.tar" ]] ;;
    network)
        case "$2" in
            ls)
                [[ "$*" == "network ls -q --filter label=bmc-ci=$(basename "$(< "$CREDENTIAL_RECORD")")" ]] || exit 67
                touch "$NETWORK_STATE.network"
                printf 'owned-network\n' ;;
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
hostkey_path=/etc/ssh/ssh_host_ed25519_key.pub
printf '%s\n' "${original//"$hostkey_path"/$work/host.pub}" > "$example/ci.sh"
printf 'ssh-ed25519 fixture-public-key fixture\n' > "$work/host.pub"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" RECORD="$work/commands" IDENTITY="$work/identity"
export CREDENTIAL_RECORD="$work/credentials" HOST_ARCH=arm64 VM_ARCH=aarch64 EXPECTED_ARCH=arm64
export CI_PID_RECORD="$work/ci-pid"
run_ci() { (cd /; exec sh -c 'printf "%s\n" "$$" > "$CI_PID_RECORD"; exec bash "$@"' sh "$example/ci.sh" "$@"); }
cleaned() {
    local vm credentials network
    for vm in lima-rocky-10 lima-ubuntu-26.04; do
        credentials="$CREDENTIAL_RECORD.$vm"
        network="$NETWORK_STATE.$vm"
        if [[ -f "$credentials" ]]; then
            [[ ! -e "$(< "$credentials")" ]] || { cat "$work/output"; fail "退出未清理凭据 $vm"; }
            rm "$credentials"
        fi
        rm -f "$credentials.running"
        [[ ! -e "$network.network" && ! -e "$network.server" && ! -e "$network.client" ]] || fail "退出未清理网络或容器 $vm"
        if [[ -n "${NAME_CONFLICT:-}" ]]; then
            [[ -e "$network.existing-$NAME_CONFLICT" ]] || fail "误删既有 $NAME_CONFLICT $vm"
            rm "$network.existing-$NAME_CONFLICT"
        fi
    done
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
    REQUIRE_OVERLAP=1 run_ci > "$work/output" 2>&1 || { cat "$work/output"; fail '正常并行 CI 失败'; }
    [[ "$(cksum < "$runtime")" == "$before" ]] || fail 'runtime 预检修改了归档'
    cleaned
    [[ $(grep -c '^package$' "$RECORD") == 1 ]] || fail '材料没有只准备一次'
    ! grep -Eq '^(stop|start) ' "$RECORD" || fail 'CI 不得停止或启动 VM'
    for vm in lima-rocky-10 lima-ubuntu-26.04; do
        [[ $(grep -c "shell $vm sudo /mnt/bmc/.* run --rm " "$RECORD") == 1 ]] || fail "$vm runtime 必须只启动一次"
        [[ $(grep -c "^install $vm " "$RECORD") == 2 ]] || fail "$vm 没有安装两遍"
        [[ $(grep -c "^verify $vm " "$RECORD") == 2 ]] || fail "$vm 每遍必须通过 SSH 验证"
        for pass in 1 2; do
            grep -Eq "^BMC_PASS_OK run=ansible-docker-ssh\.[a-zA-Z0-9]+ vm=$vm pass=$pass pid=123$" "$work/output" || fail "$vm 缺少本轮每遍回执"
        done
        [[ $(grep -c "shell $vm cat /proc/sys/kernel/random/boot_id" "$RECORD") == 2 ]] || fail "$vm 未比较 boot ID"
        [[ $(grep -c "^service $vm .* show docker.service -p MainPID --value" "$RECORD") == 2 ]] || fail "$vm 未比较 MainPID"
        [[ $(grep -c "shell $vm rmdir -- /tmp/ansible-docker-ssh" "$RECORD") == 1 ]] || fail "$vm 未独立清理凭据"
        [[ $(grep -c "shell $vm sudo bash -s -- " "$RECORD") == 1 ]] || fail "$vm 未检查 nftables 表和真实网络"
    done
    [[ $(grep -c '^docker network create ' "$RECORD") == 2 ]] || fail '未创建本地自定义 bridge'
    [[ $(grep -c '^host-http ' "$RECORD") == 2 ]] || fail '宿主未检查已发布 HTTP 端口'
    sequence=$(awk '
        /^list .* --format \{\{\.Arch\}\}$/ { print "preflight " $2 }
        /^shell .* uname -r$/ { print "kernel" }
        /^package$/ { print; exit }
    ' "$RECORD")
    [[ "$sequence" == $'preflight lima-rocky-10\npreflight lima-ubuntu-26.04\nkernel\npackage' ]] || fail '预检和打包顺序错误'
    for vm in lima-rocky-10 lima-ubuntu-26.04; do
        sequence=$(awk -v vm="$vm" '
            $2 != vm { next }
            /^shell .* mktemp -d / { print "credentials" }
            /^install / { print "install" }
            /^verify / { print "verify" }
            /^shell .* sudo bash -s -- / { print "network" }
            /^shell .* cat .*boot_id$/ { print "boot" }
            /^shell .* rmdir -- / { print "cleanup" }
        ' "$RECORD")
        [[ "$sequence" == $'boot\ncredentials\ninstall\nverify\ninstall\nverify\nnetwork\nboot\ncleanup' ]] || fail "$vm 安装和验收顺序错误"
    done
    for kind in missing corrupt symlink directory; do
        ROCKY_BUNDLE_KIND="$kind" reject 1
        grep -Fq Rocky "$work/output" || fail "未报告 Rocky 包错误 $kind"
        ! grep -q " mktemp -d " "$RECORD" || fail "Rocky 包 $kind 仍然准备凭据"
        ! grep -q '^install ' "$RECORD" || fail "Rocky 包 $kind 仍然安装"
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
    [[ $(grep -c '^client-http$' "$RECORD" || true) == 2 ]] || fail '客户端没有通过服务名请求 HTTP'
    for bad_http in HTTP_STATUS HTTP_BODY HTTP_TIMEOUT; do
        case "$bad_http" in HTTP_STATUS) value='503 Unavailable' ;; HTTP_BODY) value=wrong ;; HTTP_TIMEOUT) value=1 ;; esac
        export "$bad_http=$value"
        if [[ "$bad_http" == HTTP_TIMEOUT ]]; then reject 124; else reject 1; fi
        unset "$bad_http"
        [[ $(grep -c '^client-http$' "$RECORD") == 20 ]] || fail 'HTTP 失败没有有界重试'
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
    [[ $(grep -c '^install ' "$RECORD") == 4 ]] || fail '网络失败没有等待双方完成安装'
    for failure in RECAP_MISSING RECAP_FAILED RECAP_UNREACHABLE; do
        export "$failure=1"
        RECAP_PASS=1 reject 1
        ! grep -q '^verify ' "$RECORD" || fail '第一遍 recap 非法仍执行服务检查'
        ! grep -q '^install .* 2$' "$RECORD" || fail '第一遍 recap 非法仍执行第二遍'
        RECAP_PASS=2 reject 1
        unset "$failure"
    done
    SECOND_CHANGED=1 reject 1
    for mode in old-only duplicate token vm pass order pid-zero pid-change; do
        RECEIPT_MODE="$mode" reject 1
        ! grep -q '^docker network create ' "$RECORD" || fail "非法回执仍执行网络验收 $mode"
        if [[ "$mode" == old-only ]]; then
            ! grep -q '^install ' "$RECORD" || fail '老回执场景不应执行安装脚本'
        fi
    done
    MISSING_RECEIPT=1 reject 1
    FAIL_PASS=2 RUN_STATUS=34 reject 34
    grep -Fq 'ansible-playbook pass=1 status=0' "$work/output" || fail '缺少第一遍独立退出码'
    grep -Fq 'ansible-playbook pass=2 status=34' "$work/output" || fail '缺少第二遍独立退出码'
    for failure in ACTIVE_STATUS ENABLED_STATUS CONTAINERD_STATUS; do
        export "$failure=35"
        reject 35
        unset "$failure"
    done
    SERVER_VERSION=wrong reject 1
    DOCKER_ROOT=wrong reject 1
    MAIN_PID=0 reject 1
    SOCKET_MISSING=1 reject 1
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
    [[ $(grep -c '^install ' "$RECORD") == 2 ]] || fail '安装失败未等待两台 VM'
    FAIL_VM=lima-rocky-10 RUN_STATUS=34 REQUIRE_OVERLAP=1 reject 34
    [[ $(grep -c '^install lima-ubuntu-26.04 ' "$RECORD") == 2 ]] || fail '单 VM 失败影响另一 VM 安装'
    grep -Fq '完成 vm=lima-ubuntu-26.04' "$work/output" || fail '单 VM 失败未等待另一 VM 完成'
    VERIFY_STATUS=35 reject 35
    [[ $(grep -c '^install ' "$RECORD") == 2 ]] || fail '验收失败未等待两台 VM'
    UPLOAD_STATUS=37 reject 37
    ! grep -q '^install ' "$RECORD" || fail '上传凭据失败仍然安装'
    HOSTKEY_STATUS=38 reject 38
    ! grep -q '^install ' "$RECORD" || fail '准备主机公钥失败仍然安装'
    for scenario in INT TERM INT-stop-failure TERM-query-failure TERM-still-running TERM-remove-failure INT-daemon-failure TERM-daemon-failure; do
        signal=${scenario%%-*}
        export BMC_STOP_STATUS=0 BMC_QUERY_STATUS=0 BMC_STILL_RUNNING=0 BMC_REMOVE_STATUS=0 DOCKER_INFO_STATUS=0
        retain=0
        case "$scenario" in
            *-stop-failure) BMC_STOP_STATUS=49; retain=1 ;;
            *-query-failure) BMC_QUERY_STATUS=49; retain=1 ;;
            *-still-running) BMC_STILL_RUNNING=1; retain=1 ;;
            *-remove-failure) BMC_REMOVE_STATUS=49; retain=1 ;;
            *-daemon-failure) DOCKER_INFO_STATUS=49 ;;
        esac
        : > "$RECORD"
        # 既有进程与 CI 同时运行，不能被 worker 组信号波及。
        sleep 1000 &
        unrelated=$!
        (
            for attempt in {1..500}; do
                [[ ! -p "$CREDENTIAL_RECORD.lima-rocky-10.fifo" || ! -p "$CREDENTIAL_RECORD.lima-ubuntu-26.04.fifo" ]] || break
                sleep 0.02
            done
            [[ -f "$CREDENTIAL_RECORD.lima-rocky-10.worker" && -f "$CREDENTIAL_RECORD.lima-ubuntu-26.04.worker" ]] || exit 68
            kill -s "$signal" "$(< "$CI_PID_RECORD")"
            for attempt in {1..100}; do
                kill -0 "$(< "$CI_PID_RECORD")" 2>/dev/null || exit 0
                sleep 0.02
            done
            touch "$work/signal-timeout"
            # 超时只释放测试自己的阻塞后代，让 RED 有界返回。
            for vm in lima-rocky-10 lima-ubuntu-26.04; do
                kill -TERM "$(< "$CREDENTIAL_RECORD.$vm.grandchild")" 2>/dev/null || :
            done
        ) &
        sender=$!
        status=0
        SIGNAL_HOLD=1 REQUIRE_OVERLAP=1 run_ci > "$work/output" 2>&1 || status=$?
        wait "$sender" || fail '未能向父进程发送信号'
        [[ ! -e "$work/signal-timeout" ]] || fail "$signal 未终止阻塞的子孙进程，父 wait 卡住"
        kill -0 "$unrelated" 2>/dev/null || fail "$signal 误杀既有进程"
        kill "$unrelated"
        wait "$unrelated" 2>/dev/null || :
        expected=130
        [[ "$signal" != TERM ]] || expected=143
        [[ "$status" == "$expected" ]] || { cat "$work/output"; fail "$signal 退出码 $status != $expected"; }
        if [[ "$scenario" == *-failure || "$retain" == 1 ]]; then
            grep -q '本轮远端资源清理失败' "$work/output" || fail '远端清理失败没有日志'
        fi
        if [[ "$DOCKER_INFO_STATUS" != 0 ]]; then
            grep -q 'Docker.*无法确认' "$work/output" || fail 'Docker daemon 不可达未报告网络清理无法确认'
            ! grep -q '^docker ps ' "$RECORD" || fail 'Docker daemon 不可达仍然查询资源'
        else
            grep -q '^docker network rm owned-network' "$RECORD" || { cat "$work/output"; fail '停止确认失败后未继续清理网络'; }
        fi
        ! grep -q '已清理' "$work/output" || fail '中断时虚称已清理'
        for vm in lima-rocky-10 lima-ubuntu-26.04; do
            worker=$(< "$CREDENTIAL_RECORD.$vm.worker")
            ! kill -0 "$worker" 2>/dev/null || fail "$signal 后 VM 子进程仍存活"
            for kind in limactl child grandchild; do
                descendant=$(< "$CREDENTIAL_RECORD.$vm.$kind")
                ! kill -0 "$descendant" 2>/dev/null || fail "$signal 后 $kind 仍存活"
                rm "$CREDENTIAL_RECORD.$vm.$kind"
            done
            rm "$CREDENTIAL_RECORD.$vm.worker" "$CREDENTIAL_RECORD.$vm.fifo"
            grep -Fq "remote-cleanup $vm" "$RECORD" || { cat "$work/output"; fail "$signal 未清理本轮远端资源 $vm"; }
            [[ $(grep -c "shell $vm sudo /mnt/bmc/.* run --rm " "$RECORD") == 1 ]] || { cat "$work/output"; fail "$signal 后仍启动新 runtime"; }
            ! grep -q "^install $vm 2$" "$RECORD" || fail "$signal 后仍开始第二遍安装"
            if [[ "$retain" == 1 ]]; then
                directory=$(< "$CREDENTIAL_RECORD.$vm")
                [[ -s "$directory/identity" && -s "$directory/hosts" ]] || fail '停止未确认却删除凭据'
                [[ "$(ls -ld "$directory")" == drwx------* ]] || fail '保留凭据目录权限不是 0700'
                grep -Fq "保留临时凭据目录：$directory" "$work/output" || fail '未打印保留凭据目录'
                grep -q '确认.*停止.*删除' "$work/output" || fail '未打印停止确认后的恢复提示'
                ! grep -Fq "$directory/identity" "$work/output" || fail '日志应只打印目录'
                ! grep -Fq "shell $vm rm -f -- $directory" "$RECORD" || fail '停止未确认仍尝试删除凭据'
                rm -rf -- "$directory"
            fi
            grep -Fq "remote-network-cleanup $vm" "$RECORD" || fail '未单独尝试网络资源清理'
            rm -f "$NETWORK_STATE.$vm.stopped"
        done
        cleaned
        unset BMC_STOP_STATUS BMC_QUERY_STATUS BMC_STILL_RUNNING BMC_REMOVE_STATUS DOCKER_INFO_STATUS
    done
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
grep -Fq 'ansible_ssh_pipelining=true' "$example/inventory.ini" || fail '未启用 SSH pipelining'
grep -Fq 'ansible_become=true' "$example/inventory.ini"
grep -Fq 'ansible_python_interpreter=/usr/bin/python3' "$example/inventory.ini"
grep -Fq 'ansible_ssh_private_key_file=/ssh/identity' "$example/inventory.ini"
for setting in 'StrictHostKeyChecking=yes' 'UserKnownHostsFile=/ssh/hosts' 'GlobalKnownHostsFile=/dev/null' 'IdentitiesOnly=yes' 'BatchMode=yes' 'IdentityAgent=none'; do
    grep -Fq "$setting" "$example/inventory.ini" || fail "缺少 SSH 约束 $setting"
done
printf '%s\n' 'ansible-docker CI mock 测试通过'

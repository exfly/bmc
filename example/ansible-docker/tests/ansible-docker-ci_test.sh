#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/ansible-docker.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[[ -f "$root/example/ansible-docker/ci.sh" ]] || fail '缺少 ci.sh'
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
cp "$BUNDLE_FIXTURE" "$out/docker-offline-29.9.3-$EXPECTED_ARCH.tar.gz"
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
            'sudo bash -c '*) exit "${VERIFY_STATUS:-0}" ;;
            *) printf '未处理 mock 命令 %s\n' "$*" >&2; exit 90 ;;
        esac ;;
    *) exit 89 ;;
esac
SH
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
    done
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

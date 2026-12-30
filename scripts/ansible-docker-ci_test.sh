#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[[ -f "$root/example/ansible-docker/ci.sh" ]] || fail '缺少 ci.sh'
mkdir -p "$work/project/example/ansible-docker/files" "$work/bin"
example="$work/project/example/ansible-docker"
cp "$root/example/ansible-docker/"{ci.sh,inventory.ini,install.yaml} "$example/"
printf identity-fixture > "$work/identity"
cat > "$example/package.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[[ $# == 0 ]] || exit 99
printf 'package\n' >> "$RECORD"
[[ "${PACKAGE_STATUS:-0}" == 0 ]] || exit "$PACKAGE_STATUS"
[[ "${PACKAGE_EMPTY:-0}" == 0 ]] || exit 0
out="$(dirname "$0")/artifacts/$EXPECTED_ARCH"
mkdir -p "$out"
[[ ! -f "$RUNTIME_FIXTURE" ]] || cp "$RUNTIME_FIXTURE" "$out/ansible-runtime-$EXPECTED_ARCH.tar"
[[ ! -f "$BMC_FIXTURE" ]] || cp -p "$BMC_FIXTURE" "$out/bmc-$EXPECTED_ARCH"
cp "$BUNDLE_FIXTURE" "$out/docker-offline-29.9.3-$EXPECTED_ARCH.tar.gz"
SH
cat > "$work/bin/uname" <<'SH'
#!/bin/sh
printf '%s\n' "$HOST_ARCH"
SH
cat > "$work/bin/limactl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$RECORD"
[[ "$2" == lima-rocky-10 ]] || exit 98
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
            'test -d /mnt/bmc/example/ansible-docker') exit "${SHARE_STATUS:-0}" ;;
            'test -x /mnt/bmc/example/ansible-docker/artifacts/'*'/bmc-'*) exit "${BMC_SHARE_STATUS:-0}" ;;
            'test -f /mnt/bmc/example/ansible-docker/artifacts/'*'/ansible-runtime-'*) exit "${RUNTIME_SHARE_STATUS:-0}" ;;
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
    runtime="$work/runtime.tar"
    bmc="$work/bmc"
    export RUNTIME_FIXTURE="$runtime" BMC_FIXTURE="$bmc" BUNDLE_FIXTURE="$work/bundle.tar.gz"
    tar -czf "$BUNDLE_FIXTURE" -C "$example/files" .
    rm -rf "$example/artifacts"
    runtime_fixture
    printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000%b\000' "$machine" > "$bmc"
    chmod +x "$bmc"
    PACKAGE_EMPTY=1 reject 1
    grep -q '^package$' "$RECORD" || fail '没有先准备产物'
    ! grep -Eq '^(stop|start)' "$RECORD" || fail '准备后缺材料仍然重启'
    : > "$RECORD"
    before=$(cksum < "$runtime")
    run_ci > "$work/output" 2>&1 || { cat "$work/output"; fail '正常 CI 失败'; }
    [[ "$(cksum < "$runtime")" == "$before" ]] || fail 'runtime 预检修改了归档'
    cleaned
    for shared in 'test -d /mnt/bmc/example/ansible-docker' "test -x /mnt/bmc/example/ansible-docker/artifacts/$EXPECTED_ARCH/bmc-$EXPECTED_ARCH" "test -f /mnt/bmc/example/ansible-docker/artifacts/$EXPECTED_ARCH/ansible-runtime-$EXPECTED_ARCH.tar"; do
        checks=$(grep -F "shell lima-rocky-10 $shared" "$RECORD" | wc -l | tr -d ' ')
        if [[ "$shared" == 'test -d '* ]]; then
            [[ "$checks" == 3 ]] || fail '目录须在准备前、停机前和启动后检查'
        else
            [[ "$checks" == 2 ]] || fail '共享文件须在停机前和启动后都检查'
        fi
        sequence=$(grep -E "^(stop |start |shell lima-rocky-10 $shared$)" "$RECORD")
        expected="shell lima-rocky-10 $shared"$'\nstop lima-rocky-10\nstart lima-rocky-10\n'"shell lima-rocky-10 $shared"
        if [[ "$shared" == 'test -d '* ]]; then expected="shell lima-rocky-10 $shared"$'\n'"$expected"; fi
        [[ "$sequence" == "$expected" ]] || fail '共享检查重启顺序错误'
    done
    actual=$(grep -E '^(package|stop |start |shell .*sudo /mnt/bmc/example/ansible-docker/artifacts/)' "$RECORD")
    [[ "$actual" == "package"$'\nstop lima-rocky-10\nstart lima-rocky-10\n'"shell lima-rocky-10 sudo /mnt/bmc/example/ansible-docker/artifacts/$EXPECTED_ARCH/bmc-$EXPECTED_ARCH "* ]] || fail 'package/stop/start/run 顺序错误'
    PACKAGE_STATUS=31 reject 31
    ! grep -Eq '^(stop|start) ' "$RECORD" || fail '打包失败仍然重启'
    printf broken > "$BUNDLE_FIXTURE"
    reject 1
    ! grep -Eq '^(stop|start)' "$RECORD" || fail '生成离线包损坏仍然重启'
    tar -czf "$BUNDLE_FIXTURE" -C "$example/files" .
    STOP_STATUS=32 reject 32
    ! grep -q '^start ' "$RECORD" || fail '停止失败仍然启动'
    START_STATUS=33 reject 33
    [[ "$(grep -c '^shell ' "$RECORD")" == 4 ]] || fail '启动失败后仍然进入 VM'
    RUN_STATUS=34 reject 34
    ! grep -q 'shell lima-rocky-10 sudo bash' "$RECORD" || fail '运行失败仍然检查服务'
    VERIFY_STATUS=35 reject 35
    UPLOAD_STATUS=37 reject 37
    HOSTKEY_STATUS=38 reject 38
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

#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
mkdir -p "$work/bin" "$work/other cwd"
export RECORD="$work/record"
cat > "$work/bin/limactl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$PWD" "$@" > "$RECORD"
exit "${LIMACTL_STATUS:-0}"
STUB
chmod +x "$work/bin/limactl"
export PATH="$work/bin:$PATH"
failures=0
fail() { printf '%s\n' "$*" >&2; failures=$((failures + 1)); }

for cwd in "$root" "$work/other cwd"; do
    for choice in default rocky10 ubuntu2604; do
        config=lima-rocky-10.yaml
        args=()
        if [[ "$choice" != default ]]; then args=("$choice"); fi
        if [[ "$choice" == ubuntu2604 ]]; then config=lima-ubuntu-26.04.yaml; fi
        status=0
        (cd "$cwd" && bash "$root/limacli.sh" ${args[@]+"${args[@]}"}) > "$work/output" 2>&1 || status=$?
        printf '%s\n' "$root" start --param "project=$root" "./$config" > "$work/expected"
        if [[ "$status" != 0 ]] || ! cmp -s "$work/expected" "$RECORD"; then
            fail "选择失败：${choice}，调用目录 ${cwd}，退出码 $status"
        fi
    done
done

for invalid in unknown '' --help 'rocky10 extra' 'ubuntu2604 extra'; do
    args=("$invalid")
    case "$invalid" in
        'rocky10 extra') args=(rocky10 extra) ;;
        'ubuntu2604 extra') args=(ubuntu2604 extra) ;;
    esac
    rm -f "$RECORD"
    status=0
    bash "$root/limacli.sh" "${args[@]}" > "$work/output" 2>&1 || status=$?
    if [[ "$status" == 0 || -e "$RECORD" ]] ||
       ! grep -Eq '(Usage|用法).*rocky10.*ubuntu2604' "$work/output"; then
        fail "非法参数未安全拒绝：[$invalid]，退出码 $status"
    fi
done
status=0
LIMACTL_STATUS=23 bash "$root/limacli.sh" ubuntu2604 > "$work/output" 2>&1 || status=$?
[[ "$status" == 23 ]] || fail "limactl 错误码丢失：$status"

if [[ ! -f "$root/lima-ubuntu-26.04.yaml" ]]; then
    fail '缺少 Ubuntu 配置'
else
    rocky=$(< "$root/lima-rocky-10.yaml")
    ubuntu=$(grep -vE '^  (#|internal_netplanOptional:)' "$root/lima-ubuntu-26.04.yaml")
    grep -Fxq '  internal_netplanOptional: "true"' "$root/lima-ubuntu-26.04.yaml" || fail '缺少 Ubuntu 首次启动网络等待设置'
    [[ "${rocky%%images:*}" == "${ubuntu%%images:*}" ]] || fail '挂载、参数或资源配置与 Rocky 不同'
    for image in amd64 arm64; do
        grep -Fxq -- "- location: https://cloud-images.ubuntu.com/releases/resolute/release/ubuntu-26.04-server-cloudimg-$image.img" \
            "$root/lima-ubuntu-26.04.yaml" || fail "缺少 Ubuntu 官方镜像：$image"
    done
    for arch in x86_64 aarch64; do
        grep -Fxq "  arch: $arch" "$root/lima-ubuntu-26.04.yaml" || fail "缺少架构：$arch"
    done
fi
[[ "$failures" == 0 ]] || exit 1
printf '%s\n' 'limacli 测试通过'

#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
temp_root=${TMPDIR:-/tmp}
if [[ -n "${CLAUDE_JOB_DIR:-}" ]]; then temp_root=$CLAUDE_JOB_DIR/tmp; fi
work=$(mktemp -d "$temp_root/limacli-test.XXXXXX")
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

unset LIMA_ROCKY_IMAGE_BASE_URL LIMA_UBUNTU_IMAGE_BASE_URL
for cwd in "$root" "$work/other cwd"; do
    for choice in default rocky10 ubuntu2604; do
        config=lima-rocky-10.yaml
        original='https://dl[.]rockylinux[.]org/pub/rocky'
        base=https://mirrors.aliyun.com/rockylinux
        args=()
        if [[ "$choice" != default ]]; then args=("$choice"); fi
        if [[ "$choice" == ubuntu2604 ]]; then
            config=lima-ubuntu-26.04.yaml
            original='https://cloud-images[.]ubuntu[.]com/releases'
            base=https://mirrors.nju.edu.cn/ubuntu-cloud-images/releases
        fi
        status=0
        (cd "$cwd" && bash "$root/limacli.sh" ${args[@]+"${args[@]}"}) > "$work/output" 2>&1 || status=$?
        printf '%s\n' "$root" start --param "project=$root" --set ".images[].location |= sub(\"^$original/\"; \"$base/\")" "./$config" > "$work/expected"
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
for choice in rocky10 ubuntu2604; do
    case "$choice" in
        rocky10) variable=LIMA_ROCKY_IMAGE_BASE_URL; original='https://dl[.]rockylinux[.]org/pub/rocky'; config=lima-rocky-10.yaml ;;
        ubuntu2604) variable=LIMA_UBUNTU_IMAGE_BASE_URL; original='https://cloud-images[.]ubuntu[.]com/releases'; config=lima-ubuntu-26.04.yaml ;;
    esac
    for base in https://mirror.example/images https://mirror.example:8443/path%20name+extra///; do
        trimmed=${base%/}; while [[ "$trimmed" == */ ]]; do trimmed=${trimmed%/}; done
        status=0
        env "$variable=$base" bash "$root/limacli.sh" "$choice" > "$work/output" 2>&1 || status=$?
        printf '%s\n' "$root" start --param "project=$root" --set ".images[].location |= sub(\"^$original/\"; \"$trimmed/\")" "./$config" > "$work/expected"
        [[ "$status" == 0 ]] && cmp -s "$work/expected" "$RECORD" || fail "镜像源没有安全传给 --set：$choice $base"
    done
    official=${original//\[.\]/.}
    env "$variable=$official" bash "$root/limacli.sh" "$choice" > "$work/output" 2>&1
    printf '%s\n' "$root" start --param "project=$root" "./$config" > "$work/expected"
    cmp -s "$work/expected" "$RECORD" || fail "官方覆盖不应添加 --set：$choice"
    for invalid in '' http://mirror.example https:// 'https://mirror.example/$(touch bad)' 'https://mirror.example/" | .cpus = 99 | "' $'https://mirror.example/\nextra' 'https://mirror.example/?query'; do
        rm -f "$RECORD"
        status=0
        env "$variable=$invalid" bash "$root/limacli.sh" "$choice" > "$work/output" 2>&1 || status=$?
        [[ "$status" != 0 && ! -e "$RECORD" ]] || fail "非法镜像源仍然调用 Lima：$choice [$invalid]"
        grep -Fq "$variable" "$work/output" || fail "镜像源错误缺少变量名：$choice"
    done
    status=0
    env "$variable=https://mirror.example" LIMACTL_STATUS=27 bash "$root/limacli.sh" "$choice" > "$work/output" 2>&1 || status=$?
    [[ "$status" == 27 ]] || fail "自定义源丢失 Lima 错误码：$status"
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

#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
mkdir -p "$work/bin" "$work/repos" "$work/rpms"
# 执行实际容器脚本至下载完成，仅替换临时容器中的路径。
script=
capturing=false
while IFS= read -r line; do
    [[ "$line" != 'arch=$1' ]] || capturing=true
    [[ "$line" != 'cp /etc/pki/rpm-gpg/'* ]] || break
    if "$capturing"; then script+="$line"$'\n'; fi
done < "$root/example/ansible-docker/package.sh"
[[ -n "$script" ]] || fail '没有找到容器下载脚本'
script=${script//\/etc\/yum.repos.d/$work/repos}
script=${script//\/out\/rpms/$work/rpms}
cat > "$work/bin/dnf" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'dnf %s\n' "$*" >> "$RECORD"
if [[ "$*" == *repoquery* ]]; then printf '6.12.0-264.29.1.el10_3.%s\n' "$RPM_ARCH"; fi
if [[ "$*" == *download* && "$*" == *kernel-modules-extra-* ]]; then exit "${EXACT_STATUS:-0}"; fi
SH
cat > "$work/bin/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'curl %s\n' "$*" >> "$RECORD"
[[ "${CURL_STATUS:-0}" == 0 ]] || exit "$CURL_STATUS"
while [[ "$1" != --output ]]; do shift; done
printf rpm > "$2"
SH
cat > "$work/bin/rpm" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
    -q) printf '10.3\n' ;;
    -qp) name=${!#}; name=${name##*/}; printf '%s\n' "${RPM_NAME:-${name%.rpm}}" ;;
    *) exit 91 ;;
esac
SH
printf '#!/bin/sh\nexit 99\n' > "$work/bin/uname"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" RECORD="$work/commands"
run() { : > "$RECORD"; bash -euo pipefail -c "$script" -- "$RPM_ARCH" "$@" > "$work/output" 2>&1; }
reject() {
    if run "$@"; then fail '接受了非法版本或下载错误'; fi
}
for RPM_ARCH in aarch64 x86_64; do
    export RPM_ARCH
    target="6.12.0-264.16.1.el10_3.$RPM_ARCH"
    run "$target" || { cat "$work/output"; fail '目标版本下载失败'; }
    grep -Fq "kernel-modules-extra-$target" "$RECORD" || fail '没有优先下载精确目标版本'
    ! grep -q repoquery "$RECORD" || fail '指定目标仍然查询 latest'
    ! grep -q '^curl ' "$RECORD" || fail '精确下载成功仍然使用直链'
    EXACT_STATUS=1 run "$target" || { cat "$work/output"; fail '国内直链回退失败'; }
    for package in kernel-modules kernel-modules-extra; do
        grep -Fq "https://mirrors.aliyun.com/rockylinux/10.3/BaseOS/$RPM_ARCH/os/Packages/k/$package-$target.rpm" "$RECORD" || fail "缺少国内精确版本直链 $package"
    done
    EXACT_STATUS=1 run "$target" https://dl.rockylinux.org/pub/rocky https://dl.rockylinux.org/pub/rocky || fail '官方覆盖回退失败'
    for package in kernel-modules kernel-modules-extra; do
        grep -Fq "https://dl.rockylinux.org/pub/rocky/10.3/BaseOS/$RPM_ARCH/os/Packages/k/$package-$target.rpm" "$RECORD" || fail "缺少官方覆盖精确版本直链 $package"
    done
    EXACT_STATUS=1 run "$target" https://rpm.example https://fallback.example/path%20name+extra || fail '自定义文件源回退失败'
    for package in kernel-modules kernel-modules-extra; do
        grep -Fq "https://fallback.example/path%20name+extra/10.3/BaseOS/$RPM_ARCH/os/Packages/k/$package-$target.rpm" "$RECORD" || fail "自定义回退丢失版本或架构：$package"
    done
    grep -Fq 'install_weak_deps=False' "$RECORD" || fail '丢失硬依赖限制'
    EXACT_STATUS=1 CURL_STATUS=22 reject "$target"
    EXACT_STATUS=1 RPM_NAME=wrong reject "$target"
    run || fail '独立打包不再支持 latest 默认'
    grep -q repoquery "$RECORD" || fail '默认没有查询 latest'
    grep -Fq "kernel-modules-extra-6.12.0-264.29.1.el10_3.$RPM_ARCH" "$RECORD" || fail '默认没有使用仓库版本'
    EXACT_STATUS=1 reject
    ! grep -q '^curl ' "$RECORD" || fail '无显式目标仍然尝试直链'
    for invalid in latest '6.12.0-264.16.1.el9.aarch64' "6.12.0-264.16.1.el10_3.other" '../bad' $'6.12.0-264.16.1.el10_3.aarch64\nextra'; do
        reject "$invalid"
        ! grep -q '^dnf ' "$RECORD" || fail '非法目标仍然调用 dnf'
        grep -q '内核版本或架构非法' "$work/output" || fail '缺少非法目标说明'
    done
done
printf '%s\n' 'ansible-docker 精确内核 mock 测试通过'

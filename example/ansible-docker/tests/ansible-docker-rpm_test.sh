#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
# 执行实际容器脚本的源配置段，只把系统目录替换到临时目录。
script=
capturing=false
while IFS= read -r line; do
    [[ "$line" != 'arch=$1' ]] || capturing=true
    [[ "$line" != 'dnf --setopt='* ]] || break
    if "$capturing"; then script+="$line"$'\n'; fi
done < "$root/example/ansible-docker/package.sh"
[[ -n "$script" ]] || fail '没有找到 RPM 源配置段'
script=${script//\/etc\/yum.repos.d/$work/repos}
mkdir -p "$work/bin" "$work/repos"
cat > "$work/bin/rpm" <<'SH'
#!/usr/bin/env bash
[[ "$*" == '-q --qf %{VERSION} rocky-release' ]] || exit 91
printf '%s' "$ROCKY_RELEASE"
SH
chmod +x "$work/bin/rpm"
export PATH="$work/bin:$PATH"
for ROCKY_RELEASE in 10.3 10.1; do
    export ROCKY_RELEASE
    bash -euo pipefail -c "$script" -- aarch64
    for repository in BaseOS AppStream CRB extras; do
        grep -Fxq "baseurl=https://mirrors.aliyun.com/rockylinux/$ROCKY_RELEASE/$repository/\$basearch/os/" "$work/repos/offline.repo" || fail "RPM 源没有使用容器版本 $ROCKY_RELEASE/$repository"
    done
    for setting in gpgcheck=1 sslverify=1 gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-10; do
        [[ $(grep -Fxc "$setting" "$work/repos/offline.repo") == 4 ]] || fail "RPM 源缺少 $setting"
    done
    rm "$work/repos/offline.repo"
done
ROCKY_RELEASE=10.3 bash -euo pipefail -c "$script" -- aarch64 '' https://rpm.example/path%20name+extra https://fallback.example
for repository in BaseOS AppStream CRB extras; do
    grep -Fxq "baseurl=https://rpm.example/path%20name+extra/10.3/$repository/\$basearch/os/" "$work/repos/offline.repo" || fail "自定义 RPM 源没有保留版本和仓库：$repository"
done
rm "$work/repos/offline.repo"
for ROCKY_RELEASE in '' 9.7 '10.3/../../' $'10.3\n10.2'; do
    export ROCKY_RELEASE
    if bash -euo pipefail -c "$script" -- aarch64 > "$work/error" 2>&1; then fail "接受了错误 Rocky 版本：$ROCKY_RELEASE"; fi
    grep -q 'Rocky 10 版本非法' "$work/error" || fail '缺少版本错误信息'
    [[ ! -e "$work/repos/offline.repo" ]] || fail '错误版本仍写入 RPM 源'
done
! grep -Fq /out/metadata "$root/example/ansible-docker/package.sh" || fail '仍生成 rocky-deps metadata'
printf '%s\n' 'ansible-docker RPM 源测试通过（不代表联网检查）'

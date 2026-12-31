#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
temp_root=${TMPDIR:-/tmp}
if [[ -n "${CLAUDE_JOB_DIR:-}" ]]; then temp_root=$CLAUDE_JOB_DIR/tmp; fi
work=$(mktemp -d "$temp_root/dockerfile-sources.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
mkdir -p "$work/bin" "$work/apk" "$work/apt/sources.list.d"
# macOS sed 的 -i 接口不同，执行容器命令时使用已有 GNU sed。
if [[ "$(uname -s)" == Darwin ]]; then
    gnu_sed=$(command -v gsed || true)
    [[ -n "$gnu_sed" ]] || gnu_sed=/opt/homebrew/bin/gsed
    [[ -x "$gnu_sed" ]] || fail '缺少用于容器 RUN 测试的 GNU sed'
    ln -s "$gnu_sed" "$work/bin/sed"
fi
cat > "$work/bin/apk" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$RECORD"
SH
cat > "$work/bin/apt-get" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$RECORD.apt"
cat "$APT_SOURCES" >> "$RECORD.apt"
exit "${APT_STATUS:-0}"
SH
export APT_SOURCES="$work/apt/sources.list.d/debian.sources"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" RECORD="$work/record"
# 运行正式 RUN 内容；替换系统路径，包管理器不联网。
run_commands() {
    local file=$1 line command= collecting=false
    while IFS= read -r line; do
        case "$line" in RUN\ *) collecting=true; line=${line#RUN } ;; esac
        if "$collecting"; then
            if [[ "$line" == *\\ ]]; then command+="${line%\\}"; continue; fi
            command+="$line"$'\n'; collecting=false
        fi
    done < "$file"
    command=${command//\/etc\/apk/$work/apk}
    command=${command//\/etc\/apt/$work/apt}
    command=${command//\/var\/lib\/apt\/lists/$work/lists}
    # 示例后面的 touch/mv 不属于包源行为。
    command=${command%%RUN*}
    (cd "$work"; sh -eu -c "$command") > "$work/output" 2>&1
}
alpine="$root/Dockerfile.example"
debian="$root/example/ansible-docker/Dockerfile"
for file in "$alpine" "$debian"; do
    grep -Fxq 'ARG DOCKER_REGISTRY=docker.1ms.run' "$file" || fail "$file 缺少 registry 默认"
done
for required in 'ARG BMC_DOCKER_REGISTRY=${DOCKER_REGISTRY:-docker.1ms.run}' 'ARG BMC_DOCKER_REGISTRY=${BMC_DOCKER_REGISTRY%%//*}' 'FROM ${BMC_DOCKER_REGISTRY%/}/library/alpine:edge AS build'; do
    grep -Fxq "$required" "$alpine" || fail "$alpine 基础镜像未安全处理 registry 尾斜杠"
done
grep -Fxq 'FROM ${DOCKER_REGISTRY:-docker.1ms.run}/library/debian:13' "$debian" || fail "$debian 基础镜像未使用 registry"
! grep -q '^# syntax=' "$alpine" || fail '示例仍依赖外部 frontend'
! grep -Eiq 'trusted=yes|allow-unauthenticated|allow-insecure|Verify-Peer=false|Verify-Host=false' "$debian" || fail '不能关闭仓库签名或 TLS 校验'
for mirror in https://mirrors.tuna.tsinghua.edu.cn/alpine https://apk.example:8443/path%20name+extra///; do
    export ALPINE_MIRROR=$mirror
    printf 'https://dl-cdn.alpinelinux.org/alpine/edge/main\nhttps://dl-cdn.alpinelinux.org/alpine/edge/community\n' > "$work/apk/repositories"
    : > "$RECORD"
    run_commands "$alpine" || { cat "$work/output"; fail 'APK 源配置失败'; }
    base=$mirror; while [[ "$base" == */ ]]; do base=${base%/}; done
    for repo in main community; do grep -Fxq "$base/edge/$repo" "$work/apk/repositories" || fail "APK 丢失 $repo"; done
    grep -Fxq -- "--repository=$base/edge/testing/" "$RECORD" || fail 'testing 未与普通 APK 源统一 HTTPS'
done
for required in 'ARG DEBIAN_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/debian' 'ARG DEBIAN_SECURITY_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/debian-security'; do
    grep -Fxq "$required" "$debian" || fail "Debian 缺少国内默认：$required"
done
for pair in 'https://mirrors.tuna.tsinghua.edu.cn/debian https://mirrors.tuna.tsinghua.edu.cn/debian-security' 'https://deb.debian.org/debian https://deb.debian.org/debian-security' 'https://apt.example:8443/path%20name+extra/// https://security.example/debian///'; do
    read -r DEBIAN_MIRROR DEBIAN_SECURITY_MIRROR <<< "$pair"
    export DEBIAN_MIRROR DEBIAN_SECURITY_MIRROR
    printf 'Types: deb\nURIs: http://deb.debian.org/debian\nSuites: trixie trixie-updates\nComponents: main\n\nTypes: deb\nURIs: http://deb.debian.org/debian-security\nSuites: trixie-security\nComponents: main\n' > "$work/apt/sources.list.d/debian.sources"
    : > "$RECORD.apt"
    run_commands "$debian" || { cat "$work/output"; fail 'APT 源配置失败'; }
    main=$DEBIAN_MIRROR; security=$DEBIAN_SECURITY_MIRROR
    while [[ "$main" == */ ]]; do main=${main%/}; done
    while [[ "$security" == */ ]]; do security=${security%/}; done
    awk '/^update$/ { count++ } count == 1 { print }' "$RECORD.apt" > "$work/bootstrap"
    grep -Fxq "URIs: http://${main#https://}" "$work/bootstrap" || fail '证书引导未使用指定主仓库的 HTTP 源'
    grep -Fxq "URIs: http://${security#https://}" "$work/bootstrap" || fail '证书引导未使用指定 security 的 HTTP 源'
    grep -Fxq 'install -y --no-install-recommends ca-certificates' "$work/bootstrap" || fail '证书安装前就切换了 HTTPS'
    awk '/^update$/ { count++ } count == 2 { print }' "$RECORD.apt" > "$work/https"
    grep -Fxq "URIs: $main" "$work/https" || fail '证书安装后未切换主仓库到 HTTPS'
    grep -Fxq "URIs: $security" "$work/https" || fail '证书安装后未切换 security 到 HTTPS'
    grep -Fxq "URIs: $main" "$work/apt/sources.list.d/debian.sources" || fail 'APT 主仓库源未使用参数'
    grep -Fxq "URIs: $security" "$work/apt/sources.list.d/debian.sources" || fail 'APT security 源未使用参数'
    grep -Fxq 'Suites: trixie trixie-updates' "$work/apt/sources.list.d/debian.sources" || fail '丢失 Debian 版本'
done
for variable in ALPINE_MIRROR DEBIAN_MIRROR DEBIAN_SECURITY_MIRROR; do
    file=$debian; [[ "$variable" != ALPINE_MIRROR ]] || file=$alpine
    for invalid in '' http://mirror.example https:// 'https://mirror.example/$(touch bad)' 'https://mirror.example/a&b' $'https://mirror.example/\nextra'; do
        export "$variable=$invalid"
        if run_commands "$file"; then fail "Dockerfile 未拒绝 $variable [$invalid]"; fi
        grep -Fq "$variable" "$work/output" || { cat "$work/output"; fail "错误缺少变量名 $variable [$invalid]"; }
    done
    export "$variable=https://mirror.example"
done
rc=0
APT_STATUS=31 run_commands "$debian" || rc=$?
[[ "$rc" == 31 ]] || fail "APT 证书引导失败码丢失：$rc"
printf '%s\n' 'Dockerfile 包源离线测试通过'

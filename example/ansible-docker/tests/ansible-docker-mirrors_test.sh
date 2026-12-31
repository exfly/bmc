#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
temp_root=${TMPDIR:-/tmp}
if [[ -n "${CLAUDE_JOB_DIR:-}" ]]; then temp_root=$CLAUDE_JOB_DIR/tmp; fi
work=$(mktemp -d "$temp_root/ansible-mirrors.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
mkdir -p "$work/bin" "$work/project/example/ansible-docker" "$work/deps" "$work/staging"
# 直接执行正式函数，外部命令只记录参数并在生成产物前退出。
script=$(< "$root/example/ansible-docker/package.sh")
script=${script%main \"\$@\"*}
printf '%s\n' "$script" 'check_prerequisites' 'work=$TEST_WORK; staging=$TEST_WORK/staging; '"${1:-prepare_rpms}" > "$work/project/example/ansible-docker/package.sh"
cp "$root/example/ansible-docker/Dockerfile" "$work/project/example/ansible-docker/"
cat > "$work/bin/docker" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$@" >> "$RECORD"
case "$1" in
    info|buildx) exit 0 ;;
    run) cat > "$CONTAINER_SCRIPT"; exit 23 ;;
    build) cat > "$RUNTIME_DOCKERFILE"; exit 24 ;;
esac
exit 91
SH
cat > "$work/bin/curl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$RECORD"
exit 22
SH
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" RECORD="$work/record" TEST_WORK="$work"
export CONTAINER_SCRIPT="$work/container.sh" RUNTIME_DOCKERFILE="$work/runtime.Dockerfile"
package="$work/project/example/ansible-docker/package.sh"
run() {
    : > "$RECORD"
    if bash "$package" > "$work/output" 2>&1; then fail 'stub 失败应当传回'; fi
}
unset DOCKER_REGISTRY DOCKER_STATIC_MIRROR ROCKY_MIRROR ROCKY_FALLBACK_MIRROR DEBIAN_MIRROR DEBIAN_SECURITY_MIRROR
run
for expected in docker.1ms.run/library/rockylinux:10.3 https://mirrors.aliyun.com/rockylinux https://dl.rockylinux.org/pub/rocky; do
    grep -Fxq -- "$expected" "$RECORD" || { cat "$work/output"; fail "默认参数未进入 Rocky 容器：$expected"; }
done
DOCKER_REGISTRY='' run
grep -Fxq docker.1ms.run/library/rockylinux:10.3 "$RECORD" || fail 'registry 显式空值没有使用国内默认'
for variable in DOCKER_STATIC_MIRROR ROCKY_MIRROR ROCKY_FALLBACK_MIRROR DEBIAN_MIRROR DEBIAN_SECURITY_MIRROR; do
    for invalid in '' http://mirror.example https:// 'https://mirror.example/$(touch bad)' 'https://mirror.example/";exit 0' $'https://mirror.example/\nextra' 'https://mirror.example/?query'; do
        export "$variable=$invalid"
        run
        [[ ! -s "$RECORD" ]] || fail "非法 $variable 仍调用外部命令"
        grep -Fq "$variable" "$work/output" || fail "错误缺少变量名 $variable"
        unset "$variable"
    done
done
export DOCKER_REGISTRY='registry.example:5000///' ROCKY_MIRROR='https://rpm.example:8443/path%20name+extra///' ROCKY_FALLBACK_MIRROR='https://fallback.example/rocky///'
run
for expected in registry.example:5000/library/rockylinux:10.3 https://rpm.example:8443/path%20name+extra https://fallback.example/rocky; do
    grep -Fxq -- "$expected" "$RECORD" || fail "自定义参数没有保留或去除尾斜杠：$expected"
done
grep -Fq 'baseurl=$rocky_mirror/$releasever/$repository/\$basearch/os/' "$CONTAINER_SCRIPT" || fail 'DNF 未使用传入基地址'
grep -Fq '"$rocky_fallback_mirror/$releasever/BaseOS/$arch/os/Packages/k/$package-$kernel.rpm"' "$CONTAINER_SCRIPT" || fail '内核文件回退未使用传入基地址'
# runtime 仍从 stdin 构建，不得改成目录 context。
script=${script%main \"\$@\"*}
printf '%s\n' "$script" 'check_prerequisites' 'work=$TEST_WORK; staging=$TEST_WORK/staging; debian_base=${TEST_DEBIAN_BASE:-}; build_runtime' > "$package"
export DEBIAN_MIRROR='https://apt.example/debian///' DEBIAN_SECURITY_MIRROR='https://security.example/debian-security///'
for TEST_DEBIAN_BASE in '' "registry.example:5000/library/debian@sha256:$(printf '%064d' 1)"; do
    export TEST_DEBIAN_BASE
    run
    for expected in --build-arg DOCKER_REGISTRY=registry.example:5000 DEBIAN_MIRROR=https://apt.example/debian DEBIAN_SECURITY_MIRROR=https://security.example/debian-security -; do
        grep -Fxq -- "$expected" "$RECORD" || { cat "$work/output"; fail "runtime 构建未收到 $expected"; }
    done
    if [[ -n "$TEST_DEBIAN_BASE" ]]; then
        grep -Fxq -- --build-context "$RECORD" || fail 'runtime 缺少 digest context 参数'
        grep -Fxq "registry.example:5000/library/debian:13=docker-image://$TEST_DEBIAN_BASE" "$RECORD" || fail 'runtime 未绑定指定来源的 digest'
    else
        ! grep -Fxq -- --build-context "$RECORD" || fail '无 digest 时不应传入 context'
    fi
    cmp "$root/example/ansible-docker/Dockerfile" "$RUNTIME_DOCKERFILE" || fail 'runtime 未从 stdin 读取正式 Dockerfile'
done
case "$(uname -m)" in aarch64|arm64) arch=arm64 ;; *) arch=amd64 ;; esac
mkdir -p "$work/project/scripts"
printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\n" "$@" >> "$RECORD"' 'exit 21' > "$work/project/scripts/build.sh"
printf '%s\n' "$script" 'check_prerequisites' 'work=$TEST_WORK; staging=$TEST_WORK/staging; go_base=${TEST_GO_BASE:-}; go_image=registry.example:5000/library/golang:fixture-alpine; build_bmc' > "$package"
for TEST_GO_BASE in '' "registry.example:5000/library/golang@sha256:$(printf '%064d' 2)"; do
    export TEST_GO_BASE
    run
    grep -Fxq "build-$arch" "$RECORD" || { cat "$work/output"; fail 'bmc 未调用构建脚本'; }
    grep -Fxq "build-$arch.output=type=local,dest=$work/bmc" "$RECORD" || fail 'bmc 未使用独立输出目录'
    if [[ -n "$TEST_GO_BASE" ]]; then
        grep -Fxq "build-$arch.contexts.registry.example:5000/library/golang:fixture-alpine=docker-image://$TEST_GO_BASE" "$RECORD" || fail 'bmc 未绑定指定来源的 digest'
    else
        ! grep -Fq '.contexts.' "$RECORD" || fail '无 digest 时不应传入 Bake context'
    fi
done
printf '%s\n' "$script" 'check_prerequisites' 'work=$TEST_WORK; staging=$TEST_WORK/staging; package_docker' > "$package"
export DOCKER_STATIC_MIRROR='https://static.example/docker///'
run
case "$(uname -m)" in aarch64|arm64) rpm_arch=aarch64 ;; *) rpm_arch=x86_64 ;; esac
grep -Fxq "https://static.example/docker/$rpm_arch/docker-29.10.2.tgz" "$RECORD" || fail '静态包丢失源、版本或架构'
printf '%s\n' 'ansible-docker 源参数 mock 测试通过'

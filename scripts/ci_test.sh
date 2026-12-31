#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-ci-selfcheck.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
repo="$work/repo with spaces"
mkdir -p "$repo/scripts" "$work/tools" "$work/record"
[[ -f "$root/scripts/ci.sh" ]] || { printf '%s\n' '缺少 scripts/ci.sh' >&2; exit 1; }
cp "$root/scripts/ci.sh" "$repo/scripts/"
export TEST_REPO="$repo" TEST_RECORD="$work/record" TEST_OS=Linux TEST_UID=1000
export PATH="$work/tools:$PATH"
unset GITHUB_ACTIONS GOSUMDB GOPROXY GOPATH GOMODCACHE GOCACHE
unset IMAGE_TAR BMC_BIN GITHUB_RELEASE_PROXY_PREFIX DOCKER_REGISTRY BMC_DISTRO_IMAGES BMC_RUNC_CACHE_DIR BMC_IMAGE_CACHE_DIR
cat > "$work/tools/golangci-lint" <<'STUB'
#!/bin/bash
set -euo pipefail
[[ "$PWD" == "$TEST_REPO" && "$*" == 'config verify' ]]
printf '%s\n' config >> "$TEST_RECORD/order"
exit "${TEST_CONFIG_STATUS:-0}"
STUB
cat > "$work/tools/uname" <<'STUB'
#!/bin/bash
printf '%s\n' "$TEST_OS"
STUB
cat > "$work/tools/id" <<'STUB'
#!/bin/bash
printf '%s\n' "$TEST_UID"
STUB
cat > "$work/tools/go" <<'STUB'
#!/bin/bash
set -euo pipefail
[[ "$1" == env && ! -e "$TEST_RECORD/sudo" ]]
printf 'go %s\n' "$2" >> "$TEST_RECORD/order"
[[ "${TEST_GO_STATUS:-0}" == 0 ]] || exit "$TEST_GO_STATUS"
case "$2" in
    GOPATH) printf '%s\n' '/runner/go path' ;;
    GOMODCACHE) printf '%s\n' '/runner/module cache' ;;
    GOCACHE) printf '%s\n' '/runner/build cache' ;;
    *) exit 99 ;;
esac
STUB
cat > "$work/tools/sudo" <<'STUB'
#!/bin/bash
set -euo pipefail
printf '%s\n' sudo >> "$TEST_RECORD/order"
printf '%s\n' "$@" > "$TEST_RECORD/sudo"
# 模拟 sudo 清空调用者环境，仅保留测试夹具所需变量。
exec /usr/bin/env -i TEST_REPO="$TEST_REPO" TEST_RECORD="$TEST_RECORD" \
    TEST_STAGE_STATUS="${TEST_STAGE_STATUS:-0}" TEST_FAIL_STAGE="${TEST_FAIL_STAGE:-}" "$@"
STUB
for stage in lint test test-integration; do
    cat > "$repo/scripts/$stage.sh" <<'STUB'
#!/bin/bash
set -euo pipefail
[[ "$PWD" == "$TEST_REPO" && $# == 0 ]]
stage=${0##*/}
stage=${stage%.sh}
printf '%s\n' "$stage" >> "$TEST_RECORD/order"
if [[ "$stage" == test-integration ]]; then
    for variable in GITHUB_ACTIONS GOSUMDB GOPROXY GOPATH GOMODCACHE GOCACHE \
        IMAGE_TAR BMC_BIN GITHUB_RELEASE_PROXY_PREFIX DOCKER_REGISTRY BMC_DISTRO_IMAGES BMC_RUNC_CACHE_DIR BMC_IMAGE_CACHE_DIR; do
        printf '%s=%s\n' "$variable" "${!variable-<unset>}"
    done > "$TEST_RECORD/env"
fi
if [[ "$stage" == "${TEST_FAIL_STAGE:-}" ]]; then exit "${TEST_STAGE_STATUS:-0}"; fi
STUB
done
chmod +x "$work/tools/"*
run() {
    local expected=$1 status=0
    shift
    rm -f "$TEST_RECORD/sudo" "$TEST_RECORD/env"
    : > "$TEST_RECORD/order"
    (cd "$work" && /bin/bash "$repo/scripts/ci.sh" "$@") > "$work/output" 2>&1 || status=$?
    if [[ "$status" != "$expected" ]]; then
        printf '预期退出码 %s，实际 %s\n%s\n' "$expected" "$status" "$(< "$work/output")" >&2
        exit 1
    fi
}

# root 和 Darwin 直接调用，异目录及含空格路径也保持仓库根目录。
for platform in Linux Darwin; do
    TEST_OS=$platform TEST_UID=0 run 0
    printf '%s\n' config lint test test-integration > "$work/expected"
    cmp "$work/expected" "$TEST_RECORD/order"
    [[ ! -e "$TEST_RECORD/sudo" ]]
    for phase in 配置 静态 单元 集成; do grep -q "$phase" "$work/output"; done
done
TEST_OS=Darwin TEST_UID=1000 run 0
cmp "$work/expected" "$TEST_RECORD/order"
[[ ! -e "$TEST_RECORD/sudo" ]]

# 每个检查阶段失败后停止，保留原始退出码。
for stage in config lint test test-integration; do
    if [[ "$stage" == config ]]; then
        TEST_CONFIG_STATUS=23 run 23
    else
        TEST_FAIL_STAGE=$stage TEST_STAGE_STATUS=24 run 24
    fi
    case "$stage" in
        config) printf '%s\n' config ;;
        lint) printf '%s\n' config lint ;;
        test) printf '%s\n' config lint test ;;
        test-integration) printf '%s\n' config lint test 'go GOPATH' 'go GOMODCACHE' 'go GOCACHE' sudo test-integration ;;
    esac > "$work/expected"
    cmp "$work/expected" "$TEST_RECORD/order"
    grep -q '失败' "$work/output"
done
run 1 --unknown
[[ ! -s "$TEST_RECORD/order" ]]
grep -q '不接受参数' "$work/output"

# 仅集成提权，先读取调用者缓存；保留空值，不为 unset 增加默认值。
GITHUB_ACTIONS=true GOSUMDB= GOPROXY='https://proxy.example,direct' \
    IMAGE_TAR='image with spaces.tar' BMC_BIN= GITHUB_RELEASE_PROXY_PREFIX= DOCKER_REGISTRY=docker.io \
    BMC_DISTRO_IMAGES='distro images' BMC_RUNC_CACHE_DIR='/runner/runc cache' BMC_IMAGE_CACHE_DIR='/runner/images' run 0
printf '%s\n' config lint test 'go GOPATH' 'go GOMODCACHE' 'go GOCACHE' sudo test-integration > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/order"
printf '%s\n' GITHUB_ACTIONS=true GOSUMDB= GOPROXY=https://proxy.example,direct \
    'GOPATH=/runner/go path' 'GOMODCACHE=/runner/module cache' 'GOCACHE=/runner/build cache' \
    'IMAGE_TAR=image with spaces.tar' BMC_BIN= GITHUB_RELEASE_PROXY_PREFIX= DOCKER_REGISTRY=docker.io \
    'BMC_DISTRO_IMAGES=distro images' 'BMC_RUNC_CACHE_DIR=/runner/runc cache' 'BMC_IMAGE_CACHE_DIR=/runner/images' > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/env"
run 0
printf '%s\n' 'GITHUB_ACTIONS=<unset>' 'GOSUMDB=<unset>' 'GOPROXY=<unset>' \
    'GOPATH=/runner/go path' 'GOMODCACHE=/runner/module cache' 'GOCACHE=/runner/build cache' \
    'IMAGE_TAR=<unset>' 'BMC_BIN=<unset>' 'GITHUB_RELEASE_PROXY_PREFIX=<unset>' 'DOCKER_REGISTRY=<unset>' \
    'BMC_DISTRO_IMAGES=<unset>' 'BMC_RUNC_CACHE_DIR=<unset>' 'BMC_IMAGE_CACHE_DIR=<unset>' > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/env"
TEST_GO_STATUS=25 run 25
[[ ! -e "$TEST_RECORD/sudo" && ! -e "$TEST_RECORD/env" ]]

# workflow 统一入口，环境放 step env，保留自检与 build 依赖。
workflow="$root/.github/workflows/ci.yml"
grep -Fq 'version: v2.14.0' "$workflow"
if ! awk '
    /^  [[:alnum:]_-]+:/ { job = $1 }
    job == "build:" && /^    needs:/ {
        gsub(/[][,:]/, " ")
        for (i = 2; i <= NF; i++) {
            if ($i == "test") test = 1
            if ($i == "example") example = 1
        }
    }
    END { exit !(test && example) }
' "$workflow"; then
    printf '%s\n' 'build job 必须同时依赖 test 和 example' >&2
    exit 1
fi
if ! awk '
    /^  [[:alnum:]_-]+:/ { job = $1 }
    job == "test:" && /^    runs-on: ubuntu-latest$/ { linux = 1 }
    job == "test:" && /example\/ansible-docker\/tests\/|apt-get.*ansible/ { invalid = 1 }
    job == "example:" && /^    runs-on: macos-latest$/ { macos = 1 }
    END { exit !(linux && macos && !invalid) }
' "$workflow"; then
    printf '%s\n' '示例测试需要独立 macOS job，Linux test 不应运行或安装示例测试' >&2
    exit 1
fi
test_job=$(awk '/^  [[:alnum:]_-]+:/ { job = $1 } job == "test:" { print }' "$workflow")
for script in test_test run_test test-integration_test faker-linux_test build_test dependencies_test download-runc_test lint_test ci_test limacli_test; do
    grep -Fq "bash scripts/$script.sh" <<< "$test_job"
done
grep -Fq 'bash scripts/ci.sh' "$workflow"
grep -Fq 'timeout-minutes: 20' "$workflow"
grep -Fq "GITHUB_RELEASE_PROXY_PREFIX: ''" "$workflow"
grep -Fq 'DOCKER_REGISTRY: docker.io' "$workflow"
for script in test_test run_test test-integration_test lint_test ci_test; do
    grep -Fq "bash scripts/$script.sh" "$workflow"
done
if grep -Eq 'run:.*(sudo|go build|go vet|scripts/lint.sh|scripts/test.sh|scripts/test-integration.sh)' "$workflow"; then
    printf '%s\n' 'workflow 不应重复入口内部检查或提权' >&2
    exit 1
fi
# 公共 env 覆盖全部 job，job 和 step 不能重复覆盖源配置。
shared_env=$(awk '/^env:/ { active=1; next } active && /^[^ ]/ { exit } active { print }' "$workflow")
for setting in 'GOPROXY: https://proxy.golang.org,direct' 'GOSUMDB: sum.golang.org' \
    'DOCKER_REGISTRY: docker.io' "GITHUB_RELEASE_PROXY_PREFIX: ''" \
    'ALPINE_MIRROR: https://dl-cdn.alpinelinux.org/alpine' \
    'DEBIAN_MIRROR: https://deb.debian.org/debian' \
    'DEBIAN_SECURITY_MIRROR: https://deb.debian.org/debian-security' \
    'ROCKY_MIRROR: https://dl.rockylinux.org/pub/rocky' \
    'ROCKY_FALLBACK_MIRROR: https://dl.rockylinux.org/pub/rocky' \
    'DOCKER_STATIC_MIRROR: https://download.docker.com/linux/static/stable' \
    'LIMA_ROCKY_IMAGE_BASE_URL: https://dl.rockylinux.org/pub/rocky' \
    'LIMA_UBUNTU_IMAGE_BASE_URL: https://cloud-images.ubuntu.com/releases'; do
    grep -Fxq "  $setting" <<< "$shared_env"
    [[ "$(grep -Fc "$setting" "$workflow")" == 1 ]]
done
# job env 不支持 runner 上下文；缓存变量必须在 checkout 后、缓存和检查前初始化。
if ! awk '
    /^  [[:alnum:]_-]+:/ { job = $1; job_env = 0 }
    /^    env:/ { job_env = 1; next }
    /^    [^ ]/ { job_env = 0 }
    job_env && /runner\./ { invalid = 1 }
    job == "test:" && /uses: actions\/checkout@/ { checkout = NR }
    job == "test:" && /name: Initialize cache directories$/ { init = NR }
    job == "test:" && (/uses: actions\/cache@/ || /name: Run CI checks$/) {
        if (!checkout || !init || checkout >= init || init >= NR) invalid = 1
    }
    END { exit (invalid || !init) }
' "$workflow"; then
    printf '%s\n' '缓存变量必须通过 checkout 后的 step 初始化，job env 不得引用 runner' >&2
    exit 1
fi
awk '
    /^    - / { init = /name: Initialize cache directories$/; next }
    init && /^      run: \|$/ { run = 1; next }
    init && run && /^        / { sub(/^        /, ""); print }
' <<< "$test_job" > "$work/cache-init.sh"
RUNNER_TEMP="$work/runner temp" GITHUB_ENV="$work/github env" /bin/bash -eu "$work/cache-init.sh"
printf 'BMC_RUNC_CACHE_DIR=%s/bmc-cache/runc\nBMC_IMAGE_CACHE_DIR=%s/bmc-cache/images\n' \
    "$work/runner temp" "$work/runner temp" > "$work/expected"
cmp "$work/expected" "$work/github env"
for required in 'actions/setup-go@' 'actions/cache@' 'golangci-lint' \
    "github.event_name == 'pull_request'" 'BUILDKIT_CACHE_SCOPE:' \
    'bash scripts/limacli_test.sh' 'example/ansible-docker/tests/*_test.sh'; do
    grep -Fq "$required" "$workflow"
done
bake="$root/docker-bake.hcl"
for architecture in amd64 arm64; do
    grep -Fq "scope=\${BUILDKIT_CACHE_SCOPE}-$architecture" "$bake"
done
grep -Fq 'cache-from' "$bake"
grep -Fq 'cache-to' "$bake"
printf '%s\n' 'CI 入口自检通过'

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
    TEST_STAGE_STATUS="${TEST_STAGE_STATUS:-0}" TEST_FAIL_STAGE="${TEST_FAIL_STAGE:-}" \
    TEST_OVERLAP="${TEST_OVERLAP:-}" TEST_SIGNAL="${TEST_SIGNAL:-}" "$@"
STUB
for stage in lint test test-integration; do
    cat > "$repo/scripts/$stage.sh" <<'STUB'
#!/bin/bash
set -euo pipefail
[[ "$PWD" == "$TEST_REPO" && $# == 0 ]]
stage=${0##*/}
stage=${stage%.sh}
printf '%s\n' "$stage" >> "$TEST_RECORD/order"
printf '%s\n' "$stage output"
: > "$TEST_RECORD/started-$stage"
trap 'sleep 0.1; touch "$TEST_RECORD/finished-$stage"' EXIT
trap 'touch "$TEST_RECORD/signaled-$stage"; exit 143' TERM
if [[ -n "${TEST_SIGNAL:-}" ]]; then
    if [[ "$stage" == test-integration ]]; then
        # 模拟必须等独立测试进程清理，禁止向整个进程组发信号。
        bash -c 'sleep 0.5; touch "$TEST_RECORD/child-cleaned"' &
        child=$!
        trap 'touch "$TEST_RECORD/signaled-$stage"; wait "$child"; exit 143' TERM
        wait "$child"
    else
        sleep 0.5
    fi
fi
if [[ -n "${TEST_OVERLAP:-}" ]]; then
    for other in lint test test-integration; do
        attempts=0
        until [[ -e "$TEST_RECORD/started-$other" ]]; do
            attempts=$((attempts + 1))
            if (( attempts > 100 )); then printf '%s\n' 'stages did not overlap' >&2; exit 92; fi
            sleep 0.02
        done
    done
fi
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
    rm -f "$TEST_RECORD/"*
    : > "$TEST_RECORD/order"
    (cd "$work" && /bin/bash "$repo/scripts/ci.sh" "$@") > "$work/output" 2>&1 || status=$?
    if [[ "$status" != "$expected" ]]; then
        printf '预期退出码 %s，实际 %s\n%s\n' "$expected" "$status" "$(< "$work/output")" >&2
        exit 1
    fi
}

check_order() {
    [[ "$(< "$TEST_RECORD/order")" == config* ]]
    sort "$work/expected" > "$work/expected-sorted"
    sort "$TEST_RECORD/order" > "$work/order-sorted"
    cmp "$work/expected-sorted" "$work/order-sorted"
}
check_finished() {
    for stage in lint test test-integration; do
        [[ -e "$TEST_RECORD/finished-$stage" ]]
        grep -q "$stage output" "$work/output"
    done
}

# 三阶段实际重叠，全部退出和清理后才能返回。
TEST_OS=Linux TEST_UID=0 TEST_OVERLAP=1 run 0
check_finished

# root 和 Darwin 直接调用，异目录及含空格路径也保持仓库根目录。
for platform in Linux Darwin; do
    TEST_OS=$platform TEST_UID=0 run 0
    printf '%s\n' config lint test test-integration > "$work/expected"
    check_order
    [[ ! -e "$TEST_RECORD/sudo" ]]
    for phase in 配置 静态 单元 集成; do grep -q "$phase" "$work/output"; done
done
TEST_OS=Darwin TEST_UID=1000 run 0
check_order
[[ ! -e "$TEST_RECORD/sudo" ]]

# 配置失败不得启动阶段；任一阶段失败仍须等全部阶段清理并保留退出码。
TEST_CONFIG_STATUS=23 run 23
printf '%s\n' config > "$work/expected"
check_order
for stage in lint test test-integration; do
    TEST_OS=Linux TEST_UID=0 TEST_OVERLAP=1 TEST_FAIL_STAGE=$stage TEST_STAGE_STATUS=24 run 24
    printf '%s\n' config lint test test-integration > "$work/expected"
    check_order
    check_finished
    grep -q '失败' "$work/output"
    if grep -q '检查通过' "$work/output"; then exit 1; fi
done

# 只向 CI 发送 TERM/INT，CI 必须通知各阶段并等清理完成。
for signal in TERM INT; do
    rm -f "$TEST_RECORD/"*
    # 作业控制保留后台 CI 的 SIGINT 处理能力。
    set -m
    TEST_OS=Linux TEST_UID=0 TEST_SIGNAL=1 /bin/bash "$repo/scripts/ci.sh" > "$work/output" 2>&1 &
    ci_pid=$!
    set +m
    for stage in lint test test-integration; do
        attempts=0
        until [[ -e "$TEST_RECORD/started-$stage" ]]; do
            attempts=$((attempts + 1))
            if (( attempts > 200 )); then kill -TERM "$ci_pid"; wait "$ci_pid" || true; exit 1; fi
            sleep 0.01
        done
    done
    kill -"$signal" "$ci_pid"
    status=0
    wait "$ci_pid" || status=$?
    if [[ "$signal" == TERM ]]; then [[ "$status" == 143 ]]; else [[ "$status" == 130 ]]; fi
    check_finished
    [[ -e "$TEST_RECORD/child-cleaned" ]]
    for stage in lint test test-integration; do [[ -e "$TEST_RECORD/signaled-$stage" ]]; done
done
run 1 --unknown
[[ ! -s "$TEST_RECORD/order" ]]
grep -q '不接受参数' "$work/output"

# 仅集成提权，先读取调用者缓存；保留空值，不为 unset 增加默认值。
GITHUB_ACTIONS=true GOSUMDB= GOPROXY='https://proxy.example,direct' \
    IMAGE_TAR='image with spaces.tar' BMC_BIN= GITHUB_RELEASE_PROXY_PREFIX= DOCKER_REGISTRY=docker.io \
    BMC_DISTRO_IMAGES='distro images' BMC_RUNC_CACHE_DIR='/runner/runc cache' BMC_IMAGE_CACHE_DIR='/runner/images' run 0
printf '%s\n' config lint test 'go GOPATH' 'go GOMODCACHE' 'go GOCACHE' sudo test-integration > "$work/expected"
check_order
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
for script in test_test run_test test-integration_test faker-linux_test build_test dependencies_test lint_test ci_test limacli_test; do
    grep -Fq "bash scripts/$script.sh" <<< "$test_job"
done
grep -Fq 'bash scripts/ci.sh' "$workflow"
grep -Fq 'timeout-minutes: 20' "$workflow"
grep -Fq "GITHUB_RELEASE_PROXY_PREFIX: ''" "$workflow"
grep -Fq 'DOCKER_REGISTRY: docker.io' "$workflow"
if ! awk '
    /^  build:/ { build = 1 }
    build && /^    steps:/ { exit }
    build && /^      DOCKER_REGISTRY: docker.io$/ { found = 1 }
    END { exit !found }
' "$workflow"; then
    printf '%s\n' 'build job 必须显式设置 DOCKER_REGISTRY: docker.io' >&2
    exit 1
fi
for script in test_test run_test test-integration_test lint_test ci_test; do
    grep -Fq "bash scripts/$script.sh" "$workflow"
done
if grep -Eq 'run:.*(sudo|go build|go vet|scripts/lint.sh|scripts/test.sh|scripts/test-integration.sh)' "$workflow"; then
    printf '%s\n' 'workflow 不应重复入口内部检查或提权' >&2
    exit 1
fi
# 两个 job 都使用官方源，PR 缓存按信任域隔离。
for setting in 'GOPROXY: https://proxy.golang.org,direct' 'GOSUMDB: sum.golang.org' \
    'DOCKER_REGISTRY: docker.io' "GITHUB_RELEASE_PROXY_PREFIX: ''"; do
    [[ "$(grep -Fc "$setting" "$workflow")" -ge 2 ]]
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

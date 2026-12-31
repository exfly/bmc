#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-lint-selfcheck.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
repo="$work/repo with spaces"
mkdir -p "$repo/scripts" "$work/tools" "$work/record"
[[ -f "$root/scripts/lint.sh" ]] || { printf '%s\n' '缺少 scripts/lint.sh' >&2; exit 1; }
cp "$root/scripts/lint.sh" "$repo/scripts/"
cp "$root/.golangci.yml" "$repo/"
printf 'source fixture\n' > "$repo/go.mod"
printf 'embed fixture\n' > "$repo/bindata.go"
export TEST_REPO="$repo" TEST_RECORD="$work/record" GOFLAGS=-mod=readonly
export PATH="$work/tools:$PATH"
cat > "$work/tools/golangci-lint" <<'STUB'
#!/bin/bash
set -euo pipefail
[[ "$PWD" == "$TEST_REPO" && "$(< go.mod)" == 'source fixture' ]]
[[ "${GOOS:-}" == linux && "${CGO_ENABLED:-}" == 0 ]]
if [[ -n "${TEST_RUNTIME:-}" ]]; then
    [[ "$(< bin/runc)" == "$TEST_RUNTIME" ]]
    [[ "${GOFLAGS:-}" == '-mod=readonly' ]]
else
    [[ ! -e bin/runc ]] || { printf '%s\n' 'lint 写入了源码 bin/runc' >&2; exit 91; }
    [[ "${GOFLAGS:-}" == *'-mod=readonly'* && "$GOFLAGS" == *'-overlay='* ]]
    overlay=${GOFLAGS##*-overlay=}
    overlay=${overlay%\"}; overlay=${overlay#\"}
    [[ -f "$overlay" ]]
    grep -Fq "$TEST_REPO/bin/runc" "$overlay"
    grep -Fq "$TEST_REPO/bindata.go" "$overlay"
    printf '%s\n' "${overlay%/*}" > "$TEST_RECORD/temporary"
fi
printf '%s\n' "$@" >> "$TEST_RECORD/args"
if [[ "${TEST_FAIL_TAG:-default}" == default || "$*" == *integration* ]]; then
    exit "${TEST_LINT_STATUS:-0}"
fi
STUB
chmod +x "$work/tools/golangci-lint"
run() {
    local expected=$1 status=0
    shift
    : > "$TEST_RECORD/args"
    (cd "$work" && /bin/bash "$repo/scripts/lint.sh" "$@") > "$work/output" 2>&1 || status=$?
    if [[ "$status" != "$expected" ]]; then
        printf '预期退出码 %s，实际 %s\n%s\n' "$expected" "$status" "$(< "$work/output")" >&2
        exit 1
    fi
}

# 缺目录和缺文件均只使用私有 overlay，不在源码中创建占位。
for missing in directory file; do
    if [[ "$missing" == file ]]; then mkdir "$repo/bin"; fi
    run 0
    printf '%s\n' run --config .golangci.yml --build-tags= ./... \
        run --config .golangci.yml --build-tags=integration ./... > "$work/expected"
    cmp "$work/expected" "$TEST_RECORD/args"
    [[ ! -e "$repo/bin/runc" && ! -e "$(< "$TEST_RECORD/temporary")" ]]
    if [[ "$missing" == directory ]]; then [[ ! -e "$repo/bin" ]]; fi
done
# 默认和 integration 检查失败都清理占位文件，保留原始退出码。
for tag in default integration; do
    TEST_FAIL_TAG=$tag TEST_LINT_STATUS=24 run 24
    [[ ! -e "$repo/bin/runc" ]]
    grep -q '24' "$work/output"
    if [[ "$tag" == integration ]]; then grep -q integration "$TEST_RECORD/args"; fi
done
# 已有 embed 在成功和两轮失败时都保留内容。
printf 'existing runtime; never execute\n' > "$repo/bin/runc"
for tag in default integration; do
    for code in 0 23; do
        TEST_RUNTIME='existing runtime; never execute' TEST_FAIL_TAG=$tag TEST_LINT_STATUS=$code run "$code"
        [[ "$(< "$repo/bin/runc")" == 'existing runtime; never execute' ]]
    done
done
# 已有运行时可以执行，但静态检查不能运行它。
chmod +x "$repo/bin/runc"
TEST_RUNTIME='existing runtime; never execute' run 0
[[ -x "$repo/bin/runc" ]]
chmod -x "$repo/bin/runc"
# bin 指向仓库内外目录时都不能沿符号链接写入占位。
mv "$repo/bin" "$work/original-bin"
mkdir "$work/external-bin"
for target in "$work/external-bin" "$repo/missing-bin"; do
    ln -s "$target" "$repo/bin"
    run 1
    grep -q '符号链接' "$work/output"
    [[ ! -e "$target/runc" ]]
    rm "$repo/bin"
done
mv "$work/original-bin" "$repo/bin"
rm "$repo/bin/runc"
ln -s "$work/missing-runtime" "$repo/bin/runc"
run 1
grep -q '符号链接' "$work/output"
[[ ! -e "$work/missing-runtime" ]]
rm "$repo/bin/runc"
# 入口固定全仓两组检查，不新增参数接口。
run 1 --unknown
grep -q '不接受参数' "$work/output"
# 缺少工具明确报错，不能误调其他宿主安装。
mkdir "$work/minimal"
for tool in dirname; do ln -s "$(command -v "$tool")" "$work/minimal/$tool"; done
PATH="$work/minimal" run 1
grep -q 'golangci-lint' "$work/output"

# CI 保持 build 依赖 test，不增加重复预构建。
grep -Fq 'version: v2.14.0' "$root/.github/workflows/ci.yml"
grep -Fq 'bash scripts/ci.sh' "$root/.github/workflows/ci.yml"
grep -Fq 'bash scripts/lint_test.sh' "$root/.github/workflows/ci.yml"
grep -Fq 'needs: [test, example]' "$root/.github/workflows/ci.yml"
printf '%s\n' 'lint 入口自检通过'

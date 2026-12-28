#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-test-selfcheck.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
repo="$work/repo with spaces"
mkdir -p "$repo/scripts" "$work/tools" "$work/temp" "$work/record"
cp "$root/scripts/test.sh" "$repo/scripts/test.sh"
cp "$root/bindata.go" "$repo/bindata.go"
cp "$root/config.json" "$repo/config.json"

# 用真实 Go 编译嵌入声明，覆盖缺文件和整个目录不存在的情况。
real_go=$(command -v go)
fixture="$work/real go fixture"
mkdir -p "$fixture/scripts"
cp "$root/scripts/test.sh" "$fixture/scripts/test.sh"
cp "$root/bindata.go" "$fixture/bindata.go"
cp "$root/config.json" "$fixture/config.json"
printf 'module example.com/fixture\n\ngo 1.20\n' > "$fixture/go.mod"
cat > "$fixture/value.go" <<'GO'
package bmc
func Value() int { return 1 }
GO
cat > "$fixture/value_test.go" <<'GO'
package bmc
import "testing"
func TestValue(t *testing.T) {
    if Value() != 1 { t.Fatal("unexpected value") }
    if _, err := BinDataFs.ReadFile("bin/runc"); err != nil { t.Fatal(err) }
    if _, err := BinDataFs.ReadFile("config.json"); err != nil { t.Fatal(err) }
}
GO
failures=0
for missing in directory file; do
    if [[ "$missing" == file ]]; then mkdir "$fixture/bin"; fi
    status=0
    TMPDIR="$work/temp" /bin/bash "$fixture/scripts/test.sh" ./... -count=1 > "$work/real-output" 2>&1 || status=$?
    if [[ "$status" != 0 ]]; then
        printf '真实 Go 缺失 %s 回归失败（退出码 %s）\n' "$missing" "$status" >&2
        printf '%s\n' "$(< "$work/real-output")" >&2
        failures=$((failures + 1))
    fi
    [[ ! -e "$fixture/bin/runc" ]]
    [[ -z "$(ls -A "$work/temp")" ]]
    if [[ "$missing" == directory ]]; then [[ ! -e "$fixture/bin" ]]; fi
    cmp "$root/bindata.go" "$fixture/bindata.go"
done
[[ "$failures" == 0 ]]

# 真实 Go 确认 test. 别名及 outputdir 语义，旧的 100% profile 不能掩盖新的 0%。
mkdir "$fixture/results with spaces"
printf '%s\n' '#!/bin/sh' 'exit 1' > "$fixture/bin/runc"
for profile_flag in -coverprofile -test.coverprofile; do
    for output_flag in -outputdir -test.outputdir; do
        for style in equals separate; do
            if [[ "$style" == equals ]]; then
                args=("$profile_flag=relative coverage.out" "$output_flag=results with spaces")
            else
                args=("$profile_flag" 'relative coverage.out' "$output_flag" 'results with spaces')
            fi
            # 先直接调用 Go，避免把不支持的别名误当成脚本问题。
            (cd -P "$fixture" && "$real_go" test ./... -count=1 "${args[@]}") > "$work/real-output" 2>&1
            [[ -s "$fixture/results with spaces/relative coverage.out" ]]
            for run in TestValue NoSuchTest; do
                printf 'mode: set\nexample/old.go:1.1,2.1 1 1\n' > "$fixture/relative coverage.out"
                status=0
                /bin/bash "$fixture/scripts/test.sh" ./... -count=1 "-run=$run" "${args[@]}" > "$work/real-output" 2>&1 || status=$?
                if { [[ "$run" == TestValue && "$status" != 0 ]]; } ||
                   { [[ "$run" == NoSuchTest && "$status" == 0 ]]; }; then
                    printf 'profile 回归失败：%s %s %s %s（退出码 %s）\n' "$profile_flag" "$output_flag" "$style" "$run" "$status" >&2
                    printf '%s\n' "$(< "$work/real-output")" >&2
                    failures=$((failures + 1))
                fi
                if [[ "$run" == NoSuchTest ]]; then
                    grep -q ' 0$' "$fixture/results with spaces/relative coverage.out"
                fi
            done
        done
    done
done
[[ "$failures" == 0 ]]

# 绝对路径、空 outputdir 和默认临时 profile 仍遵循 Go 的路径规则。
for outputdir in '' 'results with spaces' "$fixture/results with spaces"; do
    /bin/bash "$fixture/scripts/test.sh" ./... -count=1 "-test.outputdir=$outputdir" > "$work/real-output" 2>&1
    /bin/bash "$fixture/scripts/test.sh" ./... -count=1 "-outputdir=$outputdir" \
        "-test.coverprofile=$fixture/absolute coverage.out" > "$work/real-output" 2>&1
    [[ -s "$fixture/absolute coverage.out" ]]
done
/bin/bash "$fixture/scripts/test.sh" ./... -count=1 '-coverprofile=local coverage.out' '-outputdir=' > "$work/real-output" 2>&1
[[ -s "$fixture/local coverage.out" ]]
status=0
/bin/bash "$fixture/scripts/test.sh" ./... '-test.coverprofile=' > "$work/real-output" 2>&1 || status=$?
[[ "$status" != 0 ]]
grep -q '覆盖率' "$work/real-output"
[[ "$(< "$fixture/bin/runc")" == $'#!/bin/sh\nexit 1' ]]
cmp "$root/bindata.go" "$fixture/bindata.go"

cat > "$work/tools/go" <<'GO'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" > "$TEST_RECORD/args"
[[ "$1" == test ]]
shift
: > "$TEST_RECORD/forwarded"
profile=
while [[ $# -gt 0 ]]; do
    case "$1" in
        -overlay=*)
            overlay=${1#-overlay=}
            printf '%s' "$overlay" > "$TEST_RECORD/overlay"
            dir=${overlay%/*}
            [[ -s "$overlay" && -f "$dir/bindata.go" && -f "$dir/bin/runc" ]]
            cmp bindata.go "$dir/bindata.go"
            if /bin/sh "$dir/bin/runc"; then
                printf '%s\n' '假 runc 不应执行成功' >&2
                exit 1
            fi
            ;;
        -coverprofile=*) profile=${1#-coverprofile=} ;;
        -coverprofile)
            shift
            profile=$1
            ;;
        *) printf '%s\n' "$1" >> "$TEST_RECORD/forwarded" ;;
    esac
    shift
done
if [[ -n "$profile" ]]; then
    printf '%s' "$profile" > "$TEST_RECORD/profile"
    if [[ "${TEST_PROFILE_KIND:-valid}" == empty ]]; then
        : > "$profile"
    elif [[ "${TEST_PROFILE_KIND:-valid}" == invalid ]]; then
        printf '%s\n' '不是覆盖率数据' > "$profile"
    elif [[ "${TEST_PROFILE_KIND:-valid}" != missing ]]; then
        cp "$TEST_PROFILE" "$profile"
    fi
fi
exit "${TEST_GO_STATUS:-0}"
GO
chmod +x "$work/tools/go"
export PATH="$work/tools:$PATH" TMPDIR="$work/temp" TEST_RECORD="$work/record"
export TEST_PROFILE="$work/profile"

check_clean() {
    [[ -z "$(ls -A "$work/temp")" ]]
    if [[ -f "$TEST_RECORD/overlay" ]]; then
        [[ ! -e "$(< "$TEST_RECORD/overlay")" ]]
    fi
}

# 按语句加权，不能按区块或包平均；97.999% 显示成 98.0% 仍须失败。
for covered in 97000 97999 98000 99000; do
    printf 'mode: set\nexample/a.go:1.1,2.1 %s 1\nexample/b.go:1.1,2.1 %s 0\n' \
        "$covered" "$((100000 - covered))" > "$TEST_PROFILE"
    status=0
    bash "$repo/scripts/test.sh" ./... > "$work/output" 2>&1 || status=$?
    if (( covered < 98000 )); then
        if [[ "$status" == 0 ]]; then
            printf '覆盖率门禁未拒绝 %s/100000\n' "$covered" >&2
            exit 1
        fi
    else
        [[ "$status" == 0 ]]
    fi
    grep -q '98%' "$work/output"
    grep -q "$covered/100000" "$work/output"
    check_clean
done

# 跨包重复区块只算一次，任意一次覆盖就算覆盖，函数字面量区块也参与。
for mode in set count atomic; do
    printf 'mode: %s\nexample/a.go:1.1,2.1 97 0\nexample/b.go:1.1,2.1 2 0\nexample/a.go:1.1,2.1 97 3\nexample/a.go:3.1,4.1 1 1\nexample/b.go:1.1,2.1 2 0\nexample/a.go:3.1,4.1 1 0\n' "$mode" > "$TEST_PROFILE"
    bash "$repo/scripts/test.sh" ./... > "$work/output" 2>&1
    grep -q '98/100' "$work/output"
    check_clean
done

# 成功时传递全部参数，临时文件退出后消失，仓库里不生成 bin。
bash "$repo/scripts/test.sh" ./... -race -count=1 '-run=Test With Space'
printf '%s\n' ./... -race -count=1 '-run=Test With Space' > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/forwarded"
[[ ! -e "$repo/bin" ]]
[[ ! -e "$(< "$TEST_RECORD/profile")" ]]
check_clean

# 保留用户指定的 profile 路径和参数形式，含空格的路径不拆分。
for style in equals separate; do
    profile="$work/user coverage.out"
    if [[ "$style" == equals ]]; then
        args=(./... "-coverprofile=$profile")
    else
        args=(-coverprofile "$profile" ./...)
    fi
    bash "$repo/scripts/test.sh" "${args[@]}"
    cmp "$TEST_PROFILE" "$profile"
    [[ "$(< "$TEST_RECORD/profile")" == "$profile" ]]
    grep -Fxq -- "${args[0]}" "$TEST_RECORD/args"
    check_clean
    rm "$profile"
done

# 测试失败时保留退出码，不能让低覆盖率或缺失 profile 掩盖失败。
printf 'mode: set\nexample/a.go:1.1,2.1 100 0\n' > "$TEST_PROFILE"
for kind in valid missing; do
    status=0
    TEST_GO_STATUS=23 TEST_PROFILE_KIND=$kind bash "$repo/scripts/test.sh" ./... > "$work/output" 2>&1 || status=$?
    [[ "$status" == 23 ]]
    check_clean
done

# 缺失、空白和无效 profile 均不能当作覆盖率达标。
for kind in missing empty invalid; do
    status=0
    TEST_PROFILE_KIND=$kind bash "$repo/scripts/test.sh" ./... > "$work/output" 2>&1 || status=$?
    [[ "$status" != 0 ]]
    grep -q '覆盖率' "$work/output"
    check_clean
done

# 无参数默认测全仓。
printf 'mode: set\nexample/a.go:1.1,2.1 100 1\n' > "$TEST_PROFILE"
bash "$repo/scripts/test.sh"
[[ "$(< "$TEST_RECORD/forwarded")" == ./... ]]
check_clean

# 已有运行时不执行、不修改，但仍须执行门禁，并保留测试失败状态。
mkdir "$repo/bin"
printf '%s\n' 'existing runtime; never execute' > "$repo/bin/runc"
cp "$repo/bin/runc" "$work/original"
for code in 0 23; do
    rm -f "$TEST_RECORD/overlay"
    status=0
    TEST_GO_STATUS=$code bash "$repo/scripts/test.sh" ./... -count=1 || status=$?
    [[ "$status" == "$code" ]]
    printf '%s\n' ./... -count=1 > "$work/expected"
    cmp "$work/expected" "$TEST_RECORD/forwarded"
    cmp "$work/original" "$repo/bin/runc"
    [[ ! -e "$TEST_RECORD/overlay" ]]
    check_clean
done
# 系统 Bash 也要支持已有运行时和用户 profile，不能因空数组失败。
/bin/bash "$repo/scripts/test.sh" ./... "-coverprofile=$work/system coverage.out"
cmp "$TEST_PROFILE" "$work/system coverage.out"
cmp "$work/original" "$repo/bin/runc"
check_clean

printf 'mode: set\nexample/a.go:1.1,2.1 100 0\n' > "$TEST_PROFILE"
status=0
bash "$repo/scripts/test.sh" ./... > "$work/output" 2>&1 || status=$?
[[ "$status" != 0 ]]
cmp "$work/original" "$repo/bin/runc"
check_clean
printf '%s\n' '测试入口自检通过'

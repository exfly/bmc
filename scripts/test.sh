#!/usr/bin/env bash
set -euo pipefail

cd -P "$(dirname "$0")/.."
root=$(pwd -P)
if [[ $# == 0 ]]; then
    set -- ./...
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

profile="$work/coverage.out"
profile_given=false
outputdir=$root
expect_value=
for arg in "$@"; do
    if [[ "$expect_value" == profile ]]; then
        profile=$arg
        expect_value=
    elif [[ "$expect_value" == outputdir ]]; then
        outputdir=$arg
        expect_value=
    else
        case "$arg" in
            -coverprofile|-test.coverprofile)
                profile_given=true
                profile=
                expect_value=profile
                ;;
            -coverprofile=*|-test.coverprofile=*)
                profile_given=true
                profile=${arg#*=}
                ;;
            -outputdir|-test.outputdir)
                outputdir=
                expect_value=outputdir
                ;;
            -outputdir=*|-test.outputdir=*) outputdir=${arg#*=} ;;
            -args|--args|--) break ;;
        esac
    fi
done
if [[ "$profile_given" == false ]]; then
    set -- "-coverprofile=$profile" "$@"
fi

json_path() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    value=${value//$'\n'/\\n}
    value=${value//$'\r'/\\r}
    value=${value//$'\t'/\\t}
    printf '"%s"' "$value"
}

if [[ ! -f bin/runc ]]; then
    mkdir "$work/bin"
    cp bindata.go "$work/bindata.go"
    printf '%s\n' '#!/bin/sh' 'exit 1' > "$work/bin/runc"
    # 使用物理仓库路径匹配 Go 的 overlay；只在测试中提供缺失的运行时。
    printf '{"Replace":{%s:%s,%s:%s}}\n' \
        "$(json_path "$root/bindata.go")" "$(json_path "$work/bindata.go")" \
        "$(json_path "$root/bin/runc")" "$(json_path "$work/bin/runc")" > "$work/overlay.json"
    set -- "-overlay=$work/overlay.json" "$@"
fi
go test "$@"

# Go 将相对 profile 写到 outputdir；绝对路径不受 outputdir 影响。
if [[ -n "$profile" && "$profile" != /* ]]; then
    profile="${outputdir:-$root}/$profile"
fi
if [[ ! -s "$profile" ]]; then
    printf '%s\n' '错误：未生成有效的覆盖率 profile，要求覆盖率至少 98%' >&2
    exit 1
fi
# 同一区块可能由多个包重复输出，任意一次执行即算覆盖，语句数只计一次。
awk '
    NR == 1 {
        if ($0 !~ /^mode: (set|count|atomic)$/) { invalid = 1; exit }
        next
    }
    NF != 3 || $2 !~ /^[0-9]+$/ || $3 !~ /^[0-9]+$/ { invalid = 1; exit }
    { statements[$1] = $2; if ($3 > 0) covered[$1] = 1 }
    END {
        for (block in statements) {
            total += statements[block]
            if (covered[block]) hit += statements[block]
        }
        if (invalid || total == 0) {
            print "错误：覆盖率 profile 无效或没有语句，要求覆盖率至少 98%" > "/dev/stderr"
            exit 1
        }
        printf "语句覆盖率：%.6f%% (%d/%d)，阈值：98%%\n", hit * 100 / total, hit, total
        if (hit * 100 < total * 98) {
            print "错误：覆盖率低于 98%" > "/dev/stderr"
            exit 1
        }
    }
' "$profile"

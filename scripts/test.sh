#!/usr/bin/env bash
set -euo pipefail

cd -P "$(dirname "$0")/.."
root=$(pwd -P)
if [[ $# == 0 ]]; then
    set -- ./...
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-test.XXXXXX")
work=$(cd "$work" && pwd -P)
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

executor=(bash -s --)
if [[ "$(uname -s)" == Darwin ]]; then
    command -v docker >/dev/null 2>&1 || { printf '%s\n' '错误：缺少依赖 docker' >&2; exit 1; }
    printf '%s\n' '[test] 检查 Docker'
    docker info >/dev/null || { status=$?; printf '[test] Docker 不可用（退出码 %s）\n' "$status" >&2; exit "$status"; }
    executor=(docker run --rm -i -v bmc-go-cache:/tmp/gocache -w "$root")
    # 保持宿主路径不变，用户 profile 和其他测试产物直接写回指定目录。
    directories=("$root" "$work")
    profile_path=$profile
    if [[ "$profile_path" != /* ]]; then profile_path="${outputdir:-$root}/$profile_path"; fi
    for directory in "${outputdir:-$root}" "$(dirname "$profile_path")"; do
        directory=$(cd "$directory" && pwd -L)
        found=false
        for mounted in "${directories[@]}"; do
            if [[ "$directory" == "$mounted" ]]; then found=true; break; fi
        done
        if [[ "$found" == false ]]; then directories+=("$directory"); fi
    done
    for directory in "${directories[@]}"; do
        executor+=(--mount "type=bind,src=$directory,dst=$directory")
    done
    for variable in GITHUB_ACTIONS GOSUMDB GOPROXY GOPATH GOMODCACHE GOCACHE; do
        if declare -p "$variable" >/dev/null 2>&1; then executor+=(-e "$variable=${!variable}"); fi
    done
    printf '%s\n' '[test] 在 Linux Docker 环境运行测试'
    go_version=$(awk '$1 == "go" { print $2 }' "$root/go.mod")
    [[ "$go_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { printf 'go.mod 的 Go 版本必须是完整版本号\n' >&2; exit 1; }
    registry=${DOCKER_REGISTRY:-docker.1ms.run}
    while [[ "$registry" == */ ]]; do registry=${registry%/}; done
    executor+=("$registry/library/golang:$go_version" bash -s --)
fi

"${executor[@]}" "$root" "$work" "$profile" "$outputdir" "$@" <<'BASH'
set -euo pipefail
root=$1 work=$2 profile=$3 outputdir=$4
shift 4
cd "$root"
export GOOS=linux
export GOSUMDB=${GOSUMDB-sum.golang.google.cn} GOPROXY=${GOPROXY-https://goproxy.cn,direct}
if [[ "${GITHUB_ACTIONS:-}" != true ]]; then
    export GOPATH=${GOPATH-/tmp/gocache/go-mod} GOMODCACHE=${GOMODCACHE-/tmp/gocache/go-mod} GOCACHE=${GOCACHE-/tmp/gocache/go-cache}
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
BASH

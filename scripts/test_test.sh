#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-test-selfcheck.XXXXXX")
work=$(cd "$work" && pwd -P)
trap 'rm -rf -- "$work"' EXIT
repo="$work/repo with spaces"
mkdir -p "$repo/scripts" "$work/tools" "$work/temp" "$work/record"
cp "$root/scripts/test.sh" "$repo/scripts/test.sh"
printf 'module fixture\n\ngo 1.25.0\n' > "$repo/go.mod"
cp "$root/bindata.go" "$repo/bindata.go"
cp "$root/config.json" "$repo/config.json"

# 两个平台必须通过 bash -s 执行同一份 heredoc，不能递归运行入口。
if ! grep -Fq "<<'BASH'" "$repo/scripts/test.sh" ||
   grep -Eq 'exec bash scripts/test.sh|bash -c' "$repo/scripts/test.sh"; then
    printf '%s\n' '测试入口必须使用共享 bash -s heredoc，禁止递归执行' >&2
    exit 1
fi

# 自检默认走非 CI 分支，CI 环境保留行为在下面单独检查。
export GITHUB_ACTIONS=false
unset DOCKER_REGISTRY GOSUMDB GOPROXY GOPATH GOMODCACHE GOCACHE CGO_ENABLED GOOS TEST_OS

# 宿主即使是 macOS，原有自检仍验证 Linux 分支。
cat > "$work/tools/uname" <<'STUB'
#!/bin/bash
printf '%s\n' "${TEST_OS:-Linux}"
STUB
chmod +x "$work/tools/uname"
export PATH="$work/tools:$PATH"

# 用真实 Go 编译嵌入声明，覆盖缺文件和整个目录不存在的情况。
# fixture 只有标准库依赖，不应访问模块代理或校验服务。
export GOPROXY=off GOSUMDB=off
real_go=$(command -v go)
# fixture 只检查 Go 参数和 overlay，生成宿主可执行文件，不依赖 Docker。
export TEST_REAL_GO="$real_go" TEST_HOST_OS="$("$real_go" env GOHOSTOS)"
cat > "$work/tools/go" <<'STUB'
#!/bin/bash
GOOS=$TEST_HOST_OS exec "$TEST_REAL_GO" "$@"
STUB
chmod +x "$work/tools/go"
fixture="$work/real go fixture"
mkdir -p "$fixture/scripts"
cp "$root/scripts/test.sh" "$fixture/scripts/test.sh"
cp "$root/bindata.go" "$fixture/bindata.go"
cp "$root/config.json" "$fixture/config.json"
printf 'module example.com/fixture\n\ngo 1.25.0\n' > "$fixture/go.mod"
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

# macOS 用真实 Linux Docker，避免宿主 Go 版本的 race/CGO 行为掩盖问题。
fixture_os=Linux
if [[ "$TEST_HOST_OS" == darwin ]]; then fixture_os=Darwin; fi
ln -s "$fixture/results with spaces" "$work/linked fixture results"
for profile in 'race coverage.out' "$work/linked fixture results/absolute race.out"; do
    if ! TEST_OS=$fixture_os CGO_ENABLED=1 /bin/bash "$fixture/scripts/test.sh" ./... -race -count=1 \
        "-outputdir=$work/linked fixture results" "-coverprofile=$profile" > "$work/real-output" 2>&1; then
        printf '%s\n' '真实 Go -race / 符号链接路径回归失败' "$(< "$work/real-output")" >&2
        exit 1
    fi
done

# 默认场景必须检查未设置变量时的行为，不能继承 fixture 的离线配置。
unset GOPROXY GOSUMDB GOPATH GOMODCACHE GOCACHE
cat > "$work/tools/go" <<'GO'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$@" > "$TEST_RECORD/args"
printf '%s\n' "${CGO_ENABLED-}" "${GOOS-}" "${GOSUMDB-}" "${GOPROXY-}" \
    "${GOPATH-}" "${GOMODCACHE-}" "${GOCACHE-}" > "$TEST_RECORD/go-env"
[[ "$1" == test ]]
shift
: > "$TEST_RECORD/forwarded"
profile=
outputdir=$PWD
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
        -coverprofile=*|-test.coverprofile=*) profile=${1#*=} ;;
        -coverprofile|-test.coverprofile)
            shift
            profile=$1
            ;;
        -outputdir=*|-test.outputdir=*) outputdir=${1#*=} ;;
        -outputdir|-test.outputdir) shift; outputdir=$1 ;;
        -args|--args|--) printf '%s\n' "$@" >> "$TEST_RECORD/forwarded"; break ;;
        *) printf '%s\n' "$1" >> "$TEST_RECORD/forwarded" ;;
    esac
    shift
done
if [[ -n "$profile" ]]; then
    if [[ "$profile" != /* ]]; then profile="${outputdir:-$PWD}/$profile"; fi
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
# Darwin 和 Linux 接收完全相同的执行体，mock 不递归调用入口。
cp "$TEST_RECORD/go-env" "$work/linux-go-env"
cat > "$work/tools/bash" <<'STUB'
#!/bin/bash
set -euo pipefail
if [[ "${1:-}" == -s ]]; then
    cp /dev/stdin "$TEST_RECORD/body-${TEST_OS:-Linux}"
    exec /bin/bash "$@" < "$TEST_RECORD/body-${TEST_OS:-Linux}"
fi
exec /bin/bash "$@"
STUB
chmod +x "$work/tools/bash"
printf 'mode: set\nexample/a.go:1.1,2.1 100 1\n' > "$TEST_PROFILE"
/bin/bash "$repo/scripts/test.sh"
cat > "$work/tools/docker" <<'STUB'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$@" > "$TEST_RECORD/docker-$1"
case "$1" in
    info) exit "${TEST_DOCKER_INFO_STATUS:-0}" ;;
    run)
        shift
        : > "$TEST_RECORD/docker-mounts"
        cache_mounts=0
        while [[ "$1" != "${DOCKER_REGISTRY:-docker.1ms.run}/library/golang:1.25.0" ]]; do
            case "$1" in
                --mount)
                    source=${2#type=bind,src=}
                    source=${source%,dst=*}
                    [[ "$2" == "type=bind,src=$source,dst=$source" && -d "$source" ]] || {
                        printf '无效 Docker bind mount：%s\n' "$2" >&2; exit 99;
                    }
                    printf '%s\n' "$source" >> "$TEST_RECORD/docker-mounts"
                    shift 2 ;;
                -v)
                    [[ "$2" == bmc-go-cache:/tmp/gocache ]] || {
                        printf '无效 Docker volume：%s\n' "$2" >&2; exit 99;
                    }
                    cache_mounts=$((cache_mounts + 1))
                    shift 2 ;;
                -w|--workdir|-e|--env) shift 2 ;;
                --rm|-i) shift ;;
                *) printf '意外 Docker 参数：%s\n' "$1" >&2; exit 99 ;;
            esac
        done
        shift
        for directory in "$4" "$5"; do
            grep -Fxq -- "$directory" "$TEST_RECORD/docker-mounts" || {
                printf '缺少 Docker bind mount：%s\n' "$directory" >&2; exit 99;
            }
        done
        [[ "$cache_mounts" == 1 ]] || { printf 'Docker 缓存必须只挂载一次\n' >&2; exit 99; }
        if [[ "${TEST_DOCKER_RUN_STATUS:-0}" != 0 ]]; then exit "$TEST_DOCKER_RUN_STATUS"; fi
        [[ "$1" == bash && "$2" == -s ]]
        "$@"
        ;;
    *) exit 99 ;;
esac
STUB
chmod +x "$work/tools/docker"
export TEST_OS=Darwin
printf 'mode: set\nexample/a.go:1.1,2.1 100 1\n' > "$TEST_PROFILE"
rm -f "$TEST_RECORD/docker-info" "$TEST_RECORD/docker-run"
/bin/bash "$repo/scripts/test.sh" ./... -race -count=1 '-run=Test With Space'
[[ -f "$TEST_RECORD/docker-info" && -f "$TEST_RECORD/docker-run" ]] || {
    printf 'Darwin 未使用 Docker 运行测试\n' >&2; exit 1;
}
for argument in --rm "${DOCKER_REGISTRY:-docker.1ms.run}/library/golang:1.25.0" 'bmc-go-cache:/tmp/gocache'; do
    grep -Fxq -- "$argument" "$TEST_RECORD/docker-run"
done
grep -Fxq "type=bind,src=$repo,dst=$repo" "$TEST_RECORD/docker-run"
printf '%s\n' ./... -race -count=1 '-run=Test With Space' > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/forwarded"
printf '%s\n' "${CGO_ENABLED-}" linux sum.golang.google.cn https://goproxy.cn,direct \
    /tmp/gocache/go-mod /tmp/gocache/go-mod /tmp/gocache/go-cache > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/go-env"
cmp "$work/linux-go-env" "$TEST_RECORD/go-env"
cmp "$TEST_RECORD/body-Linux" "$TEST_RECORD/body-Darwin"
check_clean

# CI 与非 CI 都保留调用者环境，两种平台都检查。
for os in Linux Darwin; do
    for ci in false true; do
        TEST_OS=$os GITHUB_ACTIONS=$ci GOSUMDB=original-sum GOPROXY=original-proxy \
            GOPATH=/original/go GOMODCACHE=/original/mod GOCACHE=/original/cache \
            /bin/bash "$repo/scripts/test.sh"
        printf '%s\n' "${CGO_ENABLED-}" linux original-sum original-proxy /original/go /original/mod /original/cache > "$work/expected"
        cmp "$work/expected" "$TEST_RECORD/go-env"
        check_clean
    done
done

for os in Linux Darwin; do
    TEST_OS=$os GITHUB_ACTIONS=false GOSUMDB= GOPROXY= GOPATH= GOMODCACHE= GOCACHE= \
        /bin/bash "$repo/scripts/test.sh"
    printf '%s\n' "${CGO_ENABLED-}" linux '' '' '' '' '' > "$work/expected"
    cmp "$work/expected" "$TEST_RECORD/go-env"
    if [[ "$os" == Darwin ]]; then
        for variable in GOSUMDB GOPROXY GOPATH GOMODCACHE GOCACHE; do
            grep -Fxq "$variable=" "$TEST_RECORD/docker-run"
        done
    fi
done

# 仓库内外的相对/绝对路径和两种参数形式，均须保留用户产物。
mkdir -p "$repo/results with spaces" "$work/external results"
ln -s "$work/external results" "$work/linked results"
for outputdir in '' 'results with spaces' "$work/external results" "$work/linked results"; do
    for profile in 'user coverage.out' "$work/external results/absolute coverage.out" "$work/linked results/absolute coverage.out"; do
        for style in equals separate; do
            if [[ "$style" == equals ]]; then
                args=(./... "-test.coverprofile=$profile" "-test.outputdir=$outputdir")
            else
                args=(./... -coverprofile "$profile" -outputdir "$outputdir")
            fi
            /bin/bash "$repo/scripts/test.sh" "${args[@]}"
            actual=$profile
            if [[ "$actual" != /* ]]; then
                actual="${outputdir:-$repo}/$actual"
                [[ "$actual" == /* ]] || actual="$repo/$actual"
            fi
            cmp "$TEST_PROFILE" "$actual"
            if [[ "$actual" == "$work/external results/"* ]]; then
                grep -Fxq "type=bind,src=$work/external results,dst=$work/external results" "$TEST_RECORD/docker-run"
            fi
            # 宿主能访问符号链接不能证明容器能访问，必须检查原路径的 mount 目标。
            if [[ "$actual" == "$work/linked results/"* || "$outputdir" == "$work/linked results" ]]; then
                grep -Fxq "type=bind,src=$work/linked results,dst=$work/linked results" "$TEST_RECORD/docker-run"
            fi
            rm "$actual"
            check_clean
        done
    done
done
/bin/bash "$repo/scripts/test.sh"
[[ "$(< "$TEST_RECORD/forwarded")" == ./... ]]
# -args 后的内容只交给测试程序，不能被外层当作挂载路径。
/bin/bash "$repo/scripts/test.sh" ./... -args -outputdir '/does not exist' -coverprofile ignored
printf '%s\n' ./... -args -outputdir '/does not exist' -coverprofile ignored > "$work/expected"
cmp "$work/expected" "$TEST_RECORD/forwarded"

for failure in info run go coverage; do
    status=0
    case "$failure" in
        info) TEST_DOCKER_INFO_STATUS=37 /bin/bash "$repo/scripts/test.sh" > "$work/output" 2>&1 || status=$?; expected=37 ;;
        run) TEST_DOCKER_RUN_STATUS=31 /bin/bash "$repo/scripts/test.sh" > "$work/output" 2>&1 || status=$?; expected=31 ;;
        go) TEST_GO_STATUS=23 /bin/bash "$repo/scripts/test.sh" > "$work/output" 2>&1 || status=$?; expected=23 ;;
        coverage)
            printf 'mode: set\nexample/a.go:1.1,2.1 100 0\n' > "$TEST_PROFILE"
            /bin/bash "$repo/scripts/test.sh" > "$work/output" 2>&1 || status=$?
            expected=1
            grep -q '98%' "$work/output"
            ;;
    esac
    [[ "$status" == "$expected" ]]
    check_clean
done
cmp "$work/original" "$repo/bin/runc"
cmp "$root/bindata.go" "$repo/bindata.go"
# 缺 Docker 时不能借用宿主安装，也不能误用本地 Go。
mkdir "$work/minimal"
for tool in dirname uname mktemp rm; do ln -s "$(command -v "$tool")" "$work/minimal/$tool"; done
status=0
PATH="$work/minimal" /bin/bash "$repo/scripts/test.sh" > "$work/output" 2>&1 || status=$?
[[ "$status" != 0 ]]
grep -q '[Dd]ocker' "$work/output"
check_clean
# 镜像名前必须去掉全部尾斜杠，Docker 失败状态仍保留。
cat > "$work/tools/docker" <<'STUB'
#!/bin/bash
[[ "$1" != info ]] || exit 0
printf '%s\n' "$@" > "$TEST_RECORD/docker-run"
exit 23
STUB
for registry in '<unset>' '' docker.1ms.run/ registry.example:5000 registry.example:5000/// docker.io docker.io///; do
    expected=${registry:-docker.1ms.run}
    if [[ "$registry" == '<unset>' ]]; then expected=docker.1ms.run; fi
    while [[ "$expected" == */ ]]; do expected=${expected%/}; done
    status=0
    if [[ "$registry" == '<unset>' ]]; then
        (unset DOCKER_REGISTRY; TEST_OS=Darwin /bin/bash "$repo/scripts/test.sh") > "$work/output" 2>&1 || status=$?
    else
        TEST_OS=Darwin DOCKER_REGISTRY=$registry /bin/bash "$repo/scripts/test.sh" > "$work/output" 2>&1 || status=$?
    fi
    [[ "$status" == 23 ]]
    grep -Fxq "$expected/library/golang:1.25.0" "$TEST_RECORD/docker-run"
done
printf '%s\n' '测试入口自检通过'

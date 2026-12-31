#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
grep -Fq 'directory: /tools/runc' "$root/.github/dependabot.yml"
grep -Fq 'package-ecosystem: gomod' "$root/.github/dependabot.yml"
grep -Fq 'package-ecosystem: github-actions' "$root/.github/dependabot.yml"
build_workflow="$root/.github/workflows/ci.yml"
for required in 'uses: crazy-max/ghaction-github-runtime@v3' 'go-version-file: go.mod' 'run: bash scripts/build.sh' 'BUILDKIT_CACHE_SCOPE: bmc-'; do
    grep -Fq "$required" "$build_workflow"
done
# 构建入口从 go.mod 读取完整补丁版本，默认同时构建两个架构。
grep -Fq 'GO_VERSION=$(awk '\''$1 == "go" { print $2 }'\'' "$root/go.mod")' "$root/scripts/build.sh"
grep -Fq '[[ "$GO_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]' "$root/scripts/build.sh"
grep -Fxq 'export GO_VERSION' "$root/scripts/build.sh"
grep -Fxq 'exec docker buildx bake "$@"' "$root/scripts/build.sh"
grep -Fq 'group "default" {' "$root/docker-bake.hcl"
grep -Fq 'targets = ["build-amd64", "build-arm64"]' "$root/docker-bake.hcl"
# macOS 示例测试依赖必须在同一个 job 中提前安装。
if ! awk '
    /^  [[:alnum:]_-]+:/ { job = $1 }
    job == "example:" && /^    runs-on: macos-latest$/ { macos = 1 }
    job == "example:" && /run: brew install ansible coreutils gnu-sed$/ { installed = 1 }
    job == "example:" && /name: Test offline example scripts without a VM$/ {
        tests = 1
        if (!macos || !installed) invalid = 1
    }
    job == "example:" && /for test in example\/ansible-docker\/tests\/\*_test.sh; do/ {
        loop = 1
        if (!tests || !installed) invalid = 1
    }
    END { exit !(macos && installed && tests && loop && !invalid) }
' "$build_workflow"; then
    printf '%s\n' 'example job 必须先在 macOS 安装 ansible、coreutils 和 gnu-sed，再运行全部示例测试' >&2
    exit 1
fi
for required in 'cache-from = BUILDKIT_CACHE_SCOPE' 'cache-to = BUILDKIT_CACHE_SCOPE' 'type=gha,scope=${BUILDKIT_CACHE_SCOPE}-amd64' 'type=gha,scope=${BUILDKIT_CACHE_SCOPE}-arm64' 'mode=max'; do
    grep -Fq "$required" "$root/docker-bake.hcl"
done
workflow="$root/.github/workflows/dependabot-merge.yml"
for required in 'workflow_run:' 'dependabot[bot]' '49699333' 'base.ref' 'head.repo.full_name' 'test' 'build' 'match-head-commit' '.head.sha' '.conclusion' '.run_attempt' 'go.sum' 'tools/runc/go.mod'; do
    grep -Fq "$required" "$workflow"
done
! grep -Eq 'actions/checkout|pull_request_target|--auto' "$workflow"
temp_root=${TMPDIR:-/tmp}
if [[ -n "${CLAUDE_JOB_DIR:-}" ]]; then temp_root=$CLAUDE_JOB_DIR/tmp; fi
mkdir -p "$temp_root"
work=$(mktemp -d "$(cd "$temp_root" && pwd -P)/dependencies.XXXXXX")
export TMPDIR="$work" GOPROXY=off GOTOOLCHAIN=local
trap 'rm -rf -- "$work"' EXIT
mkdir "$work/bin"
awk '/^        run: \|/ { script=1; next } script { sub(/^          /, ""); print }' "$workflow" > "$work/merge.sh"
cat > "$work/bin/gh" <<'SH'
#!/bin/bash
set -euo pipefail
if [[ "$1" == pr && "$2" == merge ]]; then
    printf '%s\n' "$@" >> "$RECORD"
    exit
fi
[[ "$1" == api ]] || exit 99
path=${!#}
case "$path" in
    */actions/runs/10) printf '{"head_sha":"abc","workflow_id":99,"run_attempt":2}' ;;
    */actions/workflows/99/runs*) printf '{"workflow_runs":[{"id":%s}]}' "${LATEST_ID:-10}" ;;
    */attempts/2/jobs*) printf '[[{"unused":true}]]' | jq --arg conclusion "${BUILD_RESULT:-success}" '[{jobs:[{name:"test",conclusion:"success"},{name:"build",conclusion:$conclusion}]}]' ;;
    */commits/abc/pulls) printf '[{"number":7}]' ;;
    */pulls/7) jq -n --arg user "${AUTHOR:-dependabot[bot]}" --argjson id "${AUTHOR_ID:-49699333}" --arg head "${HEAD_REPO:-owner/repo}" --arg sha "${HEAD_SHA:-abc}" --arg base "${BASE:-main}" '{state:"open",draft:false,user:{login:$user,id:$id},base:{ref:$base,repo:{full_name:"owner/repo"}},head:{sha:$sha,repo:{full_name:$head}}}' ;;
    */pulls/7/files*) jq -n --arg file "${FILE:-tools/runc/go.mod}" '[[{filename:$file}]]' ;;
    *) printf '未预期 API：%s\n' "$path" >&2; exit 99 ;;
esac
SH
chmod +x "$work/bin/gh"
export PATH="$work/bin:$PATH" GH_REPO=owner/repo RUN_ID=10 RECORD="$work/merged"
bash "$work/merge.sh"
printf '%s\n' pr merge 7 --squash --match-head-commit abc > "$work/expected"
cmp "$work/expected" "$RECORD"
for invalid in 'AUTHOR=someone' 'AUTHOR_ID=1' 'HEAD_REPO=fork/repo' 'HEAD_SHA=stale' 'BASE=other' 'BUILD_RESULT=failure' 'BUILD_RESULT=null' 'LATEST_ID=11' 'FILE=scripts/untrusted.sh'; do
    rm -f "$RECORD"
    env "$invalid" bash "$work/merge.sh" > "$work/log" 2>&1 || true
    [[ ! -e "$RECORD" ]] || { printf '错误地合并了 %s\n' "$invalid" >&2; exit 1; }
done
# 缓存用例替代要求每次联网的旧下载用例，保留真实 metadata 校验器。
mkdir -p "$work/repo/scripts" "$work/repo/tools/runc"
cp "$root/scripts/download-runc.sh" "$work/repo/scripts/"
(cd "$root" && go build -o "$work/metadata" ./scripts/runc-metadata)
export TEST_METADATA="$work/metadata" RECORD="$work/runc-record" BMC_RUNC_CACHE_DIR="$work/cache"
export HASH
HASH=$(printf runtime | sha256sum); HASH=${HASH%% *}
cat > "$work/bin/go" <<'SH'
#!/bin/bash
set -eu
[[ "$1" == run && "$2" == ./scripts/runc-metadata ]] || exit 99
printf 'go\n' >> "$RECORD"
shift 2
exec "$TEST_METADATA" "$@"
SH
cat > "$work/bin/curl" <<'SH'
#!/bin/bash
set -eu
printf 'curl\n' >> "$RECORD"
[[ "${OFFLINE:-0}" == 0 ]] || exit 22
url=${!#}
if [[ "$url" == *https://api.github.com/* ]]; then
    [[ "${API_FAIL:-0}" == 0 ]] || exit 22
    while [[ "$1" != --output ]]; do shift; done
    exec > "$2"
    printf '{"tag_name":"%s","assets":[{"name":"runc.amd64","digest":"%s"},{"name":"runc.arm64","digest":"%s"}]}' "${API_TAG:-v1.6.1}" "${DIGEST:-sha256:$HASH}" "${DIGEST:-sha256:$HASH}"
else
    [[ "${DOWNLOAD_FAIL:-0}" == 0 ]] || exit 23
    while [[ "$1" != --output ]]; do shift; done
    printf '%s' "${CONTENT:-runtime}" > "$2"
    if [[ "${INTERRUPT:-0}" == 1 ]]; then kill -TERM "$PPID"; exit 23; fi
    if [[ "${RACE:-0}" == 1 ]]; then printf existing > "$TEST_REPO/bin/runc"; fi
fi
SH
# 模拟不同文件系统：原子发布只允许链接同目录的临时文件。
real_ln=$(command -v ln)
export REAL_LN=$real_ln
cat > "$work/bin/ln" <<'SH'
#!/bin/bash
set -eu
if [[ "$1" != -s ]]; then
    source_dir=$(cd "$(dirname "$1")" && pwd -P)
    target_dir=$(cd "$(dirname "$2")" && pwd -P)
    [[ "$source_dir" == "$target_dir" ]] || { printf 'Invalid cross-device link\n' >&2; exit 18; }
fi
exec "$REAL_LN" "$@"
SH
chmod +x "$work/bin/go" "$work/bin/curl" "$work/bin/ln"
export TEST_REPO="$work/repo"
unset GITHUB_RELEASE_PROXY_PREFIX
printf 'require github.com/opencontainers/runc v1.6.1\n' > "$work/repo/tools/runc/go.mod"
run_runc() { bash "$work/repo/scripts/download-runc.sh" "${1:-amd64}"; }
reject_runc() {
    if run_runc "${1:-amd64}" > "$work/log" 2>&1; then
        printf '应当失败的 runc 调用成功了\n' >&2; exit 1
    fi
}
reset_runc() { rm -rf "$work/repo/bin" "$BMC_RUNC_CACHE_DIR"; : > "$RECORD"; }
run_runc
[[ "$(< "$work/repo/bin/runc")" == runtime && -x "$work/repo/bin/runc" ]]
: > "$RECORD"
OFFLINE=1 run_runc
[[ ! -s "$RECORD" ]] || { printf '暖缓存仍执行 curl 或 go\n' >&2; exit 1; }
rm "$work/repo/bin/runc"
OFFLINE=1 run_runc
[[ ! -s "$RECORD" && "$(< "$work/repo/bin/runc")" == runtime ]]
# 默认代理与显式相同代理共用缓存，显式空值必须单独获取直连摘要。
GITHUB_RELEASE_PROXY_PREFIX=https://gh-proxy.org/ OFFLINE=1 run_runc
[[ ! -s "$RECORD" ]]
GITHUB_RELEASE_PROXY_PREFIX= OFFLINE=1 reject_runc
GITHUB_RELEASE_PROXY_PREFIX= run_runc
: > "$RECORD"
GITHUB_RELEASE_PROXY_PREFIX= OFFLINE=1 run_runc
[[ ! -s "$RECORD" ]]
# 来源、架构、版本都不能复用已有快照。
GITHUB_RELEASE_PROXY_PREFIX=https://user:secret@mirror/ OFFLINE=1 reject_runc
! grep -q 'secret' "$work/log"
OFFLINE=1 reject_runc arm64
printf 'require github.com/opencontainers/runc v1.6.2\n' > "$work/repo/tools/runc/go.mod"
OFFLINE=1 reject_runc
API_TAG=v1.6.2 run_runc
printf 'require github.com/opencontainers/runc v1.6.1\n' > "$work/repo/tools/runc/go.mod"
# 已有错误文件、目录和链接必须保留。
printf existing > "$work/repo/bin/runc"
OFFLINE=1 reject_runc
[[ "$(< "$work/repo/bin/runc")" == existing ]]
rm "$work/repo/bin/runc"
mkdir "$work/repo/bin/runc"
reject_runc
rmdir "$work/repo/bin/runc"
printf runtime > "$work/victim"
ln -s "$work/victim" "$work/repo/bin/runc"
reject_runc
[[ "$(< "$work/victim")" == runtime ]]
rm "$work/repo/bin/runc"
rmdir "$work/repo/bin"
ln -s "$work" "$work/repo/bin"
reject_runc
rm "$work/repo/bin"
# 缓存路径、摘要和二进制不接受链接、不安全权限或损坏内容。
for kind in link parent-link permissions digest-permissions binary-permissions digest binary binary-link digest-link binary-directory; do
    reset_runc
    run_runc
    rm "$work/repo/bin/runc"
    digest_file=$(find "$BMC_RUNC_CACHE_DIR" -name '*.sha256' -type f)
    binary_file=$(find "$BMC_RUNC_CACHE_DIR" -name '*.runc' -type f)
    [[ -n "$digest_file" && -n "$binary_file" ]]
    case "$kind" in
        link) mv "$BMC_RUNC_CACHE_DIR" "$work/moved"; ln -s "$work/moved" "$BMC_RUNC_CACHE_DIR" ;;
        parent-link) mkdir "$work/parent"; ln -s "$BMC_RUNC_CACHE_DIR" "$work/parent/link"; BMC_RUNC_CACHE_DIR="$work/parent/link/cache" reject_runc; rm -rf "$work/parent"; continue ;;
        permissions) chmod 777 "$BMC_RUNC_CACHE_DIR" ;;
        digest-permissions) chmod 666 "$digest_file" ;;
        binary-permissions) chmod 777 "$binary_file" ;;
        digest) printf bad > "$digest_file" ;;
        binary) printf bad > "$binary_file" ;;
        binary-link) rm "$binary_file"; ln -s "$work/victim" "$binary_file" ;;
        digest-link) cp "$digest_file" "$work/digest"; rm "$digest_file"; ln -s "$work/digest" "$digest_file" ;;
        binary-directory) rm "$binary_file"; mkdir "$binary_file" ;;
    esac
    OFFLINE=1 reject_runc
    [[ ! -e "$work/repo/bin/runc" ]]
    rm -rf "$work/moved"
done
# 冷启动错误路径不留下二进制或临时文件。
for failure in 'DIGEST=sha256:bad' 'DIGEST=null' 'API_FAIL=1' 'DOWNLOAD_FAIL=1' 'CONTENT=corrupt' 'API_TAG=v9.9.9' 'INTERRUPT=1'; do
    reset_runc
    if env "$failure" bash "$work/repo/scripts/download-runc.sh" amd64 > "$work/log" 2>&1; then exit 1; fi
    [[ ! -e "$work/repo/bin/runc" ]]
    [[ -z "$(find "$BMC_RUNC_CACHE_DIR" -name '.tmp.*' -print)" ]]
    [[ -z "$(find "$work/repo/bin" -name '.tmp.*' -print 2>/dev/null)" ]]
done
reset_runc
RACE=1 reject_runc
[[ "$(< "$work/repo/bin/runc")" == existing ]]
# 两个进程同时发布，至多一个报目标已存在，文件不能损坏。
reset_runc
run_runc > "$work/first.log" 2>&1 & first=$!
run_runc > "$work/second.log" 2>&1 & second=$!
first_status=0; wait "$first" || first_status=$?
second_status=0; wait "$second" || second_status=$?
[[ "$first_status" == 0 || "$second_status" == 0 ]]
OFFLINE=1 run_runc
[[ "$(< "$work/repo/bin/runc")" == runtime ]]
[[ -z "$(find "$BMC_RUNC_CACHE_DIR" "$work/repo/bin" -name '.tmp.*' -print)" ]]
# 默认缓存位置也能持久复用，不依赖 agent 专用环境变量。
reset_runc
XDG_CACHE_HOME="$work/default-cache" BMC_RUNC_CACHE_DIR="$work/default-cache/bmc/runc" run_runc
: > "$RECORD"
env -u BMC_RUNC_CACHE_DIR -u CLAUDE_JOB_DIR XDG_CACHE_HOME="$work/default-cache" OFFLINE=1 bash "$work/repo/scripts/download-runc.sh" amd64
[[ ! -s "$RECORD" ]]
reject_runc ppc64le
printf 'require github.com/opencontainers/runc latest\n' > "$work/repo/tools/runc/go.mod"
reject_runc
printf '%s\n' '依赖配置与 runc 缓存测试通过'

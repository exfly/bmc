#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
grep -Fq 'directory: /tools/runc' "$root/.github/dependabot.yml"
grep -Fq 'package-ecosystem: gomod' "$root/.github/dependabot.yml"
grep -Fq 'package-ecosystem: github-actions' "$root/.github/dependabot.yml"
grep -Fq 'bash scripts/build.sh' "$root/.github/workflows/ci.yml"
workflow="$root/.github/workflows/dependabot-merge.yml"
for required in 'workflow_run:' 'dependabot[bot]' '49699333' 'base.ref' 'head.repo.full_name' 'test' 'build' 'match-head-commit' '.head.sha' '.conclusion' '.run_attempt' 'go.sum' 'tools/runc/go.mod'; do
    grep -Fq "$required" "$workflow"
done
! grep -Eq 'actions/checkout|pull_request_target|--auto' "$workflow"
work=$(mktemp -d)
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
bash "$root/scripts/download-runc_test.sh"
printf '%s\n' '依赖配置测试通过'

#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
gnu_mv=$(command -v gmv || command -v mv)
"$gnu_mv" --version | grep -Fq 'GNU coreutils' || fail 'PATH 回归需要已有 GNU mv 或 gmv'
export GNU_MV="$gnu_mv"
mkdir -p "$work/bin"
# 固定工具集合，避免宿主 PATH 中其他 GNU 工具掩盖 BSD mv 问题。
for tool in dirname mktemp rm rmdir ln grep mkdir cat chmod cp wc tr cmp; do
    ln -s "$(command -v "$tool")" "$work/bin/$tool"
done
ln -s "$(command -v bash)" "$work/bin/bash"
cat > "$work/bsd-mv" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == --version || "${1:-}" == -fT ]]; then
    printf 'mv: illegal option -- T\n' >&2
    exit 64
fi
exec "$GNU_MV" "$@"
SH
cat > "$work/broken-mv" <<'SH'
#!/usr/bin/env bash
if [[ "${1:-}" == --version ]]; then exec "$GNU_MV" "$@"; fi
printf 'mv-original-error-fixture\n' >&2
exit 42
SH
chmod +x "$work/bsd-mv" "$work/broken-mv"
failed=0
for scenario in bsd-gmv gnu missing broken; do
    rm -f "$work/bin/mv" "$work/bin/gmv"
    case "$scenario" in
        bsd-gmv) ln -s "$work/bsd-mv" "$work/bin/mv"; ln -s "$gnu_mv" "$work/bin/gmv" ;;
        gnu) ln -s "$gnu_mv" "$work/bin/mv" ;;
        missing) ln -s "$work/bsd-mv" "$work/bin/mv" ;;
        broken) ln -s "$work/broken-mv" "$work/bin/mv" ;;
    esac
    status=0
    PATH="$work/bin" bash "$root/example/ansible-docker/tests/ansible-docker-binaries_test.sh" > "$work/output" 2>&1 || status=$?
    case "$scenario" in
        bsd-gmv|gnu) [[ "$status" == 0 ]] && continue ;;
        missing) [[ "$status" != 0 ]] && grep -Fq '缺少用于二进制安装 mock 测试的 GNU mv 或 gmv' "$work/output" && continue ;;
        broken) [[ "$status" != 0 ]] && grep -Fq 'mv-original-error-fixture' "$work/output" && continue ;;
    esac
    cat "$work/output" >&2
    printf 'FAIL: binaries PATH 场景 %s，退出码 %s\n' "$scenario" "$status" >&2
    failed=1
done
[[ "$failed" == 0 ]] || exit 1
printf '%s\n' 'ansible-docker binaries GNU/BSD PATH 和原始失败日志测试通过'

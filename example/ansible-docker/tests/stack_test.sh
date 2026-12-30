#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/bmc-stack-test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
fail() { printf '%s\n' "$*" >&2; exit 1; }

for entry in scripts/ci.sh example/ansible-docker/ci.sh example/ansible-docker/package.sh; do
    # 只加载真实入口的错误处理；不运行构建、下载或 VM 命令。
    if [[ "$entry" == scripts/ci.sh ]]; then
        awk '/^cd "\$root"/ { exit } { print }' "$root/$entry" > "$work/entry.sh"
    else
        awk '/^root=/ { exit } { print }' "$root/$entry" > "$work/entry.sh"
    fi
    for scenario in nested subshell substitution pipeline explicit captured; do
        [[ "$scenario" != explicit || "$entry" != scripts/ci.sh ]] || continue
        cp "$work/entry.sh" "$work/run.sh"
        cat >> "$work/run.sh" <<'SH'
trap 'status=$?; printf "%s\n" "$status" > "$STACK_CLEANUP"' EXIT
reject() { return 37; }
inner() {
    case "$STACK_SCENARIO" in
        nested) reject "$STACK_SECRET" ;;
        subshell) ( reject "$STACK_SECRET" ) ;;
        substitution) value=$(reject "$STACK_SECRET") ;;
        pipeline) printf '%s\n' "$STACK_SECRET" | reject ;;
        explicit) fail 'explicit failure' ;;
        captured)
            reject "$STACK_SECRET" || status=$?
            [[ "$status" == 37 ]]
            if reject; then return 99; fi
            ! reject
            ;;
    esac
}
outer() { inner "$STACK_SECRET"; }
outer 'secret-command-argument'
SH
        status=0
        STACK_CLEANUP="$work/cleanup" STACK_SCENARIO="$scenario" STACK_SECRET=secret-environment-value \
            bash "$work/run.sh" > "$work/output" 2>&1 || status=$?
        expected=37
        [[ "$scenario" != explicit ]] || expected=1
        [[ "$scenario" != captured ]] || expected=0
        [[ "$status" == "$expected" ]] || fail "$entry $scenario: expected $expected, got $status"
        [[ "$(< "$work/cleanup")" == "$expected" ]] || fail "$entry $scenario: EXIT cleanup lost status"
        if [[ "$scenario" == captured ]]; then
            [[ ! -s "$work/output" ]] || fail "$entry: captured failure printed a stack"
            continue
        fi
        for function in inner outer main; do
            grep -Eq "^[[:space:]]*[0-9]+ $function $work/run.sh$" "$work/output" ||
                fail "$entry $scenario: missing $function stack frame; output: $(< "$work/output")"
        done
        if grep -Eq 'secret-environment-value|secret-command-argument' "$work/output"; then
            fail "$entry $scenario: stack leaked a secret"
        fi
        printf 'PASS %s %s status=%s cleanup=%s\n' "$entry" "$scenario" "$status" "$(< "$work/cleanup")"
    done
done
printf '%s\n' 'Bash 调用栈自检通过'

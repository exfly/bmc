#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
printf '#!/bin/sh\nprintf "%%s\\n" "$@"\n' > "$work/bmc"
chmod +x "$work/bmc"
actual=$(BMC_BIN="$work/bmc" bash "$root/scripts/run.sh" --network=host image.tar echo 'a b' '')
expected=$(printf '%s\n' run --network=host image.tar echo 'a b' '')
[[ "$actual" == "$expected" ]]
printf '%s\n' 'run wrapper test passed'

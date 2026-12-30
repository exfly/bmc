#!/usr/bin/env bash

set -o errtrace
set -o errexit
set -o nounset
set -o pipefail
set -o xtrace
shopt -s extglob

if [[ $# -gt 1 ]]; then
    printf '用法：%s [rocky10|ubuntu2604]\n' "$0" >&2
    exit 1
fi
case "${1-rocky10}" in
    rocky10) config=lima-rocky-10.yaml ;;
    ubuntu2604) config=lima-ubuntu-26.04.yaml ;;
    *) printf '用法：%s [rocky10|ubuntu2604]\n' "$0" >&2; exit 1 ;;
esac

cd "$(dirname "$0")"

limactl start --param project="$PWD" "./$config"

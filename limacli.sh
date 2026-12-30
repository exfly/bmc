#!/usr/bin/env bash

set -o errtrace
set -o errexit
set -o nounset
set -o pipefail
set -o xtrace
shopt -s extglob

cd "$(dirname "$0")"

limactl start --param project="$PWD" ./lima-rocky-10.yaml

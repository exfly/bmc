#!/usr/bin/env bash
set -euo pipefail
exec "${BMC_BIN:-bmc}" run "$@"

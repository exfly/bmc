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

case "$config" in
    lima-rocky-10.yaml)
        variable=LIMA_ROCKY_IMAGE_BASE_URL
        base=${LIMA_ROCKY_IMAGE_BASE_URL-https://mirrors.aliyun.com/rockylinux}
        original='https://dl[.]rockylinux[.]org/pub/rocky' ;;
    lima-ubuntu-26.04.yaml)
        variable=LIMA_UBUNTU_IMAGE_BASE_URL
        base=${LIMA_UBUNTU_IMAGE_BASE_URL-https://mirrors.nju.edu.cn/ubuntu-cloud-images/releases}
        original='https://cloud-images[.]ubuntu[.]com/releases' ;;
esac
[[ "$base" =~ ^https://[a-zA-Z0-9][a-zA-Z0-9.:-]*(/[a-zA-Z0-9._~%+/-]*)?$ ]] || {
    printf '%s 必须是非空 HTTPS 基地址，不能包含查询、空白或代码字符\n' "$variable" >&2
    exit 1
}
base=${base%%+(/)}
args=()
# images.location 不支持 Param 模板；只把已限制字符的地址放进原生覆盖表达式。
if [[ "$base" != "${original//\[.\]/.}" ]]; then
    args=(--set ".images[].location |= sub(\"^$original/\"; \"$base/\")")
fi
limactl start --param project="$PWD" ${args[@]+"${args[@]}"} "./$config"

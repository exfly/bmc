#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
# 2026-12-30 检查 Docker 官方发布说明及 stable/<架构>/docker-29.10.2.tgz.sha256。
version=29.10.2
checksums=(
    6813af07af22b513006ef8c5a06ce9de8e19342274fdd300999ebd11ef5501d9
    99b00c61e432feedd1c723fb95c9d8b639e7d46948d527346764f467611d205f
)
grep -Fxq "version=$version" "$root/package.sh" || fail '打包版本与官方稳定版不一致'
for checksum in "${checksums[@]}"; do
    grep -Fq "checksum=$checksum ;;" "$root/package.sh" || fail '打包摘要与官方不一致'
done
! grep -Eq 'checksum:|docker_platform\.checksum|sha256sum -c|SHA256SUMS' "$root/install.yaml" || fail '安装阶段仍重复校验制品摘要'
for file in install.yaml ci.sh; do
    grep -Fq "docker-offline-$version-" "$root/$file" || fail "$file 离线包版本不一致"
done
grep -Fq "docker-$version.tgz" "$root/install.yaml" || fail '安装原始包版本不一致'
grep -Fq "docker/dockerd --version | grep -F '$version'" "$root/install.yaml" || fail '候选 daemon 版本不一致'
grep -Fq "{{.Server.Version}}\")\" = $version;" "$root/ci.sh" || fail 'CI 服务端版本不一致'
grep -Fq 'image="bmc-ansible-docker:$version-$arch"' "$root/package.sh" || fail '打包 runtime 镜像标签未使用固定版本'
grep -Fxq "image=\"bmc-ansible-docker:$version-\$1\"" "$root/ci.sh" || fail 'CI 网络验收镜像标签与打包版本不一致'
! grep -Eq '29\.9\.3' "$root/tests/ansible-docker-ci_test.sh" || fail 'CI mock 仍引用旧版网络验收镜像'
grep -Fq "Docker 固定为 $version" "$root/README.md" || fail '文档版本不一致'
! grep -Eq '29\.9\.3' "$root/"{package.sh,install.yaml,ci.sh,README.md} || fail '仍引用旧版本'
printf '%s\n' 'ansible-docker 版本与官方摘要一致性测试通过'

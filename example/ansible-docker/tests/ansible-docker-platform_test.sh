#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
mkdir -p "$work/tools"
cat > "$work/facts.yaml" <<'YAML'
- hosts: localhost
  connection: local
  gather_facts: false
  vars:
    source: "{{ lookup('file', playbook) | from_yaml | first }}"
    ansible_connection: ssh
    ansible_facts:
      system: Linux
      distribution: "{{ distribution }}"
      distribution_version: "{{ release }}"
      distribution_major_version: "{{ release.split('.')[0] }}"
      architecture: aarch64
      service_mgr: systemd
      selinux: {status: disabled}
  tasks:
    - ansible.builtin.set_fact:
        docker_platforms: "{{ source.vars.docker_platforms }}"
    - ansible.builtin.copy:
        content: "{{ source.pre_tasks | rejectattr('name', 'in', ['收集目标系统信息', '检查内核、磁盘、工具和现有安装冲突']) | list | to_nice_yaml }}"
        dest: "{{ fixture }}/selection.yaml"
      vars:
        ansible_connection: local
    - ansible.builtin.include_tasks: "{{ fixture }}/selection.yaml"
    - ansible.builtin.set_fact:
        docker_platform: "{{ docker_platforms[ansible_facts.architecture] }}"
    - ansible.builtin.copy:
        content: "{{ (source.tasks | selectattr('name', 'equalto', '上传完整离线归档') | first)['ansible.builtin.copy'].src }}"
        dest: "{{ fixture }}/bundle.raw"
      vars:
        ansible_connection: local
    - ansible.builtin.template:
        src: "{{ fixture }}/bundle.raw"
        dest: "{{ fixture }}/bundle.path"
      vars:
        ansible_connection: local
    - ansible.builtin.assert:
        that:
          - docker_arch == 'arm64'
          - "lookup('file', fixture ~ '/bundle.path').endswith(bundle_suffix)"
    - ansible.builtin.assert:
        that:
          - source.tasks | selectattr('name', 'equalto', '检查已有数据根目录') | list | length == 1
    - ansible.builtin.copy:
        content: "{{ source.tasks | selectattr('name', 'equalto', '检查已有数据根目录') | list | to_nice_yaml }}"
        dest: "{{ fixture }}/data-root.yaml"
      vars:
        ansible_connection: local
    - ansible.builtin.command: "cat {{ fixture }}/existing-config.json"
      register: docker_existing_config
      changed_when: false
      vars:
        ansible_connection: local
    - ansible.builtin.include_tasks: "{{ fixture }}/data-root.yaml"
    - ansible.builtin.copy:
        content: "{{ item['ansible.builtin.shell'] }}"
        dest: "{{ fixture }}/{{ scripts[item.name] }}.raw"
      loop: "{{ source.pre_tasks + source.tasks }}"
      vars:
        ansible_connection: local
        scripts:
          检查 Ubuntu 已安装的离线依赖: ubuntu
          按实时状态切换 Rocky SELinux: selinux
          检查全部摘要、公钥与静态二进制: checksums
      when: item.name in scripts
    - ansible.builtin.template:
        src: "{{ fixture }}/{{ item }}.raw"
        dest: "{{ fixture }}/{{ item }}.sh"
      loop: [ubuntu, selinux, checksums]
      vars:
        ansible_connection: local
    - ansible.builtin.assert:
        that:
          - "(source.tasks | selectattr('name', 'equalto', '显示本地依赖事务') | first)['ansible.builtin.debug'].var == 'docker_dependency_check.stdout_lines'"
          - "(source.tasks | selectattr('name', 'equalto', '在服务变更前检查本地依赖事务') | first).register == 'docker_dependency_check'"
          - "'policycoreutils-python-utils' not in source.vars.docker_dependency_roots"
          - "'restorecon' not in (source | to_json)"
          - "'semanage' not in (source | to_json)"
          - "(source.tasks | selectattr('name', 'equalto', '持久关闭 Rocky SELinux') | first)['ansible.builtin.lineinfile'].line == 'SELINUX=disabled'"
          - "(source.tasks | selectattr('name', 'equalto', '持久关闭 Rocky SELinux') | first).when == \"ansible_facts.distribution == 'Rocky'\""
          - "(source.tasks | selectattr('name', 'equalto', '按实时状态切换 Rocky SELinux') | first).when == \"ansible_facts.distribution == 'Rocky'\""
          - "(source.tasks | selectattr('name', 'equalto', '检查 Ubuntu 已安装的离线依赖') | first).when == \"ansible_facts.distribution == 'Ubuntu'\""
    - ansible.builtin.assert:
        that:
          - "item.when == \"ansible_facts.distribution == 'Rocky'\""
      loop: "{{ source.tasks | selectattr('name', 'in', ['使用独立 RPM 数据库检查随包签名', '导入已校验的 Rocky 10 公钥', '检查离线模块与目标内核匹配', '配置仅本地且检查签名的 DNF', '在服务变更前检查本地依赖事务', '离线安装网络工具与硬依赖']) }}"
YAML
facts() {
    local config='{"data-root":"/data/docker"}'
    printf '%s\n' "${4:-$config}" > "$work/existing-config.json"
    ANSIBLE_LOCAL_TEMP="$work/ansible-local" ansible-playbook -i localhost, "$work/facts.yaml" \
        -e "playbook=$root/example/ansible-docker/install.yaml" -e "fixture=$work" \
        -e "distribution=$1" -e "release=$2" -e "bundle_suffix=$3" \
        -e 'ansible_python_interpreter={{ ansible_playbook_python }}' > "$work/facts.log" 2>&1
}
facts Ubuntu 26.04 'docker-offline-29.9.3-arm64.tar.gz' || { cat "$work/facts.log"; fail 'Ubuntu facts 或发行版分支不正确'; }
cat > "$work/tools/dpkg-query" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$RECORD"
[[ "${!#}" != "${MISSING_PACKAGE:-}" ]] || exit 1
printf 'install ok installed\n'
SH
cat > "$work/tools/iptables" <<'SH'
#!/bin/bash
printf 'iptables v1.8.11 (%s)\n' "${BACKEND:-nf_tables}"
SH
cat > "$work/tools/modprobe" <<'SH'
#!/bin/bash
[[ "$1" == -n ]] || exit 90
[[ "$2" != "${MISSING_MODULE:-}" ]]
SH
for tool in nft ip mount; do printf '#!/bin/sh\nexit 0\n' > "$work/tools/$tool"; done
cat > "$work/tools/getenforce" <<'SH'
#!/bin/sh
printf '%s\n' "$SELINUX_STATE"
SH
cat > "$work/tools/setenforce" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$RECORD"
exit "${SETENFORCE_STATUS:-0}"
SH
chmod +x "$work/tools/"*
export PATH="$work/tools:$PATH" RECORD="$work/record"
: > "$RECORD"
bash "$work/ubuntu.sh" > "$work/ubuntu.log" 2>&1 || { cat "$work/ubuntu.log"; fail 'Ubuntu 完整依赖应通过'; }
for package in iptables nftables iproute2 kmod; do
    grep -Fq "$package" "$RECORD" || fail "没有检查 Ubuntu 软件包 $package"
    if MISSING_PACKAGE="$package" bash "$work/ubuntu.sh" > "$work/ubuntu.log" 2>&1; then fail "接受缺包 $package"; fi
    grep -Fq "$package" "$work/ubuntu.log" || { cat "$work/ubuntu.log"; fail '缺包没有明确错误'; }
done
if BACKEND=legacy bash "$work/ubuntu.sh" > "$work/ubuntu.log" 2>&1; then fail '接受 legacy iptables'; fi
for module in overlay br_netfilter nf_tables; do
    if MISSING_MODULE="$module" bash "$work/ubuntu.sh" > "$work/ubuntu.log" 2>&1; then fail "接受缺模块 $module"; fi
    grep -Fq "$module" "$work/ubuntu.log" || fail '缺模块没有明确错误'
done
! grep -Eq '\b(rpm|rpmkeys|dnf|apt|apt-get)\b' "$work/ubuntu.sh" || fail 'Ubuntu 执行了包安装或 RPM 命令'
for state in Enforcing Permissive Disabled; do
    : > "$RECORD"
    SELINUX_STATE="$state" bash "$work/selinux.sh" > "$work/selinux.log" 2>&1 || fail "SELinux $state 不应失败"
    if [[ "$state" == Enforcing ]]; then
        [[ $(< "$RECORD") == 0 ]] || fail 'Enforcing 未实时切换'
        grep -Fq Permissive "$work/selinux.log" || fail '缺少实时状态说明'
        grep -Fq '不重启' "$work/selinux.log" || fail '缺少无重启说明'
    else
        [[ ! -s "$RECORD" ]] || fail "$state 重复执行 setenforce"
    fi
done
if SELINUX_STATE=Enforcing SETENFORCE_STATUS=1 bash "$work/selinux.sh" > "$work/selinux.log" 2>&1; then fail '忽略 setenforce 失败'; fi
mkdir "$work/payload"
printf fixture-docker > "$work/payload/docker-29.9.3.tgz"
printf unit > "$work/payload/docker.service"
printf '{}' > "$work/payload/daemon.json"
mkdir -p "$work/payload/rpms" "$work/payload/repodata"
printf rpm > "$work/payload/rpms/iptables-nft-fixture.aarch64.rpm"
printf key > "$work/payload/RPM-GPG-KEY-Rocky-10"
printf kernel > "$work/payload/kernel-version"
printf packages > "$work/payload/packages.txt"
printf repository > "$work/payload/repodata/repomd.xml"
checksum=$(shasum -a 256 "$work/payload/docker-29.9.3.tgz"); checksum=${checksum%% *}
script=$(< "$work/checksums.sh")
printf '%s\n' "${script//1b27fd739378ef938401e81ce5afb73b7ad7432d4f598814a9ff5f826bb464d2/$checksum}" > "$work/checksums.sh"
! grep -Eq '\b(rpm|rpmkeys|dnf|apt|apt-get)\b' "$work/checksums.sh" || fail 'Ubuntu 校验调用了包管理器'
(cd "$work/payload"; shasum -a 256 docker-29.9.3.tgz docker.service daemon.json RPM-GPG-KEY-Rocky-10 kernel-version packages.txt rpms/*.rpm repodata/* > SHA256SUMS; bash "$work/checksums.sh") > "$work/checksums.log" 2>&1 || fail 'Ubuntu 含 RPM 的共用材料未通过校验'
printf corrupt >> "$work/payload/docker.service"
if (cd "$work/payload"; bash "$work/checksums.sh") > "$work/checksums.log" 2>&1; then fail 'Ubuntu 接受损坏材料'; fi
(cd "$work/payload"; shasum -a 256 docker-29.9.3.tgz docker.service daemon.json RPM-GPG-KEY-Rocky-10 kernel-version packages.txt rpms/*.rpm repodata/* > SHA256SUMS)
printf corrupt >> "$work/payload/rpms/iptables-nft-fixture.aarch64.rpm"
if (cd "$work/payload"; bash "$work/checksums.sh") > "$work/checksums.log" 2>&1; then fail 'Ubuntu 未检查共用包 RPM 摘要'; fi
printf corrupt >> "$work/payload/docker-29.9.3.tgz"
(cd "$work/payload"; shasum -a 256 docker-29.9.3.tgz docker.service daemon.json RPM-GPG-KEY-Rocky-10 kernel-version packages.txt rpms/*.rpm repodata/* > SHA256SUMS)
if (cd "$work/payload"; bash "$work/checksums.sh") > "$work/checksums.log" 2>&1; then fail 'Ubuntu 未检查 Docker 固定摘要'; fi
facts Rocky 10.3 'docker-offline-29.9.3-arm64.tar.gz' || { cat "$work/facts.log"; fail 'Rocky Disabled facts 应通过'; }
for config in '{}' '{"data-root":"/var/lib/docker"}' '{"data-root":"/custom/docker"}'; do
    if facts Ubuntu 26.04 docker-offline-29.9.3-arm64.tar.gz "$config"; then fail '接受改变已有 data-root'; fi
    grep -Fq '不迁移已有 Docker 数据根目录' "$work/facts.log" || fail '数据根目录错误说明不正确'
done
for pair in 'Ubuntu 26.10' 'Ubuntu 24.04' 'Rocky 9.7' 'Debian 13'; do
    read -r distribution release <<< "$pair"
    if facts "$distribution" "$release" unused; then fail "接受未支持系统 $pair"; fi
    grep -Fq '本示例仅支持' "$work/facts.log" || fail "系统拒绝原因不正确 $pair"
done
printf '%s\n' 'ansible-docker 系统分支测试通过'

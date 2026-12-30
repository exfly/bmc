#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/ansible-docker.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
mkdir -p "$work/tools" "$work/tasks"
cat > "$work/facts.yaml" <<'YAML'
- hosts: localhost
  connection: local
  gather_facts: false
  vars:
    source: "{{ lookup('file', playbook) | from_yaml | first }}"
    ubuntu_tasks: "{{ lookup('file', source_dir ~ '/tasks/ubuntu-dependencies.yaml') | from_yaml }}"
    rocky_tasks: "{{ lookup('file', source_dir ~ '/tasks/rocky-dependencies.yaml') | from_yaml }}"
    all_tasks: "{{ source.pre_tasks + source.tasks + ubuntu_tasks + rocky_tasks }}"
    imports: "{{ source.tasks | select('contains', 'ansible.builtin.import_tasks') | list }}"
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
    - ansible.builtin.assert:
        that:
          - "names.index(imports[1].name) == names.index(imports[0].name) + 1"
        fail_msg: Ubuntu 和 Rocky 导入必须相邻
      vars:
        names: "{{ source.tasks | map(attribute='name') | list }}"
    - ansible.builtin.set_fact:
        docker_platforms: "{{ source.vars.docker_platforms }}"
    - ansible.builtin.copy:
        content: "{{ source.pre_tasks | rejectattr('name', 'in', ['收集目标系统信息', '检查现有安装安全保护']) | list | to_nice_yaml }}"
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
      loop: "{{ all_tasks }}"
      vars:
        ansible_connection: local
        scripts:
          检查 Ubuntu 已安装的离线依赖: ubuntu
          按实时状态切换 Rocky SELinux: selinux
          检查公共 Docker 材料摘要: checksums
          检查 Rocky 前置工具和冲突包: rocky-check
          检查 Rocky 全部材料摘要和公钥: rocky-checksums
      when: item.name in scripts
    - ansible.builtin.template:
        src: "{{ fixture }}/{{ item }}.raw"
        dest: "{{ fixture }}/{{ item }}.sh"
      loop: [ubuntu, selinux, checksums, rocky-check, rocky-checksums]
      vars:
        ansible_connection: local
    - ansible.builtin.assert:
        that:
          - "(rocky_tasks | selectattr('name', 'equalto', '显示本地依赖事务') | first)['ansible.builtin.debug'].var == 'docker_dependency_check.stdout_lines'"
          - "(rocky_tasks | selectattr('name', 'equalto', '在服务变更前检查本地依赖事务') | first).register == 'docker_dependency_check'"
          - "'docker_dependency_roots' not in source.vars"
          - "'restorecon' not in ([source, ubuntu_tasks, rocky_tasks] | to_json)"
          - "'semanage' not in ([source, ubuntu_tasks, rocky_tasks] | to_json)"
          - "(rocky_tasks | selectattr('name', 'equalto', '持久关闭 Rocky SELinux') | first)['ansible.builtin.lineinfile'].line == 'SELINUX=disabled'"
          - "imports | length == 2"
          - "imports[0]['ansible.builtin.import_tasks'] == 'tasks/ubuntu-dependencies.yaml'"
          - "imports[1]['ansible.builtin.import_tasks'] == 'tasks/rocky-dependencies.yaml'"
          - "imports[0].when == \"ansible_facts.distribution == 'Ubuntu'\""
          - "imports[1].when == \"ansible_facts.distribution == 'Rocky'\""
          - "(ubuntu_tasks + rocky_tasks) | selectattr('when', 'defined') | list | length == 0"
          - "ubuntu_tasks | map(attribute='name') | list == ['检查 Ubuntu 已安装的离线依赖']"
          - "rocky_tasks | map(attribute='name') | list == ['检查 Rocky 前置工具和冲突包', '上传 Rocky 独立离线归档', '按 Rocky 归档内容隔离材料', '创建本次 Rocky 归档目录', '展开 Rocky 本地材料', '检查 Rocky 全部材料摘要和公钥', '使用独立 RPM 数据库检查随包签名', '导入已校验的 Rocky 10 公钥', '检查离线模块与目标内核匹配', '配置仅本地且检查签名的 DNF', '在服务变更前检查本地依赖事务', '显示本地依赖事务', '离线安装网络工具与硬依赖', '持久关闭 Rocky SELinux', '按实时状态切换 Rocky SELinux', '说明 Rocky SELinux 无重启变更']"
    - ansible.builtin.assert:
        that:
          - "ordered.index('检查已有数据根目录') < ordered.index(imports[0].name)"
          - "source.pre_tasks[-1].name == '检查现有安装安全保护'"
          - "ordered.index('创建本示例私有材料目录') < ordered.index(imports[0].name)"
          - "ordered.index(imports[1].name) == ordered.index(imports[0].name) + 1"
          - "ordered.index('检查材料准备工具和空间') < ordered.index('创建本示例私有材料目录')"
          - "ordered.index('检查已有数据根目录') < ordered.index('检查材料准备工具和空间')"
          - "ordered.index('上传完整离线归档') < ordered.index('检查公共 Docker 材料摘要')"
          - "ordered.index('检查公共 Docker 材料摘要') < ordered.index('验证候选二进制架构与 daemon 配置')"
          - "ordered.index('检查 iptables nft 后端及磁盘条件') < ordered.index('上传完整离线归档')"
          - "ordered.index('验证候选二进制架构与 daemon 配置') < ordered.index('创建默认 socket 系统组')"
          - "ordered.index(imports[1].name) < ordered.index('检查 iptables nft 后端及磁盘条件')"
          - "ordered.index('验证候选二进制架构与 daemon 配置') < ordered.index('在写入前记录本次获准管理的文件摘要')"
          - "'docker_payload' not in (rocky_tasks | to_json)"
          - "'rocky-payload-' in (rocky_tasks | selectattr('name', 'equalto', '按 Rocky 归档内容隔离材料') | first)['ansible.builtin.set_fact'].rocky_payload"
          - "ordered.index('记录本示例管理的文件摘要') < ordered.index('应用必要的服务变更')"
          - "ordered.index('应用必要的服务变更') < ordered.index('启用并启动 Docker')"
          - "ordered.index('启用并启动 Docker') < ordered.index('检查 Docker socket 和数据目录')"
      vars:
        ordered: "{{ source.tasks | map(attribute='name') | list }}"
    # 保留正式 import 和条件，只把危险任务替换为记录任务名。
    - ansible.builtin.copy:
        content: |
          {% for task in item.tasks %}
          - name: {{ task.name }}
            ansible.builtin.set_fact:
              dispatched: >-
                {{ '{{ dispatched + [' ~ (task.name | to_json(ensure_ascii=False)) ~ '] }}' }}
            failed_when: >-
              {{ (task.name | to_json(ensure_ascii=False)) ~ " == (fail_at | default(''))" }}
          {% endfor %}
        dest: "{{ fixture }}/{{ item.path }}"
      loop:
        - {path: tasks/ubuntu-dependencies.yaml, tasks: "{{ ubuntu_tasks }}"}
        - {path: tasks/rocky-dependencies.yaml, tasks: "{{ rocky_tasks }}"}
      vars:
        ansible_connection: local
    - ansible.builtin.copy:
        content: "{{ imports | to_nice_yaml }}"
        dest: "{{ fixture }}/dispatch.yaml"
      vars:
        ansible_connection: local
    - ansible.builtin.set_fact:
        dispatched: []
    - ansible.builtin.include_tasks: "{{ fixture }}/dispatch.yaml"
    - ansible.builtin.assert:
        that:
          - "dispatched == ((ubuntu_tasks if distribution == 'Ubuntu' else rocky_tasks) | map(attribute='name') | list)"
        fail_msg: "平台调度错误：{{ distribution }} 实际执行 {{ dispatched }}"
    - ansible.builtin.copy:
        content: |
          {% for task in source.pre_tasks + source.tasks %}
          {% if 'ansible.builtin.import_tasks' in task %}
          {{ [task] | to_nice_yaml }}
          {% else %}
          - name: {{ task.name }}
            ansible.builtin.set_fact:
              dispatched: >-
                {{ '{{ dispatched + [' ~ (task.name | to_json(ensure_ascii=False)) ~ '] }}' }}
            failed_when: >-
              {{ (task.name | to_json(ensure_ascii=False)) ~ ' == fail_at' }}
          {% endif %}
          {% endfor %}
        dest: "{{ fixture }}/flow.yaml"
      vars:
        ansible_connection: local
    - ansible.builtin.include_tasks: "{{ fixture }}/flow-case.yaml"
      loop: "{{ ['检查现有安装安全保护', '检查已有数据根目录', '检查 iptables nft 后端及磁盘条件', '检查公共 Docker 材料摘要', '验证候选二进制架构与 daemon 配置'] + (['检查 Rocky 前置工具和冲突包', '检查 Rocky 全部材料摘要和公钥'] if distribution == 'Rocky' else []) }}"
      loop_control:
        loop_var: fail_at
YAML
cat > "$work/flow-case.yaml" <<'YAML'
- ansible.builtin.set_fact:
    dispatched: []
    flow_failed: false
- block:
    - ansible.builtin.include_tasks: "{{ fixture }}/flow.yaml"
  rescue:
    - ansible.builtin.set_fact:
        flow_failed: true
- ansible.builtin.assert:
    that:
      - flow_failed
      - "'创建默认 socket 系统组' not in dispatched"
      - "'在写入前记录本次获准管理的文件摘要' not in dispatched"
      - "'安装静态二进制，比较内容而非 creates' not in dispatched"
      - "'应用必要的服务变更' not in dispatched"
- ansible.builtin.assert:
    that:
      - "'离线安装网络工具与硬依赖' not in dispatched"
      - "'持久关闭 Rocky SELinux' not in dispatched"
  when: fail_at in ['检查现有安装安全保护', '检查已有数据根目录', '检查 Rocky 前置工具和冲突包', '检查 Rocky 全部材料摘要和公钥']
- ansible.builtin.assert:
    that:
      - "'离线安装网络工具与硬依赖' in dispatched"
      - "'持久关闭 Rocky SELinux' in dispatched"
  when: distribution == 'Rocky' and fail_at in ['检查 iptables nft 后端及磁盘条件', '检查公共 Docker 材料摘要', '验证候选二进制架构与 daemon 配置']
YAML
facts() {
    local config='{"data-root":"/data/docker"}'
    printf '%s\n' "${4:-$config}" > "$work/existing-config.json"
    ANSIBLE_LOCAL_TEMP="$work/ansible-local" ansible-playbook -i localhost, "$work/facts.yaml" \
        -e "playbook=$root/example/ansible-docker/install.yaml" -e "source_dir=$root/example/ansible-docker" -e "fixture=$work" \
        -e "distribution=$1" -e "release=$2" -e "bundle_suffix=$3" \
        -e 'ansible_python_interpreter={{ ansible_playbook_python }}' > "$work/facts.log" 2>&1
}
facts Ubuntu 26.04 'docker-offline-29.10.2-arm64.tar.gz' || { cat "$work/facts.log"; fail 'Ubuntu facts 或发行版分支不正确'; }
cat > "$work/tools/dpkg-query" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$RECORD"
[[ "${!#}" != "${MISSING_PACKAGE:-}" ]] || exit 1
if [[ "$*" == *'db:Status-Status'* ]]; then
    printf '%s\n' "${UBUNTU_PACKAGES:-installed harmless}"
else
    printf 'install ok installed\n'
fi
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
for package in docker-ce moby-engine containerd.io; do
    if UBUNTU_PACKAGES="installed $package" bash "$work/ubuntu.sh" > "$work/ubuntu.log" 2>&1; then fail "接受 Ubuntu 冲突包 $package"; fi
    grep -Fq "已有 Docker/containerd 系统包" "$work/ubuntu.log" || fail "缺少冲突错误说明"
    UBUNTU_PACKAGES="config-files $package" bash "$work/ubuntu.sh" > "$work/ubuntu.log" 2>&1 || fail "残留配置不应冲突"
done
BACKEND=legacy bash "$work/ubuntu.sh" > "$work/ubuntu.log" 2>&1 || fail '原生 nftables 不应依赖 iptables 后端'
for module in overlay br_netfilter nf_tables nf_conntrack nf_nat nft_chain_nat nft_masq veth bridge; do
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
printf fixture-docker > "$work/payload/docker-29.10.2.tgz"
printf unit > "$work/payload/docker.service"
printf '{}' > "$work/payload/daemon.json"
mkdir -p "$work/rocky-payload/rpms" "$work/rocky-payload/repodata"
printf rpm > "$work/rocky-payload/rpms/iptables-nft-fixture.aarch64.rpm"
printf key > "$work/rocky-payload/RPM-GPG-KEY-Rocky-10"
printf kernel > "$work/rocky-payload/kernel-version"
printf packages > "$work/rocky-payload/packages.txt"
printf repository > "$work/rocky-payload/repodata/repomd.xml"
checksum=$(shasum -a 256 "$work/payload/docker-29.10.2.tgz"); checksum=${checksum%% *}
script=$(< "$work/checksums.sh")
printf '%s\n' "${script//99b00c61e432feedd1c723fb95c9d8b639e7d46948d527346764f467611d205f/$checksum}" > "$work/checksums.sh"
! grep -Eq '\b(rpm|rpmkeys|dnf|apt|apt-get)\b' "$work/checksums.sh" || fail 'Ubuntu 校验调用了包管理器'
(cd "$work/payload"; shasum -a 256 docker-29.10.2.tgz docker.service daemon.json > SHA256SUMS; bash "$work/checksums.sh") > "$work/checksums.log" 2>&1 || fail 'Ubuntu 无 Rocky 材料时未通过校验'
printf corrupt >> "$work/payload/docker.service"
if (cd "$work/payload"; bash "$work/checksums.sh") > "$work/checksums.log" 2>&1; then fail 'Ubuntu 接受损坏材料'; fi
(cd "$work/payload"; shasum -a 256 docker-29.10.2.tgz docker.service daemon.json > SHA256SUMS)

printf corrupt >> "$work/payload/docker-29.10.2.tgz"
(cd "$work/payload"; shasum -a 256 docker-29.10.2.tgz docker.service daemon.json > SHA256SUMS)
if (cd "$work/payload"; bash "$work/checksums.sh") > "$work/checksums.log" 2>&1; then fail 'Ubuntu 未检查 Docker 固定摘要'; fi
facts Rocky 10.3 'docker-offline-29.10.2-arm64.tar.gz' || { cat "$work/facts.log"; fail 'Rocky Disabled facts 应通过'; }
key_hash=$(shasum -a 256 "$work/rocky-payload/RPM-GPG-KEY-Rocky-10"); key_hash=${key_hash%% *}
script=$(< "$work/rocky-checksums.sh")
printf '%s\n' "${script//7f517e9ca329b042228e9a35e74e1b260513ed9c786d5ebcc459e623855f2831/$key_hash}" > "$work/rocky-checksums.sh"
for package in nftables kernel-modules-extra; do printf rpm > "$work/rocky-payload/rpms/$package-fixture.aarch64.rpm"; done
rocky_sums() { (cd "$work/rocky-payload"; shasum -a 256 RPM-GPG-KEY-Rocky-10 kernel-version packages.txt rpms/*.rpm repodata/* > SHA256SUMS); }
rocky_check() { (cd "$work/rocky-payload"; bash "$work/rocky-checksums.sh") > "$work/rocky-checksums.log" 2>&1; }
rocky_sums
rocky_check || fail '完整 Rocky 材料应通过'
for member in RPM-GPG-KEY-Rocky-10 kernel-version packages.txt repodata/repomd.xml rpms/nftables-fixture.aarch64.rpm; do
    cp "$work/rocky-payload/$member" "$work/saved-material"
    printf corrupt >> "$work/rocky-payload/$member"
    if rocky_check; then fail "Rocky 忽略材料损坏 $member"; fi
    cp "$work/saved-material" "$work/rocky-payload/$member"
done
for package in iptables-nft nftables kernel-modules-extra; do
    mv "$work/rocky-payload/rpms/$package-fixture.aarch64.rpm" "$work/saved-rpm"
    rocky_sums
    if rocky_check; then fail "Rocky 忽略必需 RPM 缺失 $package"; fi
    grep -Fq "缺少 $package" "$work/rocky-checksums.log" || fail '缺 RPM 错误不明确'
    mv "$work/saved-rpm" "$work/rocky-payload/rpms/$package-fixture.aarch64.rpm"
done
printf wrong-key > "$work/rocky-payload/RPM-GPG-KEY-Rocky-10"
rocky_sums
if rocky_check; then fail 'Rocky 忽略固定公钥摘要'; fi
for config in '{}' '{"data-root":"/var/lib/docker"}' '{"data-root":"/custom/docker"}'; do
    if facts Ubuntu 26.04 docker-offline-29.10.2-arm64.tar.gz "$config"; then fail '接受改变已有 data-root'; fi
    grep -Fq '不迁移已有 Docker 数据根目录' "$work/facts.log" || fail '数据根目录错误说明不正确'
done
for pair in 'Ubuntu 26.10' 'Ubuntu 24.04' 'Rocky 9.7' 'Debian 13'; do
    read -r distribution release <<< "$pair"
    if facts "$distribution" "$release" unused; then fail "接受未支持系统 $pair"; fi
    grep -Fq '本示例仅支持' "$work/facts.log" || fail "系统拒绝原因不正确 $pair"
done
printf '%s\n' 'ansible-docker 系统分支测试通过'

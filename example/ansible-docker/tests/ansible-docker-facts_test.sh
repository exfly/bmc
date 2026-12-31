#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/ansible-docker-facts.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
cat > "$work/facts.yaml" <<'YAML'
- hosts: localhost
  connection: local
  gather_facts: false
  vars:
    source: "{{ lookup('file', playbook) | from_yaml | first }}"
    setup_task: "{{ source.pre_tasks | selectattr('name', 'equalto', '收集目标系统信息') | first }}"
    required_facts: [architecture, distribution, distribution_version, distribution_major_version, system, service_mgr]
  tasks:
    - ansible.builtin.assert:
        that:
          - setup_task['ansible.builtin.setup'].gather_subset == ['!all', '!min', 'platform', 'distribution', 'service_mgr']
    - ansible.builtin.copy:
        content: "{{ [setup_task] | to_nice_yaml }}"
        dest: "{{ fixture }}/setup.yaml"
    - ansible.builtin.include_tasks: "{{ fixture }}/setup.yaml"
    - ansible.builtin.assert:
        that:
          - required_facts | difference(ansible_facts.keys()) | length == 0
          - "'interfaces' not in ansible_facts"
          - "'devices' not in ansible_facts"
          - "'processor' not in ansible_facts"
          - "'mounts' not in ansible_facts"
    - ansible.builtin.copy:
        content: "{{ source.pre_tasks | selectattr('name', 'equalto', '限定已验证的目标系统') | list | to_nice_yaml }}"
        dest: "{{ fixture }}/selection.yaml"
    - ansible.builtin.include_tasks: "{{ fixture }}/missing.yaml"
      loop: "{{ required_facts }}"
      loop_control:
        loop_var: missing_fact
YAML
cat > "$work/missing.yaml" <<'YAML'
- ansible.builtin.set_fact:
    selection_failed: false
- block:
    - ansible.builtin.include_tasks: "{{ fixture }}/selection.yaml"
      vars:
        docker_platforms: "{{ source.vars.docker_platforms }}"
        ansible_facts: "{{ supported | dict2items | rejectattr('key', 'equalto', missing_fact) | items2dict }}"
        supported:
          architecture: x86_64
          distribution: "{{ 'Ubuntu' if missing_fact == 'distribution_version' else 'Rocky' }}"
          distribution_version: '26.04'
          distribution_major_version: '10'
          system: Linux
          service_mgr: systemd
  rescue:
    - ansible.builtin.set_fact:
        selection_failed: true
- ansible.builtin.assert:
    that: selection_failed
    fail_msg: "缺少 {{ missing_fact }} 时接受了目标系统"
YAML
ANSIBLE_LOCAL_TEMP="$work/local" ansible-playbook -i localhost, "$work/facts.yaml" \
    -e "playbook=$root/example/ansible-docker/install.yaml" -e "fixture=$work" \
    -e 'ansible_python_interpreter={{ ansible_playbook_python }}'
ansible-playbook -i localhost, --syntax-check "$root/example/ansible-docker/install.yaml"
printf '%s\n' 'ansible-docker 最小事实测试通过'

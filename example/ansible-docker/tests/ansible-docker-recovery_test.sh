#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd -P)
work=$(mktemp -d "${TMPDIR:-/tmp}/ansible-docker.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
command -v ansible-playbook >/dev/null || fail '需要 ansible-playbook'
command -v sha256sum >/dev/null || fail '需要 sha256sum'
mkdir -p "$work/tools" "$work/installed" "$work/units" "$work/vendor-units" "$work/legacy-units" "$work/stage" "$work/payload/docker"
printf memory > "$work/controllers"
for tool in rpmkeys dnf getenforce setenforce modprobe ip mount rpm; do
    printf '#!/bin/sh\nexit 0\n' > "$work/tools/$tool"
done
cat > "$work/tools/systemctl" <<'SH'
#!/bin/sh
fragment=
if [ "$2" = docker.service ]; then
    for unit in "$FIXTURE/units/docker.service" "$FIXTURE/vendor-units/docker.service" "$FIXTURE/legacy-units/docker.service"; do
        if [ -f "$unit" ]; then fragment=$unit; break; fi
    done
    if [ -f "$FIXTURE/fragment" ]; then fragment=$(cat "$FIXTURE/fragment"); fi
fi
if [ "$4" = FragmentPath ]; then
    printf '%s\n' "$fragment"
elif [ -n "$fragment" ]; then
    printf 'loaded\n'
else
    printf 'not-found\n'
fi
SH
cat > "$work/tools/rpm" <<'SH'
#!/bin/sh
if [ -f "$FIXTURE/packages" ]; then cat "$FIXTURE/packages"; fi
SH
printf '#!/bin/sh\nprintf "Filesystem 1024-blocks Used Available Capacity Mounted\\nfixture 9999999 0 9999999 0 /\\n"\n' > "$work/tools/df"
ln -s "$(command -v sha256sum)" "$work/tools/sha256sum"
chmod +x "$work/tools/"*
# 渲染正式任务中的 shell，只把系统路径改到临时目录；不运行服务或安装依赖。
cat > "$work/render.yaml" <<'YAML'
- hosts: localhost
  connection: local
  gather_facts: false
  vars:
    source: "{{ lookup('file', playbook) | from_yaml | first }}"
    ubuntu_tasks: "{{ lookup('file', (playbook | dirname) ~ '/tasks/ubuntu-dependencies.yaml') | from_yaml }}"
    rocky_tasks: "{{ lookup('file', (playbook | dirname) ~ '/tasks/rocky-dependencies.yaml') | from_yaml }}"
    docker_binaries: [containerd, docker]
    docker_stage: "{{ fixture }}/stage"
    docker_payload: "{{ fixture }}/payload"
    docker_dependency_roots: [iptables-nft, nftables, iproute, kmod]
    ansible_facts:
      distribution: "{{ distribution | default('Rocky') }}"
    docker_kernel: {stdout_lines: []}
    scripts:
      检查离线模块与目标内核匹配: kernel
      在服务变更前检查本地依赖事务: dependencies
      检查现有安装安全保护: check
      检查 Rocky 前置工具和冲突包: rocky-check
      检查 Ubuntu 已安装的离线依赖: ubuntu-check
      检查材料准备工具和空间: bootstrap
      检查 iptables nft 后端及磁盘条件: runtime
      在写入前记录本次获准管理的文件摘要: prepare
      记录本示例管理的文件摘要: commit
  tasks:
    - name: 渲染待测 shell
      ansible.builtin.copy:
        content: "{{ item['ansible.builtin.shell'] | replace('/usr/local/bin/', fixture ~ '/installed/') | replace('/etc/systemd/system/', fixture ~ '/units/') | replace('/usr/lib/systemd/system/', fixture ~ '/vendor-units/') | replace('/lib/systemd/system/', fixture ~ '/legacy-units/') | replace('/sys/fs/cgroup/cgroup.controllers', fixture ~ '/controllers') | replace('/data/docker', fixture ~ '/data') | replace('/var/lib/docker', fixture ~ '/old-data') }}"
        dest: "{{ fixture }}/{{ scripts[item.name] }}.raw"
      loop: "{{ source.pre_tasks + source.tasks + rocky_tasks + ubuntu_tasks }}"
      loop_control:
        label: "{{ item.name }}"
      when: item.name in scripts
    - name: 展开正式任务的 Jinja 变量
      ansible.builtin.template:
        src: "{{ fixture }}/{{ scripts[item.name] }}.raw"
        dest: "{{ fixture }}/{{ scripts[item.name] }}.sh"
      loop: "{{ source.pre_tasks + source.tasks + rocky_tasks + ubuntu_tasks }}"
      loop_control:
        label: "{{ item.name }}"
      when: item.name in scripts
YAML
ANSIBLE_LOCAL_TEMP="$work/ansible-local" ansible-playbook -i localhost, "$work/render.yaml" \
    -e "playbook=$root/example/ansible-docker/install.yaml" -e "fixture=$work" \
    -e 'ansible_python_interpreter={{ ansible_playbook_python }}' > "$work/render.log" 2>&1 || {
    cat "$work/render.log"; fail '渲染正式安装任务失败'
}
run_shell() { (cd "$1"; FIXTURE="$work" PATH="$work/tools:$work/installed:/usr/bin:/bin" /bin/bash "$work/$2.sh"); }
platform_check=rocky-check
check() { { run_shell "$work/stage" check && run_shell "$work/stage" "$platform_check"; } > "$work/check.log" 2>&1; }
prepare() { if [[ -f "$work/prepare.sh" ]]; then run_shell "$work/stage" prepare; fi; }
reject() {
    if check; then fail "应当拒绝 $1"; fi
    printf 'PASS: 拒绝%s\n' "$1"
}
accept() {
    if ! check; then cat "$work/check.log"; fail "$1"; fi
    printf 'PASS: %s\n' "$1"
}
release() {
    printf '%s-containerd' "$1" > "$work/payload/docker/containerd"
    printf '%s-docker' "$1" > "$work/payload/docker/docker"
    printf '%s-unit' "$1" > "$work/payload/docker.service"
}
install_all() {
    cp "$work/payload/docker/"* "$work/installed/"
    chmod +x "$work/installed/"*
    cp "$work/payload/docker.service" "$work/units/docker.service"
}
conflicts() {
    local directory package
    for directory in vendor-units legacy-units; do
        printf external > "$work/$directory/docker.service"
        reject "$1存在 $directory/docker.service"
        [[ $(< "$work/$directory/docker.service") == external ]] || fail '外部 vendor unit 被改写'
        rm "$work/$directory/docker.service"
    done
    printf '/run/systemd/system/docker.service\n' > "$work/fragment"
    reject "$1存在非受管理路径的 docker.service"
    rm "$work/fragment"
    for package in docker-ce moby-engine containerd.io; do
        printf '%s\n' "$package" > "$work/packages"
        reject "$1存在系统包 $package"
        printf 'unrelated-package-%s\n' {1..10000} >> "$work/packages"
        reject "$1冲突包 $package 在大量包列表开头"
        grep -Fq '已有 Docker/containerd 系统包' "$work/check.log" || fail '未报告系统包冲突'
    done
    rm "$work/packages"
}
release v1
for tool in rpm rpmkeys dnf getenforce setenforce modprobe; do
    mv "$work/tools/$tool" "$work/$tool.saved"
    reject "Rocky 缺少前置工具 $tool"
    grep -Fq "缺少工具：$tool" "$work/check.log" || fail "缺少 $tool 时错误说明不正确"
    mv "$work/$tool.saved" "$work/tools/$tool"
done
accept '首次安装前检查通过'
mv "$work/tools/ip" "$work/tools/ip.saved"
accept '平台安装前允许缺少 ip'
if run_shell "$work/stage" runtime > "$work/check.log" 2>&1; then fail '公共运行检查应拒绝缺少 ip'; fi
grep -Fq '缺少工具：ip' "$work/check.log" || fail '工具缺失没有明确错误'
mv "$work/tools/ip.saved" "$work/tools/ip"
for directory in data old-data; do
    mkdir "$work/$directory"
    printf untouched > "$work/$directory/sentinel"
    reject "归属不明的非空 $directory 数据目录"
    grep -Fq '归属不明的非空 Docker 数据目录' "$work/check.log" || fail '未知数据目录没有明确错误'
    [[ $(< "$work/$directory/sentinel") == untouched ]] || fail '已有 Docker 数据被修改'
    rm "$work/$directory/sentinel"
    accept "空的 $directory 数据目录允许安装"
done
conflicts '首次安装前'
printf external > "$work/installed/docker"
reject '不可执行的外部同名文件'
[[ $(< "$work/installed/docker") == external ]] || fail '外部文件被改写'
rm "$work/installed/docker"
ln -s "$work/missing" "$work/installed/docker"
reject '外部悬空符号链接'
rm "$work/installed/docker"
printf external > "$work/units/docker.service"
reject '首次安装前的外部 unit'
rm "$work/units/docker.service"
prepare
cp "$work/payload/docker/containerd" "$work/installed/containerd"
chmod +x "$work/installed/containerd"
accept '首次复制一个二进制后中断可恢复'
conflicts '首次安装中断后'
install_all
accept '首次写完但尚未提交清单可恢复'
conflicts '首次 unit 已写入但尚未提交时'
run_shell "$work/stage" commit
accept '已完成安装可重跑'
conflicts '已完成安装后'
release v2
prepare
cp "$work/payload/docker/containerd" "$work/installed/containerd"
accept '更新中断时接受新旧摘要混合'
release v3
prepare
cp "$work/payload/docker/docker" "$work/installed/docker"
accept '换包后再次中断仍接受先前获准摘要'
prepare
accept '重复记录不会丢失中断恢复信息'
printf external > "$work/installed/docker"
reject '更新中断后的外部修改'
cp "$work/payload/docker/docker" "$work/installed/docker"
chmod +x "$work/installed/docker"
printf external > "$work/units/docker.service"
reject '更新中断后的外部 unit'
install_all
accept '更新写完但尚未提交清单可恢复'
run_shell "$work/stage" commit
accept '提交更新后的清单可重跑'
printf v1-docker > "$work/installed/docker"
reject '提交后不再接受旧版本摘要'
cp "$work/payload/docker/docker" "$work/installed/docker"
rm "$work/installed/containerd"
reject '已提交文件丢失'
# 仅检查命令，不安装 RPM；模块缺失时必须先比较目标内核。
printf '#!/bin/sh\nexit "${MODULE_STATUS:-0}"\n' > "$work/tools/modprobe"
printf '#!/bin/sh\nprintf "%%s\\n" "${TARGET_KERNEL:-6.12.0-fixture.aarch64}"\n' > "$work/tools/uname"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" > "$FIXTURE/dnf-command"\nprintf "%%s\\n" "${TRANSACTION:-Nothing to do.}"\nexit "${DNF_STATUS:-0}"\n' > "$work/tools/dnf"
chmod +x "$work/tools/"{modprobe,uname,dnf}
printf '6.12.0-fixture.aarch64\n' > "$work/payload/kernel-version"
[[ -f "$work/kernel.sh" ]] || fail '缺少安装前内核匹配检查'
run_shell "$work/payload" kernel > "$work/kernel.log" 2>&1 || fail '已有模块应当不要求匹配仓库内核'
MODULE_STATUS=1 run_shell "$work/payload" kernel > "$work/kernel.log" 2>&1 || fail '相同内核应当允许离线模块'
grep -Fxq 'kernel-modules-extra-6.12.0-fixture.aarch64' "$work/kernel.log" || fail '没有选择匹配内核的模块根包'
if MODULE_STATUS=1 TARGET_KERNEL=6.12.0-other.aarch64 run_shell "$work/payload" kernel > "$work/kernel.log" 2>&1; then fail '内核不匹配仍然继续'; fi
grep -q '内核.*不匹配' "$work/kernel.log" || fail '没有明确报告内核不匹配'
TARGET_KERNEL=6.12.0-other.aarch64 run_shell "$work/payload" kernel > /dev/null || fail '已有模块无需安装内核包'
run_shell "$work/payload" dependencies
grep -Fq 'install iptables-nft nftables iproute kmod' "$work/dnf-command" || fail '本地事务没有只请求明确根包'
! grep -Fq '.rpm' "$work/dnf-command" || fail '本地事务强制安装了基础库 RPM'
for transaction in $'Removing:\n old-package aarch64 1 offline 1M' $'Downgrading:\n base-package aarch64 1 offline 1M' $'Installing:\n kernel-core aarch64 9 offline 1M' $'Upgrading:\n kernel-modules-extra aarch64 9 offline 1M' $'Installing:\n new-package aarch64 1 offline 1M\n     replacing old-package.aarch64 1'; do
    if TRANSACTION="$transaction" run_shell "$work/payload" dependencies > "$work/dependencies.log" 2>&1; then fail "接受危险包事务 $transaction"; fi
    grep -Fq '拒绝' "$work/dependencies.log" || fail '没有说明拒绝危险包事务'
done
if DNF_STATUS=1 run_shell "$work/payload" dependencies > "$work/dependencies.log" 2>&1; then fail '忽略 DNF 事务错误'; fi
TRANSACTION=$'Installing:\n kernel-modules aarch64 6.12.0-264.16.1.el10_3 offline 1M\n kernel-modules-extra aarch64 6.12.0-264.16.1.el10_3 offline 1M' TARGET_KERNEL=6.12.0-264.16.1.el10_3.aarch64 run_shell "$work/payload" dependencies > "$work/dependencies.log" 2>&1 || fail '当前内核的 modules 和 extra 应允许一起安装'
for package in kernel-modules kernel-modules-extra; do
    TRANSACTION=$(printf 'Installing:\n %s aarch64 6.12.0-fixture offline 1M\n' "$package") run_shell "$work/payload" dependencies > "$work/dependencies.log" 2>&1 || fail "匹配内核的 $package 安装应允许"
    for transaction in "$(printf 'Installing:\n %s aarch64 6.12.0-other offline 1M\n' "$package")" "$(printf 'Installing:\n %s x86_64 6.12.0-fixture offline 1M\n' "$package")" "$(printf 'Upgrading:\n %s aarch64 6.12.0-fixture offline 1M\n' "$package")"; do
        if TRANSACTION="$transaction" run_shell "$work/payload" dependencies > "$work/dependencies.log" 2>&1; then fail "接受错误版本、架构或升级事务 $transaction"; fi
        grep -Fq '拒绝' "$work/dependencies.log" || fail '没有说明拒绝模块事务'
    done
done
for package in kernel kernel-core kernel-modules-core; do
    for action in Installing Upgrading Removing Downgrading; do
        transaction=$(printf '%s:\n %s aarch64 6.12.0-fixture offline 1M\n' "$action" "$package")
        if TRANSACTION="$transaction" run_shell "$work/payload" dependencies > "$work/dependencies.log" 2>&1; then fail "接受核心包事务 $transaction"; fi
        grep -Fq '拒绝' "$work/dependencies.log" || fail '没有说明拒绝核心包事务'
    done
done
install_all
platform_check=ubuntu-check
for tool in iptables nft; do printf '#!/bin/sh\nprintf "nf_tables\\n"\n' > "$work/tools/$tool"; done
cat > "$work/tools/dpkg-query" <<'SH'
#!/bin/bash
printf 'install ok installed %s\n' iptables nftables iproute2 kmod
if [ -f "$FIXTURE/packages" ]; then
    while IFS= read -r package || [[ -n "$package" ]]; do
        printf 'install ok %s %s\n' "${PACKAGE_STATE:-installed}" "$package"
    done < "$FIXTURE/packages"
fi
SH
for tool in rpm rpmkeys dnf getenforce setenforce; do
    printf '#!/bin/sh\nprintf "Ubuntu 禁止执行发行版专属命令\\n" >&2\nexit 99\n' > "$work/tools/$tool"
done
chmod +x "$work/tools/"*
ANSIBLE_LOCAL_TEMP="$work/ansible-local" ansible-playbook -i localhost, "$work/render.yaml" \
    -e "playbook=$root/example/ansible-docker/install.yaml" -e "fixture=$work" -e distribution=Ubuntu \
    -e 'ansible_python_interpreter={{ ansible_playbook_python }}' > "$work/render.log" 2>&1 || {
    cat "$work/render.log"; fail '渲染 Ubuntu 冲突任务失败'
}
accept 'Ubuntu 共用受管理文件检查通过且不运行 RPM 或 SELinux 命令'
conflicts 'Ubuntu 已完成安装后'
printf docker-ce > "$work/packages"
PACKAGE_STATE=config-files accept 'Ubuntu 忽略已卸载包的残留配置状态'
rm "$work/packages"
printf '%s\n' 'ansible-docker 中断恢复测试通过'

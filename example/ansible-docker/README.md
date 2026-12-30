# Docker 静态包离线安装

bmc 运行 Ansible runtime，再经 SSH 安装 Docker。支持 Rocky Linux 10 和 Ubuntu 26.04，架构为 x86_64/aarch64，服务管理器为 systemd。

Docker 固定为 29.9.3，不代表最新版本。只安装 `docker.service`，由 dockerd 启动 containerd，使用默认 Unix socket。不会创建 `containerd.service` 或 `docker.socket`，也不会把 SSH 用户加入 docker 组。

## 联网准备

在项目根目录执行：

```bash
bash example/ansible-docker/package.sh
```

脚本只接受零参数，也可以从其他目录调用。宿主需要可用的 Docker daemon、Buildx、curl、shasum、tar、od 和 macOS 的 plutil。按当前架构准备材料：`x86_64/amd64` 对应 `amd64`，`aarch64/arm64` 对应 `arm64`。不需要 Lima、VM 或手工准备 bmc、RPM、runtime。

执行顺序为构建 bmc、下载 Rocky RPM、构建并保存 Ansible runtime、下载并打包 Docker。bmc、runtime 和 Docker 原始包都只准备一次，两种系统共用。bmc 使用 `scripts/build.sh` 的 Bake target，输出写入临时目录，不改变共享构建默认路径。runtime 只向 Docker 发送示例 Dockerfile，不把离线归档放入构建上下文。

产物位于 `example/ansible-docker/artifacts/${arch}/`：

```text
bmc-${arch}
ansible-runtime-${arch}.tar
docker-offline-29.9.3-${arch}.tar.gz
rocky-deps/
  RPM-GPG-KEY-Rocky-10
  kernel-version
  packages.txt
  repodata/
  rpms/
```

每个架构只生成一份 `docker-offline-29.9.3-${arch}.tar.gz`，Rocky 和 Ubuntu 共用。包内包含 Docker 原始静态包、unit、daemon 配置、Rocky RPM、公钥、`packages.txt`、`repodata/`、`kernel-version` 及 `SHA256SUMS`，不再生成包内或 `rocky-deps/` 下的 `metadata` 文件。Ubuntu 也会传输和解压这些 RPM，但不会执行 RPM/DNF 安装；不包含 DEB。bmc、Ansible runtime 和 `rocky-deps/` 仍独立发布。

新包须与当前 playbook 配套使用；旧 installer 会因缺少 metadata 而拒绝新包。脚本不再生成或选择 Ubuntu 专属归档，也不会自动删除已有的历史归档。

每次用干净的 `rockylinux:10.3` Docker 容器，按容器内 `rocky-release` 的版本选择阿里 Rocky HTTPS 源目录，保持 GPG 和 TLS 校验。`dnf download --resolve --alldeps` 下载根包及完整硬依赖，禁用弱依赖；同时生成本地仓库元数据，记录软件包清单和内核模块版本，并检查 RPM 架构。不读取目标 VM 的已装包状态，不混用旧 RPM。不再准备仅用于 SELinux 标签的 `policycoreutils-python-utils`。

package 可以联网，但不连接或重启 VM、不安装目标软件、不接触 SSH 私钥。全部构建和校验成功后才替换产物；准备失败保留旧材料，发布途中失败会尝试还原。拒绝产物符号链接和文件类型冲突。不要同时运行多个 package 或 CI。

## 目标依赖与内核

两系统都需要 Python 3、SSH、免密 sudo、cgroup v2，以及 tar、sha256sum、ip、mount、modprobe 等系统工具。Rocky 还需要 python3-dnf、RPM/DNF 工具和 SELinux 状态工具；不再要求 semanage 或 restorecon。

Rocky 安装只请求 iptables-nft、nftables、iproute、kmod，必要时加入与目标内核匹配的模块包。DNF 根据已安装包和本地材料求解依赖，不把所有基础库 RPM 路径当作显式安装项。禁用插件、远程仓库和弱依赖，启用 `gpgcheck` 与 `localpkg_gpgcheck`，不使用 `--nodeps`。服务变更前先检查并显示依赖事务。若事务会删除或降级软件包，或安装、升级运行内核，就停止安装。

容器里的 `uname -r` 是 Docker 宿主内核，不能用来选择目标模块。CI 通过可信的 `limactl shell lima-rocky-10 uname -r` 读取目标运行内核，用环境变量 `ROCKY_KERNEL_VERSION` 传给 package；两个脚本仍只接受零参数。package 校验版本格式及架构，优先用 DNF 下载精确版本。仓库元数据不再提供该版本时，从 Rocky 官方对应版本目录下载同版本的 `kernel-modules` 和 `kernel-modules-extra`，检查包版本并继续检查签名，不改用最新版。独立手动打包未设置该变量时，仍默认选择仓库最新版。选定版本写入 `rocky-deps/kernel-version`。

安装前检查 overlay、br_netfilter 和 nf_tables：已有模块时不安装内核包；缺少模块时，离线模块版本必须与目标运行内核完全相同。不匹配会停止，不自动升级内核、切换内核或重建 VM。官方直链回退依赖目标已安装同版本的 core 包。当前安装事务检查只允许新增 `kernel-modules-extra`；还缺 `kernel-modules` 的目标会在事务检查时停止。

Ubuntu 26.04 使用目标上已安装的 `iptables`、`nftables`、`iproute2`、`kmod`。安装前逐个检查包状态、对应命令、iptables 的 nf_tables 后端，以及三个模块的 `modprobe -n` 结果。任一依赖缺失就明确报错停止，不运行 APT 或 DPKG 安装、不修改系统源，也不准备内核模块包。这些依赖已在当前 VM 上检查过；其他 Ubuntu 镜像仍需通过相同预检。

## SELinux 与无重启行为

系统和材料检查通过后、修改 Docker 服务之前，Rocky 会将 `/etc/selinux/config` 设置为 `SELINUX=disabled`，并备份旧配置。实时状态为 Enforcing 时执行 `setenforce 0`，当前运行切到 Permissive；已为 Permissive 或 Disabled 时不重复切换。日志会说明当前状态、持久配置和本次不重启。内核状态变为 Disabled 需要以后重启，本示例不会安排重启。

这会降低 Rocky 的 SELinux 访问控制保护。安装不再要求或检查 Enforcing，也不添加数据目录和二进制的 SELinux 标签。Ubuntu 跳过全部 SELinux 操作。

## 双 VM 验收

```bash
bash example/ansible-docker/ci.sh
```

`ci.sh` 只接受零参数。需要已有且可连接的 `lima-rocky-10` 和 `lima-ubuntu-26.04`，项目共享到 `/mnt/bmc`，宿主与两台 VM 架构相同。先检查两台 VM、架构、共享目录和各自单个 Lima identity；再读取 Rocky 运行内核，传给 package 准备一次材料，检查新生成的 bmc、runtime 和一份共用 Docker 离线归档。

脚本顺序验收两台 VM，不执行 `limactl stop/start`，也不会创建、删除或重建 VM。每台 VM 使用相同材料安装两遍，第二遍必须 `changed=0` 且 Docker MainPID 不变。每遍都检查服务端版本为 29.9.3、服务 active/enabled、数据目录为 `/data/docker`、socket 存在，以及 containerd 为 dockerd 的子进程；比较安装前后的 boot ID，确认 VM 未重启。

CI 通过可信 Lima 连接查询 `id -un` 作为 SSH 用户。用户已授权复制该 VM 的单个 Lima identity；脚本只在 VM 的 `/tmp` 私有目录保存临时副本，通过可信连接读取 VM 的 SSH host 公钥。不会读取宿主 `known_hosts`、复制整个 `~/.ssh` 或输出私钥。

示例目录和凭据均只读挂载，SSH 严格检查 host 公钥且禁用 agent。每台 VM 单独清理临时凭据；正常结束、命令失败或收到中断信号时都会尝试清理。清理失败会报告目录并返回失败，需通过可信 Lima 连接手动清理。强制杀死进程或 VM 失联时无法保证自动清理。

`inventory.ini` 固定连接 VM 内的 `127.0.0.1:22`，使用 sudo、`/usr/bin/python3`、`/ssh/identity` 和 `/ssh/hosts`。playbook 只按目标架构 facts 选择同一命名的共用归档，按目标发行版选择安装任务，不根据 runtime 架构选包，不接受外传离线包路径。

## 离线安装与恢复

安装阶段只读本地材料，不访问镜像仓库或软件仓库。检查全部材料的摘要、Docker 固定摘要、ELF 架构和可执行权限；Rocky 另外检查 RPM 架构、公钥及签名。

Docker 静态包使用清华 HTTPS 源，固定 SHA256：

- amd64（下载目录 `x86_64`）：`3fb5d1f13014c18cc54945bc177c58a9056a482dada031e17d12cf2e6922c973`
- arm64（下载目录 `aarch64`）：`1b27fd739378ef938401e81ce5afb73b7ad7432d4f598814a9ff5f826bb464d2`

这些是下载内容的摘要，不是 Docker 官方签名或独立来源证明。Rocky 公钥摘要固定为 `7f517e9ca329b042228e9a35e74e1b260513ed9c786d5ebcc459e623855f2831`，原值来自可信 Lima 目标的系统公钥文件；package 检查 Docker 容器所带公钥与其一致。升级版本或更换公钥需要重新检查来源并修改固定值及测试，不能关闭校验。

配置会接管 `/etc/docker/daemon.json`：先显示已有内容，再以 `backup: true` 保存旧文件。已有配置的数据根目录必须为 `/data/docker`，否则停止，不改变既有数据根目录。发现归属不明的非空 `/data/docker` 或 `/var/lib/docker` 也会停止，不自动接管、搬迁或清理数据。配置与 automan 示例一致，启用 live-restore、experimental，使用 json-file 日志，单文件 100m、保留 20 个。仓库镜像和不安全仓库列表为空。

发现非本示例管理的二进制、Docker unit、containerd unit、docker.socket 或已安装的 Docker/containerd 系统包会停止。管理文件摘要保存在 `/var/lib/ansible-docker/managed.sha256`；被手动改过或丢失的管理文件也会停止。安装中断时保留 `pending.sha256` 供重跑恢复，不要删除记录来跳过冲突检查。安装可能新增 Docker 网络规则。

## 本地检查

```bash
bash example/ansible-docker/tests/ansible-docker_test.sh
bash example/ansible-docker/tests/ansible-docker-platform_test.sh
bash example/ansible-docker/tests/ansible-docker-ci_test.sh
bash example/ansible-docker/tests/ansible-docker-recovery_test.sh
bash -n example/ansible-docker/package.sh example/ansible-docker/ci.sh
ansible-playbook -i example/ansible-docker/inventory.ini example/ansible-docker/install.yaml --syntax-check
```

这些 mock 测试不下载真实产物、不安装 Docker、不启动或重启 VM，不能代替实机验收。真实验收需要执行上面的 CI。amd64 和 arm64 分别需要对应环境。不运行会触发拉取的 `hello-world`，不额外交付 Compose、Buildx 或测试镜像。

静态安装不自动获得安全更新，需要手动准备新包并维护固定版本与摘要。本示例没有验证其他发行版，也不承诺生产适用。

参考：[用户指定文章](https://exfly.github.io/install-docker-engine-from-bin/)、[Docker 静态安装](https://docs.docker.com/engine/install/binaries/)、[dockerd 文档](https://docs.docker.com/reference/cli/dockerd/)。

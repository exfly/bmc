# Docker 静态包离线安装

bmc 运行 Ansible runtime，再经 SSH 安装 Docker。目标限定 Rocky Linux 10、x86_64/aarch64、systemd、SELinux Enforcing。

Docker 固定为 29.9.3，不代表最新版本。只安装 `docker.service`，由 dockerd 启动 containerd，使用默认 Unix socket。不会创建 `containerd.service` 或 `docker.socket`，也不会把 SSH 用户加入 docker 组。

## 联网准备

在项目根目录执行：

```bash
bash example/ansible-docker/package.sh
```

脚本只接受零参数，也可以从其他目录调用。宿主需要可用的 Docker daemon、Buildx、curl、shasum、tar、od 和 macOS 的 plutil。按当前架构准备全部材料：`x86_64/amd64` 对应 `amd64`，`aarch64/arm64` 对应 `arm64`。不需要 Lima、VM 或手工准备 bmc、RPM、runtime。

执行顺序为构建 bmc、下载 Rocky RPM、构建并保存 Ansible runtime、下载并打包 Docker。bmc 复用 `scripts/build.sh` 的 Bake target，本次输出写入临时目录，不改变共享构建默认路径。runtime 只向 Docker 发送示例 Dockerfile，不把离线归档放入构建上下文。

产物统一位于 `example/ansible-docker/artifacts/${arch}/`：

```text
bmc-${arch}
ansible-runtime-${arch}.tar
docker-offline-29.9.3-${arch}.tar.gz
rocky-deps/
  RPM-GPG-KEY-Rocky-10
  kernel-version
  metadata
  packages.txt
  repodata/
  rpms/
```

每次用干净的 `rockylinux:10.3` Docker 容器，按容器内 `rocky-release` 的版本选择阿里 Rocky HTTPS 源目录，保持 GPG 和 TLS 校验。`dnf download --resolve --alldeps` 下载根包及完整硬依赖，禁用弱依赖；同时生成本地仓库元数据，记录软件包清单、架构和内核模块版本。不读取目标 VM 的已装包状态，不混用旧 RPM。

package 可以联网，但不连接或重启 VM、不安装目标软件、不接触 SSH 私钥。全部构建和校验成功后才替换产物；准备失败保留旧材料，发布途中失败会尝试还原。拒绝产物符号链接和文件类型冲突。不要同时运行多个 package 或 CI。

### 内核和目标基线

容器里的 `uname -r` 是 Docker 宿主内核，不能拿来选择目标模块。package 选择 Rocky 仓库中的明确模块版本，写入 `rocky-deps/kernel-version`。

目标需要 Python 3、python3-dnf、SSH、免密 sudo、semanage、restorecon，以及 cgroup v2 支持。安装前检查 overlay、bridge netfilter 和 nf_tables 模块：已有模块时不安装内核包；缺少模块时，离线模块版本必须与目标运行内核完全相同。不匹配会明确停止，不自动升级内核、切换内核或重建 VM。仓库最新版模块不一定适合较旧的 VM，换目标仍需通过离线依赖事务检查。

## CI 执行

```bash
bash example/ansible-docker/ci.sh
```

`ci.sh` 只接受零参数。需要已有且可连接的 `lima-rocky-10`，项目共享到 `/mnt/bmc`，宿主与 VM 架构相同。先检查 VM、架构、共享目录和单个 Lima identity；再调用 package 完成联网准备，检查新生成的 bmc、runtime 和 Docker 离线包。检查通过后才停止并启动原 VM，然后从共享的 artifacts 运行 bmc 和 runtime。不会创建、删除或重建 VM。重启会中断 VM 中的工作负载。

CI 通过可信 Lima 连接查询 `id -un` 作为 SSH 用户。用户已授权复制该 VM 的单个 Lima identity；脚本只在 VM 的 `/tmp` 私有目录保存临时副本，通过可信连接读取 VM 的 SSH host 公钥。不会读取宿主 `known_hosts`、复制整个 `~/.ssh` 或输出私钥。

示例目录和凭据均只读挂载，SSH 严格检查 host 公钥且禁用 agent。正常结束或命令失败都会清理临时凭据；若清理失败会报告目录并返回失败，需通过可信 Lima 连接手动清理。强制杀死进程或 VM 失联时无法保证自动清理。

`inventory.ini` 固定连接 VM 内的 `127.0.0.1:22`，使用 sudo、`/usr/bin/python3`、`/ssh/identity` 和 `/ssh/hosts`。playbook 根据目标 facts 选择 `artifacts/{{ docker_arch }}/docker-offline-29.9.3-{{ docker_arch }}.tar.gz`，不根据 runtime 架构选包，不接受外传离线包路径。

## 离线安装与恢复

安装阶段只读本地材料，不访问镜像仓库或软件仓库。归档包含原始静态包、unit、daemon 配置、元数据、RPM、公钥、本地仓库元数据、模块版本及 `SHA256SUMS`。检查固定摘要、ELF 架构、可执行权限、文件布局和 RPM 签名。

RPM 仅供本地仓库使用。安装只请求 iptables-nft、nftables、iproute、kmod、policycoreutils-python-utils 等明确根包，必要时加入与目标内核匹配的模块包。由 DNF 使用已安装包和本地依赖求解，不把所有基础库 RPM 路径当作显式安装项。禁用插件、远程仓库和弱依赖，启用 `gpgcheck` 与 `localpkg_gpgcheck`，不使用 `--nodeps`。

Docker 静态包使用清华 HTTPS 源，固定 SHA256：

- amd64（下载目录 `x86_64`）：`3fb5d1f13014c18cc54945bc177c58a9056a482dada031e17d12cf2e6922c973`
- arm64（下载目录 `aarch64`）：`1b27fd739378ef938401e81ce5afb73b7ad7432d4f598814a9ff5f826bb464d2`

这些是下载内容的摘要，不是 Docker 官方签名或独立来源证明。Rocky 公钥摘要固定为 `7f517e9ca329b042228e9a35e74e1b260513ed9c786d5ebcc459e623855f2831`，原值来自可信 Lima 目标的系统公钥文件；package 检查 Docker 容器所带公钥与其一致。升级版本或更换公钥需要重新检查来源并修改固定值及测试，不能关闭校验。

配置会接管 `/etc/docker/daemon.json`：先显示已有内容，再以 `backup: true` 保存旧文件。数据目录为 `/data/docker`，不搬迁或删除旧数据。配置与 automan 示例一致，启用 live-restore、experimental，使用 json-file 日志，单文件 100m、保留 20 个。仓库镜像和不安全仓库列表为空。

发现非本示例管理的二进制、Docker unit、containerd unit 或 docker.socket 会停止。管理文件摘要保存在 `/var/lib/ansible-docker/managed.sha256`；被手动改过或丢失的管理文件也会停止。安装中断时保留 `pending.sha256` 供重跑恢复，不要删除记录来跳过冲突检查。安装可能新增 Docker 网络规则，不关闭 Docker 网络或 SELinux。

## 检查

```bash
bash scripts/ansible-docker_test.sh
bash scripts/ansible-docker-ci_test.sh
bash scripts/ansible-docker-recovery_test.sh
bash -n example/ansible-docker/package.sh example/ansible-docker/ci.sh
ansible-playbook -i example/ansible-docker/inventory.ini example/ansible-docker/install.yaml --syntax-check
limactl shell lima-rocky-10 sudo systemd-analyze verify /etc/systemd/system/docker.service
limactl shell lima-rocky-10 sudo systemctl is-active docker
limactl shell lima-rocky-10 sudo systemctl is-enabled docker
limactl shell lima-rocky-10 sudo /usr/local/bin/docker version
limactl shell lima-rocky-10 sudo /usr/local/bin/docker info
limactl shell lima-rocky-10 getenforce
```

mock 测试不下载大产物、不重启 VM。真实验收还需执行 package、CI，并再次运行同归档 playbook 确认 `changed=0`；检查 Docker Root Dir 为 `/data/docker`、服务端版本为 29.9.3、SELinux 为 Enforcing、临时凭据无残留。用 `systemctl show docker -p MainPID` 与 `ps -eo pid,ppid,args` 检查 containerd 的父进程为 dockerd。amd64 和 arm64 分别需要对应环境，mock 不代替真实安装。不运行会触发拉取的 `hello-world`，不额外交付 Compose、Buildx 或测试镜像。

静态安装不自动获得安全更新，需要手动准备新包并维护固定版本与摘要。本示例没有验证其他发行版，也不承诺生产适用。

参考：[用户指定文章](https://exfly.github.io/install-docker-engine-from-bin/)、[Docker 静态安装](https://docs.docker.com/engine/install/binaries/)、[dockerd 文档](https://docs.docker.com/reference/cli/dockerd/)。

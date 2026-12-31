# Docker 静态包离线安装

bmc 运行 Ansible runtime，再经 SSH 安装 Docker。支持 Rocky Linux 10 和 Ubuntu 26.04，架构为 x86_64/aarch64，服务管理器为 systemd。

Docker 固定为 29.10.2。2026-12-30 检查时，这是[官方最新稳定版](https://docs.docker.com/engine/release-notes/29/#29102)，发布于 2026-12-10。只安装 `docker.service`，由 dockerd 启动 containerd，使用默认 Unix socket。不会创建 `containerd.service` 或 `docker.socket`，也不会把 SSH 用户加入 docker 组。

静态包及 SHA256 来自 Docker 官方 HTTPS 目录，打包时使用以下固定摘要：

| 架构 | 官方静态包 | SHA256（[x86_64](https://download.docker.com/linux/static/stable/x86_64/docker-29.10.2.tgz.sha256)、[aarch64](https://download.docker.com/linux/static/stable/aarch64/docker-29.10.2.tgz.sha256)） |
| --- | --- | --- |
| amd64 | [docker-29.10.2.tgz](https://download.docker.com/linux/static/stable/x86_64/docker-29.10.2.tgz) | `6813af07af22b513006ef8c5a06ce9de8e19342274fdd300999ebd11ef5501d9` |
| arm64 | [docker-29.10.2.tgz](https://download.docker.com/linux/static/stable/aarch64/docker-29.10.2.tgz) | `99b00c61e432feedd1c723fb95c9d8b639e7d46948d527346764f467611d205f` |

默认仍从清华镜像下载，使用上述官方摘要检查内容；HTTPS 摘要不等于独立签名。

> 静态安装不自动获得安全更新，需要手动准备新包并维护固定版本与摘要。本示例没有验证其他发行版，也不承诺生产适用。
>
> 参考：[用户指定文章](https://exfly.github.io/install-docker-engine-from-bin/)、[Docker 静态安装](https://docs.docker.com/engine/install/binaries/)、[dockerd 文档](https://docs.docker.com/reference/cli/dockerd/)。


## 联网准备

在项目根目录执行：

```bash
bash example/ansible-docker/package.sh
```

本地默认从清华镜像下载 Debian 包和 Docker 静态包，Rocky RPM 主源和精确内核包回退源均使用阿里镜像。各源可用环境变量覆盖，见[下载源配置](../../README_zh.md#下载源配置)；修改源不关闭摘要、签名或 TLS 检查。用 `bash limacli.sh [rocky10|ubuntu2604]` 启动 Lima 时默认使用国内镜像，直接运行 YAML 仍使用官方模板。

GitHub Actions 全部 job 显式使用官方源，example job 只跑无 VM 回归，不代表本地真实 VM 安装验收。

## 原生 nftables 网络

`daemon.json` 设置 `firewall-backend=nftables`，Docker 使用原生 nftables，不要求 iptables 使用 nf_tables 后端。两平台保留 iptables 工具，用于检查已有转发规则；Rocky 继续使用离线 RPM，Ubuntu 只检查已安装依赖，不运行 APT。安装前检查 bridge、veth、连接跟踪和 nft NAT 等内核模块，不升级内核。

Docker 的 nftables 后端不会自动开启 IP forwarding。本示例把 IPv4 和 IPv6 forwarding 写入 `/etc/sysctl.d/99-bmc-docker-forwarding.conf`，并在启动 Docker 前启用。此设置会允许主机转发网络流量，管理员需要维护对应的访问控制。

安装不会修改已有 FORWARD 策略或清空规则。发现 iptables/ip6tables（包括 legacy）的 `DOCKER-USER` 自定义规则时，停止安装，要求管理员先迁移到独立 nft forward 链；空链和无条件 `RETURN` 不阻止安装。发现 FORWARD DROP/REJECT，或 nftables forward 链默认策略为 drop 时，也会停止。其他条件规则、跳转链仍可能拦截容器流量，需要结合主机规则排查。

`ci.sh` 保留第二遍 `changed=0`、Docker MainPID 和 boot ID 检查，随后检查 Docker 的 IPv4/IPv6 `docker-bridges` 表。网络测试只复用已有离线 runtime，在临时自定义 bridge 上启动 HTTP 服务，由客户端解析服务名、访问服务并检查响应。服务端把 HTTP 端口发布到 VM 的 `127.0.0.1`，由 Docker 动态分配宿主端口，再从 VM 内访问并检查响应。测试使用 VM 和 runtime 已有的 Python3，不拉取镜像，不访问公网端点。成功或失败都会清理测试容器和 network；验收或清理失败返回非零。

`package.sh` 校验 Docker 固定 SHA-256、Rocky 公钥摘要和 RPM 签名，生成 `SHA256SUMS`，并在发布前重新展开最终 Docker、Rocky 归档检查摘要；发布的 `rocky-deps/` 目录也会检查。检查失败时保留原有产物。

安装阶段不再重复检查制品 SHA-256 或固定摘要，无法通过这类检查发现打包后的损坏或篡改。请使用本次打包成功的完整产物，妥善保护保存和传输过程。安装仍保留 RPM 签名和 DNF GPG 检查、架构/路径/内核保护，以及 `managed.sha256`、`pending.sha256` 的接管保护。Ansible `copy` 仍按内容比较，归档材料目录仍按上传内容隔离，保证重复安装的幂等性。

## 使用方法

`install.yaml` 是唯一入口，会静态导入 `tasks/` 中的平台依赖任务。复制或运行示例时，必须保留整个 `tasks/` 目录及其相对位置。下面的命令挂载整个示例目录，无需修改。

```bash
ssh-keygen -t ed25519 -a 256 -C "example@example.com"
cat /root/.ssh/id_ed25519.pub >> ~/.ssh/authorized_keys
ln ~/.ssh/id_ed25519 ~/.ssh/identity

arch=arm64
./example/ansible-docker/artifacts/arm64/bmc-${arch} run --rm -it --network=host \
	--mount type=bind,src=/mnt/bmc/example/ansible-docker,dst=/example,readonly \
	--mount "type=bind,src=/root/.ssh,dst=/ssh,readonly" \
	"/mnt/bmc/example/ansible-docker/artifacts/$arch/ansible-runtime-$arch.tar" \
	env ANSIBLE_HOST_KEY_CHECKING=False ansible-playbook -i /example/inventory.ini /example/install.yaml -e "ansible_user=$(id -un)" -vvv
```

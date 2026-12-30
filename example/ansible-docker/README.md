# Docker 静态包离线安装

bmc 运行 Ansible runtime，再经 SSH 安装 Docker。支持 Rocky Linux 10 和 Ubuntu 26.04，架构为 x86_64/aarch64，服务管理器为 systemd。

Docker 固定为 29.9.3，不代表最新版本。只安装 `docker.service`，由 dockerd 启动 containerd，使用默认 Unix socket。不会创建 `containerd.service` 或 `docker.socket`，也不会把 SSH 用户加入 docker 组。

> 静态安装不自动获得安全更新，需要手动准备新包并维护固定版本与摘要。本示例没有验证其他发行版，也不承诺生产适用。
>
> 参考：[用户指定文章](https://exfly.github.io/install-docker-engine-from-bin/)、[Docker 静态安装](https://docs.docker.com/engine/install/binaries/)、[dockerd 文档](https://docs.docker.com/reference/cli/dockerd/)。


## 联网准备

在项目根目录执行：

```bash
bash example/ansible-docker/package.sh
```

## 原生 nftables 网络

`daemon.json` 设置 `firewall-backend=nftables`，Docker 使用原生 nftables，不要求 iptables 使用 nf_tables 后端。两平台保留 iptables 工具，用于检查已有转发规则；Rocky 继续使用离线 RPM，Ubuntu 只检查已安装依赖，不运行 APT。安装前检查 bridge、veth、连接跟踪和 nft NAT 等内核模块，不升级内核。

Docker 的 nftables 后端不会自动开启 IP forwarding。本示例把 IPv4 和 IPv6 forwarding 写入 `/etc/sysctl.d/99-bmc-docker-forwarding.conf`，并在启动 Docker 前启用。此设置会允许主机转发网络流量，管理员需要维护对应的访问控制。

安装不会修改已有 FORWARD 策略或清空规则。发现 iptables/ip6tables（包括 legacy）的 `DOCKER-USER` 自定义规则时，停止安装，要求管理员先迁移到独立 nft forward 链；空链和无条件 `RETURN` 不阻止安装。发现 FORWARD DROP/REJECT，或 nftables forward 链默认策略为 drop 时，也会停止。其他条件规则、跳转链仍可能拦截容器流量，需要结合主机规则排查。

`ci.sh` 保留第二遍 `changed=0`、Docker MainPID 和 boot ID 检查，随后检查 Docker 的 IPv4/IPv6 `docker-bridges` 表。网络测试只复用已有离线 runtime，在临时自定义 bridge 上启动 HTTP 服务，由客户端解析服务名、访问服务并检查响应。服务端把 HTTP 端口发布到 VM 的 `127.0.0.1`，由 Docker 动态分配宿主端口，再从 VM 内访问并检查响应。测试使用 VM 和 runtime 已有的 Python3，不拉取镜像，不访问公网端点。成功或失败都会清理测试容器和 network；验收或清理失败返回非零。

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

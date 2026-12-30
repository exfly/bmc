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

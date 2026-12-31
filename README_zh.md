<img src="logo.svg" alt="BMC logo" width="360px" />

# BMC

BMC 用嵌入的 runc 运行本地 Docker save 镜像，主要用于 Linux 离线环境，运行时不依赖 dockerd。目前只支持 `docker run` 的部分行为，不能直接替代 Docker。

## 使用

需要 Linux、root 权限，以及与宿主架构一致的镜像。macOS 可以构建和跑单测，不能原生运行容器。

```sh
# 在有 Docker 的机器上准备归档，再复制到 Linux 宿主。
docker save -o image.tar alpine:3.20.3
sudo bmc run image.tar /bin/echo 'a b' '' --help
sudo bmc run --network=host -it image.tar /bin/sh
mkdir -p data
printf 'VALUE=demo\n' > app.env
sudo bmc run --network=host -e APP=demo --env-file ./app.env \
  --mount "type=bind,src=$(pwd)/data,dst=/data,readonly" image.tar
```

BMC 参数必须放在 `IMAGE.tar` 前面。镜像后面的参数原样传给容器命令，保留空字符串、空格和命令自身的选项，不按 shell 字符串重新拆分。

默认使用 host 网络，也可以显式指定 `--network=host`，其他网络模式会被拒绝。容器共享宿主网络，没有网络隔离，也没有 bridge、NAT、DNS 服务和端口发布。不要运行不可信镜像，也不要把它当成与 Docker 等价的安全沙箱。

## 已实现范围

- 输入必须是包含单个 manifest 的 Docker save 归档，平台为宿主原生 Linux。拒绝 Docker export rootfs、只有 OCI 格式的归档和多镜像归档。普通层和压缩层交给 containerd 应用，包含 whiteout 和 opaque directory 语义。
- 继承镜像的 Entrypoint、Cmd、Env、WorkingDir、User。位置命令覆盖 Cmd；`--entrypoint` 覆盖 Entrypoint 并清除 Cmd；`--entrypoint=''` 清除这两项默认值。
- 支持 `-e/--env`、`--env-file`、`-w/--workdir`、`-u/--user`。HOME 默认取用户主目录，没有时取 `/`；TTY 默认增加 `TERM=xterm`。环境变量按默认值、镜像、各 env-file、各 env 参数的顺序覆盖。同名取最后一项。只有变量名时继承宿主值，宿主未设置时删除该变量；`NAME=` 保留空值。用户名、组名和绝对符号链接都在镜像根目录内解析。
- 支持 `--mount type=bind,src=...,dst=...[,readonly]` 和 `-v/--volume /host:/container[:ro|rw]`。两者都接受已有文件或目录；`--mount` 要求源路径存在，`-v` 会创建缺失的源目录。显式挂载的 `/etc/hosts`、`/etc/resolv.conf` 优先于 BMC 的默认挂载。拒绝 named volume 和其他模式。`--read-only` 将根文件系统设为只读，单独挂载的 `/dev` 仍可写。
- 支持 `-i`、`-t`、`-it`。只有 `-i` 连接 stdin；`-t` 分配 PTY 但不转发输入，`-it` 同时连接输入并要求 stdin 是终端。BMC 和 runc 处理窗口变化、终端恢复及前台信号。
- 每次在 `--data-root`（默认 `/var/lib/bmc`）下创建私有 bundle，使用随机容器 ID。前台运行结束后默认保留可写层；`run --rm` 在 runtime 确认停止并删除状态后自动清理。已有数据目录必须由调用用户拥有，权限为 `0700`。用绝对路径执行嵌入的可信 runtime，不改宿主 PATH，不打印完整宿主环境。
- `ps` 默认列出活跃容器，`ps -a` 包含已退出容器，`-q` 只输出完整 ID。`stop [-t 秒数] ID...` 通过嵌入的 runc 发送 TERM，默认等 10 秒，超时后发送 KILL。`rm ID...` 只删除已停止容器，拒绝活跃容器。状态更新和删除使用文件锁，metadata 原子替换。runtime 出错时保留 bundle，不删除 bind 源目录和未知目录。
- 保留容器退出码。运行环境启动失败返回 125。BMC 把自身的静态可执行文件只读挂载到容器内，作为启动器，再用请求的命令替换自身进程。挂载和用户切换完成后，按执行 errno 分类：命令或解释器不存在返回 127，权限或可执行格式错误返回 126。

已删除旧参数 `--from/-f`、`--to`、`--cmd`、`--build-rootfs`、`--terminal`。`-t` 现在表示 TTY，不再是输出目录。不会复用或清空用户已有 bundle。

```sh
sudo bmc run --rm image.tar /bin/echo temporary
sudo bmc ps -a
sudo bmc stop -t 10 CONTAINER_ID
sudo bmc rm CONTAINER_ID
# 自定义数据目录时，每条命令使用同一个路径。
sudo bmc run --data-root /var/lib/my-bmc image.tar
sudo bmc ps --data-root /var/lib/my-bmc -aq
```

run 的 stdout 只包含容器输出，不打印容器 ID。BMC 被强制结束或清理失败时，bundle 可能保留，可用 `ps -a`、`stop`、`rm` 管理；没有后台 monitor。

## 明确不实现

本次范围不包含网络隔离和 CNI、容器名称（`--name`）、日志管理（`logs`）、后台生命周期（`-d`）、重启策略、健康检查、命名卷和匿名卷、资源参数、设备参数、rootless、跨平台模拟，以及完整的 Docker 安全策略。未实现的 CLI 参数会明确报错。镜像声明了 volumes、healthcheck 或自定义 stop signal 时会拒绝启动，避免用户误以为已经生效。构建时使用的 OnBuild/Shell 元数据不会执行。

这只是首期兼容范围。固定 Docker 版本的完整行为对照矩阵尚未完成。

## 构建和检查

需要 Go 1.25 或更新版本。用 Docker Buildx 构建 Linux amd64 和 arm64：

```sh
bash scripts/build.sh
make build-amd64
bash scripts/test.sh
bash scripts/test_test.sh
bash scripts/run_test.sh
```

全仓语句覆盖率门槛保持 98%。缺少 `bin/runc` 时，单测通过 overlay 提供的 stub 只用于嵌入和编译，不能算真实容器测试。生产构建嵌入的 runc 版本由 `tools/runc/go.mod` 声明，该独立工具模块由 Dependabot 更新。`scripts/download-runc.sh` 从该版本的官方 release API 读取摘要，检查版本标签和对应架构的资产，并在使用前验证 SHA-256。无需手动更新硬编码摘要。

真实运行场景（包括退出后保留、`--rm`、`ps`/`stop`/`rm`，以及分别检查的 `-t`、`-it`）请放在可丢弃的 rootful Linux VM 中运行。每次集成运行都使用隔离的数据目录。普通 `go test` 不会运行容器。显式集成测试在非 root 下跳过；缺少 `BMC_BIN`（必须是绝对路径）或 `IMAGE_TAR` 时失败：

```sh
CGO_ENABLED=0 go build -o /absolute/path/bmc ./cmd/bmc
go test -c -tags=integration -o /absolute/path/integration.test ./integration
sudo env BMC_BIN=/absolute/path/bmc IMAGE_TAR=/absolute/path/image.tar \
  /absolute/path/integration.test -test.v -test.count=1 -test.timeout=150s
```

构建前必须准备经过摘要校验的真实 `bin/runc`，并用 `CGO_ENABLED=0` 构建 BMC，避免容器内的启动器依赖镜像提供的共享库。CI 包含单测覆盖率、脚本检查、vet、构建和 Linux 集成测试，受测运行时不挂载 Docker socket。原生 Linux amd64 CI 和完整 Docker 对照尚未在本地验证。

Bake 默认使用 `VERSION=dev`，可用 `VERSION=v1.0.0 bash scripts/build.sh` 覆盖。Make 默认用分支名和提交号，可用 `make bake VERSION=v1.0.0` 覆盖。

## 下载源配置

下载源可通过环境变量覆盖。`GOPROXY`、`GOSUMDB` 保留用户设置，包括显式空值。开发入口未设置时使用 `https://goproxy.cn,direct` 和 `sum.golang.google.cn`；GitHub CI 显式使用官方源。

| 变量 | 默认值或用途 |
| --- | --- |
| `DOCKER_REGISTRY` | `docker.1ms.run`；设为 `docker.io` 直连，空值使用默认值 |
| `GITHUB_RELEASE_PROXY_PREFIX` | 构建入口和独立下载脚本默认 `https://gh-proxy.org/`；显式空值直连。这是第三方下载代理 |
| `ALPINE_MIRROR` | 构建入口和两个 Dockerfile 默认 `https://mirrors.tuna.tsinghua.edu.cn/alpine` |
| `DEBIAN_MIRROR`、`DEBIAN_SECURITY_MIRROR` | Ansible runtime 默认 `https://mirrors.tuna.tsinghua.edu.cn/debian` 和 `https://mirrors.tuna.tsinghua.edu.cn/debian-security` |
| `DOCKER_STATIC_MIRROR` | Docker 静态包源，默认 `https://mirrors.tuna.tsinghua.edu.cn/docker-ce/linux/static/stable` |
| `ROCKY_MIRROR`、`ROCKY_FALLBACK_MIRROR` | Rocky RPM 主源和精确内核包回退源，均默认 `https://mirrors.aliyun.com/rockylinux` |
| `LIMA_ROCKY_IMAGE_BASE_URL`、`LIMA_UBUNTU_IMAGE_BASE_URL` | 通过 `bash limacli.sh [rocky10\|ubuntu2604]` 启动时，分别默认 `https://mirrors.aliyun.com/rockylinux` 和 `https://mirrors.nju.edu.cn/ubuntu-cloud-images/releases`；直接使用 YAML 仍是官方模板，不读取环境变量 |
| `BMC_RUNC_CACHE_DIR` | 下载脚本默认 `${XDG_CACHE_HOME:-$HOME/.cache}/bmc/runc`；macOS 集成测试默认用 Docker 卷 `bmc-runc-cache`，容器内为 `/tmp/runc-cache` |
| `BMC_IMAGE_CACHE_DIR` | 集成镜像归档缓存，默认 `${XDG_CACHE_HOME:-$HOME/.cache}/bmc/images`；提供 `IMAGE_TAR` 时不使用 |

新增的源基地址变量不能设为空值。修改源不会关闭 SHA-256、APT/RPM 签名或 TLS 检查。安装阶段仍使用离线材料，不给目标 Docker 自动添加公共 registry mirror。

```sh
# 本地默认国内源。
bash scripts/build.sh

# 官方源构建，与 GitHub CI 的构建下载策略相同。
DOCKER_REGISTRY=docker.io GOPROXY=https://proxy.golang.org,direct \
  GOSUMDB=sum.golang.org GITHUB_RELEASE_PROXY_PREFIX='' \
  ALPINE_MIRROR=https://dl-cdn.alpinelinux.org/alpine bash scripts/build.sh
```

runc 缓存绑定版本、架构和下载来源；使用缓存时仍检查二进制摘要。缓存摘要沿用首次获取时的信任策略，离线命中不代表重新向上游确认。需要刷新时可换用一个新的私有 `BMC_RUNC_CACHE_DIR`，不要修改摘要来跳过检查。

10 秒目标按缓存准备完成后的检查命令执行时间计算，包含脚本内部准备操作，不包含 runner 排队、工具安装和缓存恢复。本地三次暖缓存 `ci.sh` 耗时为 56.00、56.33、53.84 秒，未达标；测量时有其他测试活动，不属于隔离基准。远端 CI 性能仍待检查。

## 许可证

Apache License 2.0，见 [LICENSE](LICENSE)。

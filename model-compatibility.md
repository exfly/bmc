# Docker run 兼容现状

本文记录 BMC 与 Docker run 当前已实现的行为、差异和验证情况，不代表完整兼容 Docker。

## 当前范围

BMC 使用嵌入的 runc，在 Linux 上前台运行本地 Docker save 镜像 tar，运行时不依赖 dockerd。

```sh
sudo bmc run [OPTIONS] IMAGE.tar [COMMAND] [ARG...]
```

目前仍有默认行为和功能差异，尚未达到“除镜像参数为 tar 外，其余与 Docker run 一致”的目标。

## 已实现

| 功能 | 当前行为 |
| --- | --- |
| 位置参数 | 支持 `IMAGE.tar [COMMAND] [ARG...]`；BMC 参数必须位于镜像参数之前 |
| 参数边界 | 镜像后的内容原样传给容器命令，保留空格、空字符串和命令自身的选项 |
| 镜像默认命令 | 继承 `Entrypoint`、`Cmd`；位置命令覆盖 `Cmd` |
| 入口覆盖 | `--entrypoint` 覆盖入口并清除镜像默认 `Cmd`；空值清除入口和默认命令 |
| 环境变量 | 继承镜像 `Env`，支持 `-e/--env`、`--env-file`；支持空值和从宿主继承变量 |
| 工作目录 | 继承镜像 `WorkingDir`，支持 `-w/--workdir` |
| 用户与组 | 继承镜像 `User`，支持 `-u/--user`，解析镜像内的用户名、组名和数字 ID |
| 默认环境 | 按用户设置 `HOME`，无法取得主目录时使用 `/`；TTY 模式默认设置 `TERM=xterm`，允许覆盖 |
| 交互输入 | `-i/--interactive` 连接 stdin |
| 终端 | `-t/--tty` 分配 PTY；`-it` 同时连接输入，并要求宿主 stdin 为终端 |
| 前台信号与终端恢复 | 转发前台信号，处理窗口尺寸变化和终端状态恢复 |
| bind mount | 支持 `--mount type=bind,src=...,dst=...[,readonly]` 和 `-v/--volume /host:/container[:ro\|rw]` |
| 挂载源处理 | 支持已有文件或目录；`--mount` 要求源存在，`-v` 会创建缺失的源目录 |
| 网络配置文件挂载 | 用户显式挂载的 `/etc/hosts`、`/etc/resolv.conf` 优先于默认挂载 |
| 只读根目录 | 支持 `--read-only`；独立挂载的 `/dev` 仍可写 |
| host 网络 | 默认 host，也接受显式 `--network=host`；没有网络隔离 |
| 退出码 | 保留容器退出码；运行环境启动失败为 125，命令或解释器不存在为 127，权限或可执行格式错误为 126 |
| 镜像层应用 | 复用 containerd 应用普通层及压缩层，处理 whiteout 和 opaque directory |
| 容器身份与状态 | `--data-root` 默认 `/var/lib/bmc`，随机 32 位十六进制 ID，私有目录、文件锁和原子 metadata 更新 |
| 默认保留与自动删除 | 前台 run 退出后保留 bundle 和可写层；`--rm` 在确认停止并删除 runc 状态后自动清理 |
| 查询 | `ps` 默认列出活跃容器，`-a` 包含已退出容器，`-q` 只打印完整 ID |
| 停止 | `stop [-t 秒数] ID...` 通过可信内嵌 runc 发送 TERM，默认等 10 秒，再按需发送 KILL；不向裸 PID 发信号 |
| 删除 | `rm ID...` 只删除已停止容器，拒绝活跃容器；状态或删除失败时保留 bundle，不删除 bind 源和未知数据 |

## 本次明确不实现

| 分类 | 缺少的功能或行为 |
| --- | --- |
| 后台运行 | `-d/--detach`、后台 monitor 和后台交互终端生命周期 |
| 容器名称 | `--name` 和按名称管理；当前只接受完整 ID |
| 其他管理命令 | `inspect`、`logs` 等；`rm -f` 也不在本次范围 |
| 日志 | 持久日志、日志查询和日志驱动；当前仅连接前台输出 |
| managed volume | 命名卷、匿名卷、镜像 `VOLUME`、首次内容复制、引用管理和回收 |
| 运行策略 | 重启策略、健康检查、自定义 stop signal |
| 资源限制 | CPU、内存、进程数、块设备 I/O 等 Docker run 资源参数 |
| 设备与权限选项 | `--device`、`--privileged`、capabilities、seccomp 等配置选项及完整 Docker 安全策略 |
| 其他网络参数 | CNI、bridge、`-p/--publish`、`-P/--publish-all`、自定义 DNS 和 hostname |
| 其他运行环境 | rootless、跨架构模拟、macOS 原生容器运行 |

未列出的 Docker run 参数不能视为已支持。未实现的 CLI 参数会报错，不会静默生效。

## 输入与挂载限制

- 需要 Linux、root 权限，以及与宿主架构一致的 Linux 镜像。
- 镜像输入限定为包含单个 manifest 的 Docker save 归档；不接受 Docker export rootfs、纯 OCI archive 或多镜像归档。
- 镜像声明 `Volumes`、`Healthcheck` 或非默认 `StopSignal` 时，会拒绝启动，避免用户误以为相关行为已生效。
- 构建时使用的 `OnBuild`、`Shell` 元数据不会执行。
- bind mount 不支持全部 Docker 挂载选项；会拒绝根目录目标、解析到根目录的别名、重复目标及重叠或嵌套挂载。
- 旧参数 `--from/-f`、`--to`、`--cmd`、`--build-rootfs`、`--terminal` 已移除；`-t` 现在表示 TTY。
- 容器共享宿主网络。不要把当前实现视为与 Docker 等价的安全沙箱，也不要用它运行不可信镜像。

## 验证情况

- Go 集成测试已替代原 Python 测试，位于 `integration/`，真实容器测试使用 `linux && integration` build tag。
- 最近一次真实 Linux arm64 验收通过 13 项运行场景，包括 argv、环境与用户、挂载、退出码、stdin、信号、TTY 和窗口尺寸变化。
- 生命周期改动后，全仓竞态单测通过，语句覆盖率为 **98.162162%（908/925）**。假 runtime CLI 已覆盖保留、自动删除、查询、TERM/KILL、并发删除拒绝及失败保留数据。
- 真实 Linux 生命周期场景已加入集成测试，并通过 Linux 交叉编译；本次没有运行真实容器验收。集成测试使用独立 data-root。
- 原生 Linux amd64、远端 CI 和固定 Docker 版本的完整行为对照尚未完成。
- 缺少 `bin/runc` 时，单测 overlay 提供的 stub 仅用于编译和测试，不能作为真实容器运行通过的证据。

run 的 stdout 只输出 workload；查询 ID 使用 `ps -aq`。BMC 被强制结束或清理失败时，bundle 可能保留，需要用 `stop`、`rm` 处理，不提供后台 monitor 或自动回收。状态存储已接入 CLI；卷复制不在本次范围。

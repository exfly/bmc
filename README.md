<img src="logo.svg" alt="BMC logo" width="360px" />

# BMC

BMC runs a local Docker save image using embedded runc, without dockerd at runtime. It targets offline Linux use. Only a subset of `docker run` is implemented; BMC cannot replace Docker.

## Usage

Requires Linux, root privileges, and an image matching the host architecture. macOS can build and run unit tests, but cannot run containers natively.

```sh
# Prepare the archive on a machine with Docker, then copy it to the Linux host.
docker save -o image.tar alpine:3.20.3
sudo bmc run image.tar /bin/echo 'a b' '' --help
sudo bmc run --network=host -it image.tar /bin/sh
mkdir -p data
printf 'VALUE=demo\n' > app.env
sudo bmc run --network=host -e APP=demo --env-file ./app.env \
  --mount "type=bind,src=$(pwd)/data,dst=/data,readonly" image.tar
```

All BMC options must appear before `IMAGE.tar`. After the image, arguments pass unchanged, including empty strings and options belonging to the container command. No shell splitting occurs.

Host networking is the default; explicit `--network=host` also works. All other network modes are rejected. Containers share the host network without network isolation; there is no bridge, NAT, DNS service, or port publishing. Do not run untrusted images or treat this as a Docker-equivalent security sandbox.

## Implemented scope

- One Docker save manifest and one native Linux platform. Docker export rootfs, OCI-only archives, and multiple images are rejected. Plain and compressed image layers use containerd's layer application, including whiteouts and opaque directories.
- Image Entrypoint, Cmd, Env, WorkingDir, and User defaults. A command replaces Cmd; `--entrypoint` replaces Entrypoint and clears Cmd. `--entrypoint=''` clears both defaults.
- `-e/--env`, `--env-file`, `-w/--workdir`, and `-u/--user`. HOME defaults to the resolved account's home directory, or `/` without one; TTY adds `TERM=xterm`. Image environment overrides defaults, followed by env files and explicit env options in order. A bare name inherits the host value, or removes it if unset. `NAME=` keeps an empty value. Named users/groups and absolute symlinks resolve inside the image root.
- Bind mounts through `--mount type=bind,src=...,dst=...[,readonly]` and `-v/--volume /host:/container[:ro|rw]`. Both accept existing files or directories; `--mount` requires an existing source, while `-v` creates a missing source directory. Explicit `/etc/hosts` and `/etc/resolv.conf` mounts override BMC's defaults. Named volumes and other modes are rejected. Read-only rootfs uses `--read-only`; `/dev` remains a separate writable mount.
- `-i`, `-t`, and `-it`. Only `-i` connects stdin. `-t` allocates a PTY without forwarding input; `-it` also connects input and requires terminal stdin. BMC and runc handle resize, terminal restoration, and foreground signals.
- Each run creates a private bundle under `--data-root` (default `/var/lib/bmc`) with a random container ID. Foreground runs retain the writable layer after exit; `run --rm` removes it after the runtime confirms shutdown and deletion. An existing data root must be owned by the caller with mode `0700`. The embedded runtime is executed by absolute path; host PATH stays unchanged. No full host-environment logging.
- `ps` lists active containers; `ps -a` includes exited containers and `-q` prints full IDs only. `stop [-t SECONDS] ID...` sends TERM through embedded runc, waits 10 seconds by default, then sends KILL if needed. `rm ID...` removes stopped containers and refuses active ones. State and removal use file locks and atomic metadata updates. Runtime errors retain the bundle; bind sources and unknown directories are not removed.
- Container exit status is retained. Infrastructure startup failures return 125. A read-only bind of the statically linked BMC executable acts as a launcher inside the container, then replaces itself with the requested command. It uses execution errno after mounts and user selection: missing commands or interpreters return 127; permission and executable-format failures return 126.

Legacy `--from/-f`, `--to`, `--cmd`, `--build-rootfs`, and `--terminal` are removed. `-t` now means TTY, not an output directory. No existing user bundle is reused or cleared.

```sh
sudo bmc run --rm image.tar /bin/echo temporary
sudo bmc ps -a
sudo bmc stop -t 10 CONTAINER_ID
sudo bmc rm CONTAINER_ID
# Use the same custom root for every command, when needed.
sudo bmc run --data-root /var/lib/my-bmc image.tar
sudo bmc ps --data-root /var/lib/my-bmc -aq
```

Run stdout contains workload output only, not a container ID. If BMC is forcibly killed or cleanup fails, the bundle may remain; use `ps -a`, `stop`, and `rm` to manage it. There is no background monitor.

## Limits

No isolated networking or CNI, container naming (`--name`), log management (`logs`), detached lifecycle (`-d`), restart policy, health monitoring, named/anonymous volumes, resource flags, devices, rootless operation, cross-platform emulation, or complete Docker security policy. These features are explicitly outside this scope. Unsupported CLI options are rejected. Images declaring volumes, healthchecks, or custom stop signals are rejected rather than silently ignoring them. Build-only OnBuild/Shell metadata is not executed.

This is an initial compatibility subset. A fixed-version, exhaustive Docker comparison matrix remains unfinished.

## Build and checks

Go 1.25 or newer is required. Docker Buildx builds Linux amd64 and arm64 binaries:

```sh
bash scripts/build.sh
make build-amd64
bash scripts/test.sh
bash scripts/test_test.sh
bash scripts/run_test.sh
```

The full-repository statement coverage gate remains 98%. When `bin/runc` is absent, unit tests use an overlay stub only for embedding/compilation; that is not a real container test. Production builds embed the runc version declared in `tools/runc/go.mod`, a separate tool module updated by Dependabot. `scripts/download-runc.sh` reads the digest from that version's official release API, validates the release tag and architecture-specific asset, and verifies SHA-256 before use. No hardcoded checksum update is needed.

For real runtime scenarios (including retention, `--rm`, `ps`/`stop`/`rm`, and separate `-t` and `-it` checks), use a disposable rootful Linux VM. Each integration run uses an isolated data root. Ordinary `go test` does not run containers. Explicit integration runs skip without root and fail if `BMC_BIN` (an absolute path) or `IMAGE_TAR` is missing:

```sh
CGO_ENABLED=0 go build -o /absolute/path/bmc ./cmd/bmc
go test -c -tags=integration -o /absolute/path/integration.test ./integration
sudo env BMC_BIN=/absolute/path/bmc IMAGE_TAR=/absolute/path/image.tar \
  /absolute/path/integration.test -test.v -test.count=1 -test.timeout=150s
```

A real, checksum-verified `bin/runc` must be present before building. Build BMC with `CGO_ENABLED=0` so its container launcher does not depend on image-provided shared libraries. CI runs unit coverage, script checks, vet, build, and Linux integration without mounting a Docker socket into the tested runtime. Native Linux amd64 CI and the full Docker comparison are not yet verified locally.

Bake defaults to `VERSION=dev`; override with `VERSION=v1.0.0 bash scripts/build.sh`. Make uses the branch and commit by default; override with `make bake VERSION=v1.0.0`.

## 下载源配置

构建和开发入口支持环境变量覆盖：`DOCKER_REGISTRY`（默认 `docker.1ms.run`，`docker.io` 直连）、`GOPROXY`、`GOSUMDB`、`GITHUB_RELEASE_PROXY_PREFIX`、`ALPINE_MIRROR`。Go 变量保留用户配置；构建和独立 runc 下载默认使用 `https://gh-proxy.org/`，显式空前缀直连。Alpine 默认清华源，GitHub Actions 通过公共 env 对全部 job 显式设置官方源。

Ansible 打包使用 `DEBIAN_MIRROR`、`DEBIAN_SECURITY_MIRROR`、`DOCKER_STATIC_MIRROR`、`ROCKY_MIRROR`、`ROCKY_FALLBACK_MIRROR`。Lima 镜像使用 `LIMA_ROCKY_IMAGE_BASE_URL`、`LIMA_UBUNTU_IMAGE_BASE_URL`。这些源基地址不能设为空值，修改源不关闭摘要、签名或 TLS 检查。

`BMC_RUNC_CACHE_DIR` 指定 runc 私有缓存，下载脚本默认 `${XDG_CACHE_HOME:-$HOME/.cache}/bmc/runc`；macOS 集成测试默认用 Docker 卷 `bmc-runc-cache`，容器内为 `/tmp/runc-cache`。缓存绑定版本、架构和下载来源，命中时仍检查摘要；离线命中沿用首次获取时的信任策略。`BMC_IMAGE_CACHE_DIR` 指定集成镜像归档缓存。Lima 源变量只在 `limacli.sh` 入口生效。变量默认值、命令示例和性能计时范围见 [中文说明](README_zh.md#下载源配置)。修改后的本地和 CI 10 秒目标尚未完成验收。

## License

Apache License 2.0. See [LICENSE](LICENSE).

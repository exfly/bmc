# AGNETS.md

[bmc](https://github.com/exfly/bmc) 是基于 runc 的轻量级容器运行时环境。它允许您在不使用 dockerd 的情况下以 tar 格式运行 Docker 镜像。该项目的主要目标是为离线软件安装和运行提供便利，满足开发和运维的需求。

## 特点

- 以 tar 格式运行 Docker 镜像，无需使用 dockerd。
- 支持自定义环境变量和数据目录。
- 基于 Docker 和 Linux 命名空间，不需要严格的网络隔离。
- 轻量级镜像和小的运行时环境，具有在资源消耗和镜像大小方面的优势。

## 技术栈

golang runc bash

### 注意

- 禁止使用 lang not in (golang, bash)

## Quality Gate

- bash scripts/test_test.sh && bash scripts/run_test.sh && bash scripts/test-integration_test.sh
- bash scripts/test.sh
- bash scripts/test-integration.sh

## 完成条件

- Quality Gate 通过
- 创建 mr 并确保 ci 通过

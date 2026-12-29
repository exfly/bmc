package bmc

// Version 保留变量以支持构建时通过 -ldflags -X 注入版本。
var Version = "dev" //nolint:gochecknoglobals // 构建流程依赖 -ldflags -X，不能改为常量。

variable "GO_VERSION" {
  default = ""
  validation {
    condition = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", GO_VERSION))
    error_message = "GO_VERSION must be a full Go version; use bash scripts/build.sh"
  }
}

variable "DOCKER_REGISTRY" {
  default = "docker.1ms.run"
}

variable "GOPROXY" {
  default = "https://goproxy.cn,direct"
}

variable "GOSUMDB" {
  default = "sum.golang.google.cn"
}

variable "GITHUB_RELEASE_PROXY_PREFIX" {
  default = "https://gh-proxy.org/"
}

variable "ALPINE_MIRROR" {
  default = "https://mirrors.tuna.tsinghua.edu.cn/alpine"
  validation {
    condition = ALPINE_MIRROR != ""
    error_message = "ALPINE_MIRROR must not be empty"
  }
}

variable "BUILDKIT_CACHE_SCOPE" {
  default = ""
}

variable "VERSION" {
  default = "dev"
}

group "default" {
  targets = ["build-amd64", "build-arm64"]
}

target "binary" {
  context    = "."
  dockerfile = "Dockerfile"
  target     = "binary"
  args = {
    VERSION = VERSION
    GO_VERSION = GO_VERSION
    GOPROXY = GOPROXY
    GOSUMDB = GOSUMDB
    GITHUB_RELEASE_PROXY_PREFIX = GITHUB_RELEASE_PROXY_PREFIX
    ALPINE_MIRROR = ALPINE_MIRROR
    DOCKER_REGISTRY = trim(DOCKER_REGISTRY != "" ? DOCKER_REGISTRY : "docker.1ms.run", "/")
  }
  output = ["type=local,dest=."]
}

target "build-amd64" {
  inherits  = ["binary"]
  platforms = ["linux/amd64"]
  cache-from = BUILDKIT_CACHE_SCOPE != "" ? ["type=gha,scope=${BUILDKIT_CACHE_SCOPE}-amd64"] : []
  cache-to = BUILDKIT_CACHE_SCOPE != "" ? ["type=gha,scope=${BUILDKIT_CACHE_SCOPE}-amd64,mode=max"] : []
}

target "build-arm64" {
  inherits  = ["binary"]
  platforms = ["linux/arm64"]
  cache-from = BUILDKIT_CACHE_SCOPE != "" ? ["type=gha,scope=${BUILDKIT_CACHE_SCOPE}-arm64"] : []
  cache-to = BUILDKIT_CACHE_SCOPE != "" ? ["type=gha,scope=${BUILDKIT_CACHE_SCOPE}-arm64,mode=max"] : []
}

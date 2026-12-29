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
    DOCKER_REGISTRY = DOCKER_REGISTRY != "" ? DOCKER_REGISTRY : "docker.1ms.run"
  }
  output = ["type=local,dest=."]
}

target "build-amd64" {
  inherits  = ["binary"]
  platforms = ["linux/amd64"]
}

target "build-arm64" {
  inherits  = ["binary"]
  platforms = ["linux/arm64"]
}

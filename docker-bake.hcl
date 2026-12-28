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

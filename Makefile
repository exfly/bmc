SHELL := /bin/bash

export GO111MODULE=on
export GOPROXY ?= https://goproxy.cn,direct
export GOSUMDB ?= sum.golang.google.cn
export GITHUB_RELEASE_PROXY_PREFIX ?= https://gh-proxy.org/
export ALPINE_MIRROR ?= https://mirrors.tuna.tsinghua.edu.cn/alpine
export GOPRIVATE=github.com/exfly
export GONOPROXY=github.com/exfly

export CGO_ENABLED := 0
export CI_COMMIT_SHA=$(shell git log -1 --pretty=%H)
export CI_COMMIT_REF_NAME=$(shell git branch --show-current)
export VERSION=${CI_COMMIT_REF_NAME}-$(shell echo ${CI_COMMIT_SHA} | cut -c 1-8)


.PHONY: generate
generate:
	go generate -v ./...

.PHONY: build
build:
	mkdir -p bin
	GOOS=linux go build -x -o bin/bmc-Linux -ldflags "-X github.com/exfly/bmc.Version=${VERSION}" cmd/bmc/main.go
	GOOS=darwin go build -x -o bin/bmc-Darwin -ldflags "-X github.com/exfly/bmc.Version=${VERSION}" cmd/bmc/main.go

.PHONY: release
release:
	@test -n "$${ALPINE_MIRROR}" || { printf 'ALPINE_MIRROR 不能为空\n' >&2; exit 1; }
	registry="$${DOCKER_REGISTRY:-docker.1ms.run}"; while [[ "$$registry" == */ ]]; do registry=$${registry%/}; done; \
	docker build --build-arg "GOPROXY=$${GOPROXY}" --build-arg "GOSUMDB=$${GOSUMDB}" --build-arg "GITHUB_RELEASE_PROXY_PREFIX=$${GITHUB_RELEASE_PROXY_PREFIX}" --build-arg "ALPINE_MIRROR=$${ALPINE_MIRROR}" -t exfly/bmc:dev --build-arg DOCKER_REGISTRY="$$registry" --build-arg GO_VERSION="$$(awk '$$1 == "go" { print $$2 }' go.mod)" --build-arg VERSION=${VERSION} .
	registry="$${DOCKER_REGISTRY:-docker.1ms.run}"; while [[ "$$registry" == */ ]]; do registry=$${registry%/}; done; \
	docker build -t exfly/skopeo:dev -f Dockerfile.example --build-arg DOCKER_REGISTRY="$$registry" --build-arg "ALPINE_MIRROR=$${ALPINE_MIRROR}" --build-arg VERSION=${VERSION} .

.PHONY: builddemoimg
builddemoimg:
	registry="$${DOCKER_REGISTRY:-docker.1ms.run}"; while [[ "$$registry" == */ ]]; do registry=$${registry%/}; done; \
	docker build --squash -t tmp:dev -f Dockerfile.example --build-arg DOCKER_REGISTRY="$$registry" --build-arg "ALPINE_MIRROR=$${ALPINE_MIRROR}" . && docker save -o tmp/tmp.tar tmp:dev
	#Then run in vm: /vagrant/bin/bmc-Linux run --network=host /vagrant/tmp/tmp.tar

.PHONY: build-amd64
build-amd64:
	bash scripts/build.sh build-amd64

.PHONY: bake
bake:
	bash scripts/build.sh

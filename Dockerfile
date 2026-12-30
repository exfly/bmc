# syntax=docker/dockerfile:1
# docker.io/docker/dockerfile:1

ARG GO_VERSION
ARG DOCKER_REGISTRY=docker.1ms.run
FROM --platform=$BUILDPLATFORM ${DOCKER_REGISTRY}/library/golang:${GO_VERSION}-alpine AS build

WORKDIR /app

COPY go.mod go.sum ./

RUN env \
	GOSUMDB=sum.golang.google.cn \
	GOPROXY=https://goproxy.cn,direct \
	go mod download -x

COPY . .
ARG TARGETOS
ARG TARGETARCH
ARG VERSION=dev
ARG GITHUB_RELEASE_PROXY_PREFIX=https://gh-proxy.org/

RUN apk add --no-cache bash curl \
	&& rm -rf bin \
	&& GITHUB_RELEASE_PROXY_PREFIX=${GITHUB_RELEASE_PROXY_PREFIX} bash scripts/download-runc.sh "${TARGETARCH}"
RUN env \
	GO111MODULE=on \
	CGO_ENABLED=0 \
	GOOS=${TARGETOS} \
	GOARCH=${TARGETARCH} \
	go build -o /bin/bmc -ldflags "-X github.com/exfly/bmc.Version=${VERSION}" cmd/bmc/main.go
RUN mkdir -p /out && cp /bin/bmc /out/bmc-${TARGETARCH}

FROM scratch AS binary
COPY --from=build /out/ /

FROM alpine:edge
COPY --from=build /bin/bmc /bin/bmc

# syntax=docker/dockerfile:1
# docker.io/docker/dockerfile:1

ARG GO_VERSION
FROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-alpine AS build

WORKDIR /app

COPY go.mod go.sum ./

RUN env \
	GOSUMDB=sum.golang.google.cn \
	GOPROXY=https://goproxy.io,direct \
	go mod download -x

COPY . .
ARG TARGETOS
ARG TARGETARCH
ARG RUNC_VERSION=v1.6.1
ARG VERSION=dev
RUN apk add --no-cache curl \
	&& mkdir -p bin \
	&& case "${RUNC_VERSION}/${TARGETARCH}" in \
		v1.6.1/amd64) checksum=6365b6142b042ad76e8bee7e9d2e55713f6ff67e7a764590257fc70b1a63fac8 ;; \
		v1.6.1/arm64) checksum=ee5749fa3e7478e8579c4c74db8d83f1a3636ce89f9527a83b573b468ab6eca5 ;; \
		*) printf 'Unsupported runtime version or architecture\n' >&2; exit 1 ;; \
	esac \
	&& curl --show-error --fail --location --output bin/runc \
		https://github.com/opencontainers/runc/releases/download/${RUNC_VERSION}/runc.${TARGETARCH} \
	&& printf '%s  bin/runc\n' "$checksum" | sha256sum -c -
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

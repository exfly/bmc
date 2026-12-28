# syntax=docker/dockerfile:1
# docker.io/docker/dockerfile:1

FROM --platform=$BUILDPLATFORM golang:1.20-alpine AS build

WORKDIR /app

COPY go.mod go.sum ./

RUN env \
	GOSUMDB=sum.golang.google.cn \
	GOPROXY=https://goproxy.io,direct \
	go mod download -x

COPY . .
ARG TARGETOS
ARG TARGETARCH
ARG RUNC_VERSION=v1.1.3
ARG VERSION=dev
RUN apk add --no-cache curl \
	&& mkdir -p bin \
	&& curl --show-error --fail --location --output bin/runc \
		https://github.com/opencontainers/runc/releases/download/${RUNC_VERSION}/runc.${TARGETARCH}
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

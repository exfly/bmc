ARG GO_VERSION
ARG DOCKER_REGISTRY=docker.1ms.run
ARG BMC_DOCKER_REGISTRY=${DOCKER_REGISTRY:-docker.1ms.run}
ARG BMC_DOCKER_REGISTRY=${BMC_DOCKER_REGISTRY%%//*}
FROM --platform=$BUILDPLATFORM ${BMC_DOCKER_REGISTRY%/}/library/golang:${GO_VERSION}-alpine AS build

WORKDIR /app

COPY go.mod go.sum ./

ARG GOPROXY=https://goproxy.cn,direct
ARG GOSUMDB=sum.golang.google.cn
ENV GOPROXY=${GOPROXY} GOSUMDB=${GOSUMDB}
RUN go mod download -x

COPY . .
ARG TARGETOS
ARG TARGETARCH
ARG VERSION=dev
ARG GITHUB_RELEASE_PROXY_PREFIX=https://gh-proxy.org/

ARG ALPINE_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/alpine
RUN test -n "$ALPINE_MIRROR" || { printf 'ALPINE_MIRROR 不能为空\n' >&2; exit 1; }; \
    mirror=${ALPINE_MIRROR%/}; export mirror; \
    awk '{ if (match($0, /^https?:\/\/dl-cdn[.]alpinelinux[.]org\/alpine/)) $0 = ENVIRON["mirror"] substr($0, RLENGTH + 1); print }' /etc/apk/repositories > /tmp/repositories \
    && mv /tmp/repositories /etc/apk/repositories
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

FROM ${BMC_DOCKER_REGISTRY%/}/library/alpine:edge
COPY --from=build /bin/bmc /bin/bmc

ARG DOCKER_REGISTRY=docker.1ms.run
FROM ${DOCKER_REGISTRY:-docker.1ms.run}/library/debian:13
ARG DEBIAN_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/debian
ARG DEBIAN_SECURITY_MIRROR=https://mirrors.tuna.tsinghua.edu.cn/debian-security
# 基础镜像没有 CA；先用指定镜像的 HTTP 仓库安装证书，APT 仍校验 GPG 签名，再切回 HTTPS。
RUN for variable in DEBIAN_MIRROR DEBIAN_SECURITY_MIRROR; do \
        case "$variable" in DEBIAN_MIRROR) mirror=$DEBIAN_MIRROR ;; *) mirror=$DEBIAN_SECURITY_MIRROR ;; esac; \
        printf '%s\n' "$mirror" | grep -Eq '^https://[a-zA-Z0-9][a-zA-Z0-9.:-]*(/[a-zA-Z0-9._~%+/-]*)?$' \
        && [ "$(printf '%s' "$mirror" | wc -l)" -eq 0 ] \
        || { echo "$variable 必须是非空 HTTPS 基地址" >&2; exit 1; }; \
    done; \
    main=$DEBIAN_MIRROR; security=$DEBIAN_SECURITY_MIRROR; \
    while [ "${main%/}" != "$main" ]; do main=${main%/}; done; \
    while [ "${security%/}" != "$security" ]; do security=${security%/}; done; \
    sed -i -e "s|https\{0,1\}://deb.debian.org/debian-security|http://${security#https://}|g" \
        -e "s|https\{0,1\}://deb.debian.org/debian\([ /]*$\)|http://${main#https://}\1|g" /etc/apt/sources.list.d/debian.sources \
    && apt-get update && apt-get install -y --no-install-recommends ca-certificates \
    && sed -i 's|^URIs: http://|URIs: https://|' /etc/apt/sources.list.d/debian.sources
RUN apt-get update \
    && apt-get install -y --no-install-recommends ansible-core openssh-client ca-certificates \
    && rm -rf /var/lib/apt/lists/*
ENV ANSIBLE_HOST_KEY_CHECKING=True ANSIBLE_LOCAL_TEMP=/tmp/ansible-local
WORKDIR /example
CMD ["ansible-playbook", "--help"]

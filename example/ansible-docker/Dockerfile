FROM debian:13
RUN apt-get update \
    && apt-get install -y --no-install-recommends ansible-core openssh-client ca-certificates \
    && rm -rf /var/lib/apt/lists/*
ENV ANSIBLE_HOST_KEY_CHECKING=True ANSIBLE_LOCAL_TEMP=/tmp/ansible-local
WORKDIR /example
CMD ["ansible-playbook", "--help"]

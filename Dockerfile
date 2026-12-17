# syntax=docker/dockerfile:1
#
# webdev-env — a generic, project-agnostic web-service dev environment for
# running Claude Code inside a Portainer-managed container.
#
# The image deliberately ships NO language runtimes (no Python, no Node).
# Claude Code installs what each project needs, into the persisted home
# volume, using mise (toolchains) or the apt manifest (system packages).
# See README.md.

FROM debian:trixie-slim

ARG DEV_USER=dev
ARG DEV_UID=1000
ARG DEV_GID=1000
ARG MISE_VERSION=

LABEL org.opencontainers.image.title="webdev-env" \
      org.opencontainers.image.description="Generic web-service dev environment for Claude Code with Remote Control, persisted home and BuildKit release builds" \
      org.opencontainers.image.licenses="MIT"

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8

# Base tooling only: shell, git, ssh, tmux, search, archives, diagnostics.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates curl wget gnupg \
      git git-lfs openssh-client openssh-server \
      sudo tmux less nano jq ripgrep fd-find \
      zip unzip xz-utils bzip2 \
      procps lsof iproute2 iputils-ping dnsutils \
      tini tzdata locales iptables \
 && rm -rf /var/lib/apt/lists/*

# Docker CLI + buildx + compose plugins (client only; there is no daemon in
# this container — builds go to the BuildKit sidecar) and GitHub CLI.
RUN install -m 0755 -d /etc/apt/keyrings \
 && curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc \
 && chmod a+r /etc/apt/keyrings/docker.asc \
 && . /etc/os-release \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${VERSION_CODENAME} stable" \
      > /etc/apt/sources.list.d/docker.list \
 && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/githubcli.gpg \
 && chmod a+r /etc/apt/keyrings/githubcli.gpg \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      docker-ce-cli docker-buildx-plugin docker-compose-plugin gh \
 && rm -rf /var/lib/apt/lists/*

# mise: the toolchain manager Claude uses for Python/Node/etc. The binary
# lives in the image; everything it installs lives in the persisted home.
RUN [ -n "$MISE_VERSION" ] || unset MISE_VERSION; curl -fsSL https://mise.run | MISE_INSTALL_PATH=/usr/local/bin/mise sh \
 && mise --version

# Non-root dev user with passwordless sudo (needed so Claude can apt-install;
# the container is unprivileged, so sudo here is root-in-container only).
RUN groupadd --gid ${DEV_GID} ${DEV_USER} \
 && useradd --uid ${DEV_UID} --gid ${DEV_GID} --create-home --shell /bin/bash ${DEV_USER} \
 && echo "${DEV_USER} ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/${DEV_USER} \
 && chmod 0440 /etc/sudoers.d/${DEV_USER} \
 && mkdir -p /workspace /run/sshd \
 && chown ${DEV_USER}:${DEV_USER} /workspace

COPY rootfs/ /
RUN chmod 0755 /usr/local/bin/devenv /usr/local/bin/devenv-entrypoint /usr/local/bin/devenv-claude-loop /usr/local/bin/devenv-backup /usr/local/bin/devenv-netguard /usr/local/bin/devenv-git-credential \
 && rm -f /etc/ssh/ssh_host_* \
 && echo '[ -r /etc/profile.d/devenv.sh ] && . /etc/profile.d/devenv.sh' >> /etc/bash.bashrc

ENV DEV_USER=${DEV_USER} \
    WORKSPACE=/workspace

WORKDIR /workspace
EXPOSE 2222

HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
  CMD bash -c 'exec 3<>/dev/tcp/127.0.0.1/2222' || exit 1

ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/devenv-entrypoint"]

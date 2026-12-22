# syntax=docker/dockerfile:1
# dev-agent-dock: dsh + opencode (behind gateway) + code-server in one container.
# Which agents run is decided at boot by ENABLE_* in .env (entrypoint +
# supervisord autostart). Versions come from .env via compose build args.
ARG BASE_IMAGE=node:26-bookworm-slim
FROM ${BASE_IMAGE}

ENV LANG=C.UTF-8 TZ=Europe/Athens EDITOR=vim \
     SSH_AUTH_SOCK=/tmp/ssh-agent/auth.sock \
     DSH_HOME=/home/agent/.dsh \
     NARB_NATIVE_CACHE_DIR=/home/agent/.cache/narb \
     ENABLE_OPENCODE=true \
     ENABLE_DSH=false \
     ENABLE_CODE_SERVER=false \
     GH_NO_UPDATE_NOTIFIER=1

# build-essential + python3: dsh compiles node-pty on install. socat publishes
# dsh (127.0.0.1:3081 -> 0.0.0.0:3080); util-linux provides runuser.
RUN apt-get update \
     && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
     build-essential python3 ca-certificates curl git nano jq ripgrep fd-find unzip \
     openssh-client sudo supervisor socat vim less openssl procps tzdata util-linux \
     && ln -sf /usr/bin/fdfind /usr/local/bin/fd \
     && rm -rf /var/lib/apt/lists/*

# Agent user with passwordless sudo: containers are per-instance and the agent
# works on its own workspace; this matches both predecessor images.
RUN userdel -r node 2>/dev/null; groupdel node 2>/dev/null; \
     useradd --create-home --uid 1000 --user-group --shell /bin/bash agent \
     && mkdir -p /tmp/ssh-agent /run/supervisor /workspace \
     && chown agent:agent /tmp/ssh-agent /workspace \
     && echo 'agent ALL=(ALL:ALL) NOPASSWD: ALL' > /etc/sudoers.d/agent \
     && chmod 440 /etc/sudoers.d/agent

# code-server stays in the image; ENABLE_CODE_SERVER decides if it runs.
ARG CODE_SERVER_VERSION=4.150.0
RUN CS_ARCH="$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')" \
     && curl -fsSL "https://github.com/coder/code-server/releases/download/v${CODE_SERVER_VERSION}/code-server-${CODE_SERVER_VERSION}-linux-${CS_ARCH}.tar.gz" \
     -o /tmp/cs.tgz \
     && mkdir -p /usr/local/lib/code-server \
     && tar -xzf /tmp/cs.tgz -C /usr/local/lib/code-server --strip-components=1 \
     && ln -sfn /usr/local/lib/code-server/bin/code-server /usr/local/bin/code-server \
     && rm -f /tmp/cs.tgz

# GitHub CLI, for gh commands inside the container. gh reads GH_TOKEN, which
# compose/entrypoint resolve from FETCH_GITHUB_TOKEN / GH_TOKEN / GITHUB_TOKEN.
ARG GH_VERSION=2.107.0
RUN GH_ARCH="$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')" \
     && curl -fsSL "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${GH_ARCH}.tar.gz" \
     -o /tmp/gh.tgz \
     && mkdir -p /usr/local/lib/gh \
     && tar -xzf /tmp/gh.tgz -C /usr/local/lib/gh --strip-components=1 \
     && ln -sfn /usr/local/lib/gh/bin/gh /usr/local/bin/gh \
     && gh --version \
     && rm -f /tmp/gh.tgz

# V2 CLI lives in @opencode/cli. The legacy `opencode-ai` npm package stops at
# 1.19.6 and cannot reach the Go provider API (stable x-opencode-session header).
# DSH_VERSION is pinned (in .env, mirrored here): a cached `latest` layer
# would otherwise never refresh on rebuild. Bump deliberately in .env.
ARG OPENCODE_VERSION=2.5.1
ARG DSH_VERSION=0.3.0-rc.4
ARG MCP_SEARXNG_VERSION=2
RUN npm install -g --no-fund --no-audit pnpm \
     "@deepseek-ai/dsh@${DSH_VERSION}" "@opencode/cli@${OPENCODE_VERSION}" \
     "mcp-searxng@${MCP_SEARXNG_VERSION}" \
     && dsh --version && opencode --version

# dsh native binding: install the platform package if npm skipped it, prove it loads
RUN DSH_NM="$(npm root -g)/@deepseek-ai/dsh/node_modules" \
     && PKG="node-addon-require-builtin-linux-$(node -p 'process.arch')-gnu" \
     && { ls "$DSH_NM/$PKG"/prebuilt/*.node >/dev/null 2>&1 || \
     ( cd "$(npm root -g)/@deepseek-ai/dsh" \
     && npm install --no-save --no-fund --no-audit "$PKG" && rm -f package-lock.json ); } \
     && node -e "require('$DSH_NM/node-addon-require-builtin')"

COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY scripts/fetch-repo /usr/local/bin/fetch-repo
COPY scripts/git-askpass /usr/local/bin/git-askpass
COPY scripts/opencode-config /usr/local/bin/opencode-config
COPY scripts/model-key-check /usr/local/bin/model-key-check
COPY scripts/opencode-gateway /usr/local/bin/opencode-gateway
COPY scripts/migrate-opencode.py /usr/local/bin/migrate-opencode.py
COPY config/supervisord.conf /etc/supervisor/supervisord.conf
RUN chmod 755 /usr/local/bin/entrypoint.sh /usr/local/bin/fetch-repo \
     /usr/local/bin/git-askpass /usr/local/bin/opencode-config \
     /usr/local/bin/model-key-check /usr/local/bin/opencode-gateway \
     /usr/local/bin/migrate-opencode.py

# Internal published ports: dsh socat 3080, opencode gateway 4096, code-server 8443.
EXPOSE 3080 4096 8443
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]

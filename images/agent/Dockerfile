# syntax=docker/dockerfile:1.7
#
# The KataBrain agent: OpenClaw's gateway with the Gbrain thin client at the
# release the brain runs, taken from the client layer (images/client) the way
# integrations/openclaw tells any OpenClaw to. The client layer's build runs
# Gbrain's thin-client suite and the KataBrain probes at the pinned commit.
# OpenClaw runs directly, with no wrapper around it
# (docs/adr/0002-openclaw-without-alphaclaw.md).
# Build with scripts/build-image.sh agent or ./kb up, which pass the pins from
# versions.env and the `client` (the client layer's /opt/katabrain) and
# `shared` (images/shared) build contexts. No ARG has a default.

# Global ARGs: Docker resolves only these in FROM lines. An ARG declared after a
# FROM is scoped to that stage and would expand to an empty digest there.
ARG NODE_VERSION
ARG NODE_DIGEST

FROM node:${NODE_VERSION}-slim@${NODE_DIGEST}

ARG GBRAIN_VERSION
ARG GBRAIN_COMMIT
ARG OPENCLAW_VERSION
ARG GOG_VERSION
ARG GOG_SHA256_AMD64
ARG GOG_SHA256_ARM64

LABEL org.opencontainers.image.title="KataBrain agent (OpenClaw)" \
      org.opencontainers.image.source="https://github.com/katabrainhub/katabrain" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${OPENCLAW_VERSION}" \
      io.katabrain.openclaw.version="${OPENCLAW_VERSION}" \
      io.katabrain.gbrain.version="${GBRAIN_VERSION}" \
      io.katabrain.gbrain.revision="${GBRAIN_COMMIT}"

# Same package set as the production image this was ported from, recommends
# included; trimming it is a separate change with its own verification.
# hadolint ignore=DL3015
RUN apt-get update \
    && apt-get install -y git curl procps python3 make g++ cron tini \
    && rm -rf /var/lib/apt/lists/*

# gog, the Google Workspace CLI behind OpenClaw's gog skill (Gmail, Calendar,
# Drive). Checked against its release digest and installed root-owned, so the
# agent runs it and cannot change it.
RUN test -n "${GOG_VERSION}" && test -n "${GOG_SHA256_AMD64}" && test -n "${GOG_SHA256_ARM64}" \
    && arch="$(dpkg --print-architecture)" \
    && case "$arch" in \
         amd64) sum="${GOG_SHA256_AMD64}" ;; \
         arm64) sum="${GOG_SHA256_ARM64}" ;; \
         *) echo "no gog build for $arch" >&2; exit 1 ;; \
       esac \
    && mkdir /tmp/gog \
    && curl -fsSL -o /tmp/gog/gog.tar.gz \
         "https://github.com/steipete/gogcli/releases/download/v${GOG_VERSION}/gogcli_${GOG_VERSION}_linux_${arch}.tar.gz" \
    && printf '%s  %s\n' "$sum" /tmp/gog/gog.tar.gz > /tmp/gog/sha256 \
    && sha256sum -c /tmp/gog/sha256 \
    && tar -xzf /tmp/gog/gog.tar.gz -C /tmp/gog \
    && install -o root -g root -m 0755 /tmp/gog/gog /usr/local/bin/gog \
    && rm -rf /tmp/gog \
    && gog --version

WORKDIR /app

# The lockfile pins OpenClaw's whole tree; the build then asserts the version
# matches versions.env, because every official OpenClaw plugin must be
# installed at the gateway's exact version.
COPY package.json package-lock.json ./
RUN test -n "${OPENCLAW_VERSION}" \
    && npm ci --omit=dev \
    && npm cache clean --force \
    && node -e ' \
      const o = require("/app/node_modules/openclaw/package.json").version; \
      if (o !== process.argv[1]) { \
        console.error(`installed openclaw ${o}, versions.env pins ${process.argv[1]}`); \
        process.exit(1); \
      }' "${OPENCLAW_VERSION}"

# The brain URL and the agent's OAuth client come from the environment at run
# time; nothing about a deployment is baked in. OpenClaw's state is on the
# volume (/data/.openclaw) for every openclaw command, the gateway's and a
# bare one in a `docker compose exec` shell alike; gog keeps its sign-in in
# /data/.config/gogcli, beside it and outside the synced repository.
ENV PATH="/app/node_modules/.bin:$PATH" \
    GBRAIN_HOME=/data \
    OPENCLAW_HOME=/data \
    OPENCLAW_STATE_DIR=/data/.openclaw \
    OPENCLAW_CONFIG_PATH=/data/.openclaw/openclaw.json \
    OPENCLAW_WORKSPACE=/data/.openclaw/workspace \
    GOG_CONFIG_DIR=/data/.config/gogcli \
    GBRAIN_VERSION=${GBRAIN_VERSION} \
    GBRAIN_REVISION=${GBRAIN_COMMIT} \
    OPENCLAW_VERSION=${OPENCLAW_VERSION}

# The thin client is one compiled file. It keeps the path the exec allowlist and
# the workspace files name, as a regular file: an allowlist matches the path
# it runs, not a symlink's target.
# hadolint ignore=DL3022
COPY --from=client /opt/katabrain/bin/gbrain-thin /opt/gbrain/bin/gbrain
# hadolint ignore=DL3022
COPY --from=client /opt/katabrain/VERSION /opt/gbrain/VERSION
# hadolint ignore=DL3022
COPY --from=client /opt/katabrain/lib/brain-relay.js /usr/local/lib/katabrain/brain-relay.js
RUN ln -s /opt/gbrain/bin/gbrain /usr/local/bin/gbrain \
    && test "$(gbrain --version)" = "gbrain ${GBRAIN_VERSION}" \
    && grep -qx "commit ${GBRAIN_COMMIT}" /opt/gbrain/VERSION \
    && mkdir -p /data

# The agent runs as this user (docs/adr/0001-agent-privileges.md): uid 1001,
# not the image's node (1000), so "owned by the agent" means one thing. /data
# is its, so an empty volume starts that way; the entrypoint hands over an
# older one.
RUN groupadd --gid 1001 agent \
    && useradd --uid 1001 --gid 1001 --create-home --home-dir /home/agent --shell /usr/sbin/nologin agent \
    && chown agent:agent /data

COPY entrypoint.sh /usr/local/bin/katabrain-entrypoint
COPY selfcheck.sh /usr/local/bin/agent-selfcheck
COPY finish.sh /usr/local/bin/katabrain-agent-finish
COPY pair.sh /usr/local/bin/katabrain-agent-pair
COPY onboard.sh /usr/local/bin/katabrain-agent-onboard
COPY sync.sh /usr/local/bin/katabrain-agent-sync
COPY gog.sh /usr/local/bin/katabrain-gog
COPY versions.sh /usr/local/bin/katabrain-agent-versions
COPY openclaw.sh /usr/local/bin/katabrain-openclaw
COPY as-agent.sh /usr/local/lib/katabrain/as-agent.sh
COPY spend.sh /usr/local/bin/katabrain-agent-spend
# `shared` is a named build context (images/shared), like `probe`.
# hadolint ignore=DL3022
COPY --from=shared secrets.sh /usr/local/lib/katabrain/secrets.sh
# The reviewed memory contract and skills `kb agent finish` installs into the
# OpenClaw workspace, rendered with this image's thin-client path. They live in
# the image, so an agent always gets the copy that matches its release.
# hadolint ignore=DL3022
COPY --from=shared openclaw-workspace/ /opt/katabrain/workspace/
# hadolint ignore=DL3022
COPY --from=shared openclaw-workspace.history /usr/local/lib/katabrain/workspace.history
RUN find /opt/katabrain/workspace -type f -exec sed -i 's#{{GBRAIN}}#/opt/gbrain/bin/gbrain#g' {} + \
    && ! grep -rq '{{GBRAIN}}' /opt/katabrain/workspace
RUN chmod 0755 /usr/local/bin/katabrain-entrypoint /usr/local/bin/agent-selfcheck \
       /usr/local/bin/katabrain-agent-finish /usr/local/bin/katabrain-agent-pair \
       /usr/local/bin/katabrain-agent-onboard /usr/local/bin/katabrain-agent-sync \
       /usr/local/bin/katabrain-gog /usr/local/bin/katabrain-agent-versions \
       /usr/local/bin/katabrain-openclaw /usr/local/bin/katabrain-agent-spend \
    && chmod 0644 /usr/local/lib/katabrain/secrets.sh /usr/local/lib/katabrain/brain-relay.js \
       /usr/local/lib/katabrain/as-agent.sh \
       /usr/local/lib/katabrain/workspace.history \
    && for f in katabrain-entrypoint agent-selfcheck katabrain-agent-finish katabrain-agent-pair \
         katabrain-agent-onboard katabrain-agent-sync katabrain-gog katabrain-agent-versions \
         katabrain-openclaw katabrain-agent-spend; do bash -n "/usr/local/bin/$f"; done \
    && node --check /usr/local/lib/katabrain/brain-relay.js \
    && bash -n /usr/local/lib/katabrain/as-agent.sh

WORKDIR /app
# The gateway: the Control UI, the API, the WebSocket the phone app uses.
EXPOSE 18789

# tini stays PID 1; the entrypoint execs CMD, so the gateway remains the
# supervised process (Docker restarts the container when it exits) and
# remains overridable at run time.
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/katabrain-entrypoint"]
CMD ["katabrain-openclaw", "gateway", "run"]

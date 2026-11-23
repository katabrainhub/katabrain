# syntax=docker/dockerfile:1.7
#
# The KataBrain agent: AlphaClaw (OpenClaw) with the Gbrain thin client at the
# release the brain runs. Build with scripts/build-image.sh agent or ./kb up,
# which pass the pins from versions.env and the `probe`
# (clients/katabrain-memory/tests) and `shared` (images/shared) build contexts.
# No ARG has a default.

# Global ARGs: Docker resolves only these in FROM lines. An ARG declared after a
# FROM is scoped to that stage and would expand to an empty digest there.
ARG BUN_VERSION
ARG BUN_DIGEST
ARG NODE_VERSION
ARG NODE_DIGEST

FROM oven/bun:${BUN_VERSION}-slim@${BUN_DIGEST} AS gbrain-builder

# pipefail: `git archive | tar` below must fail the build if git fails.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ARG GBRAIN_VERSION
ARG GBRAIN_COMMIT

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
       ca-certificates \
       git \
       tar \
    && rm -rf /var/lib/apt/lists/*

# The client is the pristine pinned tree. Gbrain's thin-client suite and the
# KataBrain probes run here, so an image whose client would ask for a local
# database cannot be built. The probe is copied in untracked, so `git archive`
# leaves it out of the runtime tree.
RUN test -n "${GBRAIN_VERSION}" && test -n "${GBRAIN_COMMIT}" \
    && git clone --no-checkout https://github.com/garrytan/gbrain.git /opt/gbrain-src \
    && git -C /opt/gbrain-src checkout --detach "${GBRAIN_COMMIT}" \
    && test "$(git -C /opt/gbrain-src rev-parse HEAD)" = "${GBRAIN_COMMIT}" \
    && test "$(bun -e 'console.log(require("/opt/gbrain-src/package.json").version)')" = "${GBRAIN_VERSION}"

# `probe` is a named build context (clients/katabrain-memory/tests), not a stage.
# hadolint ignore=DL3022
COPY --from=probe thin-client-probe.test.ts /opt/gbrain-src/test/katabrain-thin-client-probe.test.ts

WORKDIR /opt/gbrain-src
RUN bun install --frozen-lockfile \
    && bun test --timeout 15000 \
       test/cli-dispatch-thin-client.test.ts \
       test/katabrain-thin-client-probe.test.ts \
    && bun run build \
    && mkdir -p /opt/gbrain-runtime/bin \
    && git archive "$(git write-tree)" | tar -x -C /opt/gbrain-runtime \
    && cp /opt/gbrain-src/bin/gbrain /opt/gbrain-runtime/bin/gbrain \
    && /opt/gbrain-runtime/bin/gbrain --version

FROM node:${NODE_VERSION}-slim@${NODE_DIGEST}

ARG GBRAIN_VERSION
ARG GBRAIN_COMMIT
ARG ALPHACLAW_VERSION
ARG OPENCLAW_VERSION

LABEL org.opencontainers.image.title="KataBrain agent (AlphaClaw)" \
      org.opencontainers.image.source="https://github.com/katabrainhub/katabrain" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${ALPHACLAW_VERSION}" \
      io.katabrain.openclaw.version="${OPENCLAW_VERSION}" \
      io.katabrain.gbrain.version="${GBRAIN_VERSION}" \
      io.katabrain.gbrain.revision="${GBRAIN_COMMIT}"

# Same package set as the production image this was ported from, recommends
# included; trimming it is a separate change with its own verification.
# hadolint ignore=DL3015
RUN apt-get update \
    && apt-get install -y git curl procps python3 make g++ cron tini \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# The lockfile pins AlphaClaw's whole tree, OpenClaw included; the build then
# asserts both versions match versions.env, because every official OpenClaw
# plugin must be installed at the gateway's exact version.
COPY package.json package-lock.json ./
RUN test -n "${ALPHACLAW_VERSION}" && test -n "${OPENCLAW_VERSION}" \
    && npm ci --omit=dev \
    && npm cache clean --force \
    && node -e ' \
      const fs = require("fs"); \
      const v = (p) => JSON.parse(fs.readFileSync(p, "utf8")).version; \
      const a = v("node_modules/@chrysb/alphaclaw/package.json"); \
      const o = v("node_modules/openclaw/package.json"); \
      if (a !== process.argv[1] || o !== process.argv[2]) { \
        console.error(`installed alphaclaw ${a} / openclaw ${o}, versions.env pins ${process.argv[1]} / ${process.argv[2]}`); \
        process.exit(1); \
      }' "${ALPHACLAW_VERSION}" "${OPENCLAW_VERSION}"

# The brain URL and the agent's OAuth client come from the environment at run
# time; nothing about a deployment is baked in.
ENV PATH="/app/node_modules/.bin:$PATH" \
    ALPHACLAW_ROOT_DIR=/data \
    GBRAIN_HOME=/data \
    OPENCLAW_WORKSPACE=/data/.openclaw/workspace \
    GBRAIN_VERSION=${GBRAIN_VERSION} \
    GBRAIN_REVISION=${GBRAIN_COMMIT} \
    OPENCLAW_VERSION=${OPENCLAW_VERSION}

COPY --from=gbrain-builder /opt/gbrain-runtime /opt/gbrain
WORKDIR /opt/gbrain
RUN ln -s /opt/gbrain/bin/gbrain /usr/local/bin/gbrain \
    && test "$(gbrain --version)" = "gbrain ${GBRAIN_VERSION}" \
    && ! grep -RFq 'KATABRAIN_PATCH' /opt/gbrain/src \
    && test ! -e /opt/gbrain/test/katabrain-thin-client-probe.test.ts \
    && gbrain skillpack list --json >/dev/null \
    && mkdir -p /data

COPY entrypoint.sh /usr/local/bin/katabrain-entrypoint
COPY selfcheck.sh /usr/local/bin/agent-selfcheck
COPY finish.sh /usr/local/bin/katabrain-agent-finish
COPY pair.sh /usr/local/bin/katabrain-agent-pair
COPY prepare.sh /usr/local/bin/katabrain-agent-prepare
COPY versions.sh /usr/local/bin/katabrain-agent-versions
COPY openclaw.sh /usr/local/bin/katabrain-openclaw
# `shared` is a named build context (images/shared), like `probe`.
# hadolint ignore=DL3022
COPY --from=shared secrets.sh /usr/local/lib/katabrain/secrets.sh
# hadolint ignore=DL3022
COPY --from=shared brain-relay.js /usr/local/lib/katabrain/brain-relay.js
COPY prepare-auth-store.mjs /usr/local/lib/katabrain/prepare-auth-store.mjs
# The reviewed memory contract and skills `kb agent finish` installs into the
# OpenClaw workspace, rendered with this image's thin-client path. They live in
# the image, so an agent always gets the copy that matches its release.
# hadolint ignore=DL3022
COPY --from=shared openclaw-workspace/ /opt/katabrain/workspace/
RUN find /opt/katabrain/workspace -type f -exec sed -i 's#{{GBRAIN}}#/opt/gbrain/bin/gbrain#g' {} + \
    && ! grep -rq '{{GBRAIN}}' /opt/katabrain/workspace
RUN chmod 0755 /usr/local/bin/katabrain-entrypoint /usr/local/bin/agent-selfcheck \
       /usr/local/bin/katabrain-agent-finish /usr/local/bin/katabrain-agent-pair \
       /usr/local/bin/katabrain-agent-prepare /usr/local/bin/katabrain-agent-versions \
       /usr/local/bin/katabrain-openclaw \
    && chmod 0644 /usr/local/lib/katabrain/secrets.sh /usr/local/lib/katabrain/brain-relay.js \
       /usr/local/lib/katabrain/prepare-auth-store.mjs \
    && for f in katabrain-entrypoint agent-selfcheck katabrain-agent-finish katabrain-agent-pair \
         katabrain-agent-prepare katabrain-agent-versions katabrain-openclaw; do bash -n "/usr/local/bin/$f"; done \
    && node --check /usr/local/lib/katabrain/prepare-auth-store.mjs \
    && node --check /usr/local/lib/katabrain/brain-relay.js

WORKDIR /app
EXPOSE 3000

# tini stays PID 1; the entrypoint execs CMD, so `alphaclaw start` remains the
# supervised process and remains overridable at run time.
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/katabrain-entrypoint"]
CMD ["alphaclaw", "start"]

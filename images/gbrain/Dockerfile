# syntax=docker/dockerfile:1.7
#
# The KataBrain brain: Gbrain's HTTP MCP server plus autopilot, at the pins in
# versions.env. Build with scripts/build-image.sh gbrain or ./kb up, which pass
# them and the `probe` and `shared` build contexts; every ARG below is required and has no
# default, so a second copy of a pin cannot exist here.

ARG BUN_VERSION
ARG BUN_DIGEST
FROM oven/bun:${BUN_VERSION}-slim@${BUN_DIGEST}

ARG GBRAIN_VERSION
ARG GBRAIN_COMMIT

LABEL org.opencontainers.image.title="KataBrain brain (Gbrain)" \
      org.opencontainers.image.source="https://github.com/katabrainhub/katabrain" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${GBRAIN_VERSION}" \
      org.opencontainers.image.revision="${GBRAIN_COMMIT}"

# Deployment-specific values (public URL, CORS origin, proxy trust, time zone,
# Git author) are set by compose, not baked in. GBRAIN_SOURCES_FILE is mounted
# read-only from the host: it is the allowlist of repositories this brain may
# clone and push to.
ENV GBRAIN_HOME=/data \
    GBRAIN_SOURCES_FILE=/etc/katabrain/sources.json \
    GBRAIN_SEARCH_MODE=conservative \
    GBRAIN_PUBLIC_URL=http://localhost:3131 \
    GBRAIN_GIT_AUTHOR_NAME="KataBrain" \
    GBRAIN_GIT_AUTHOR_EMAIL=katabrain@localhost \
    GBRAIN_AUTOPILOT_ENABLED=true \
    GBRAIN_AUTOPILOT_INTERVAL_SECONDS=3600 \
    TINI_SUBREAPER=1 \
    GBRAIN_VERSION=${GBRAIN_VERSION} \
    GBRAIN_REVISION=${GBRAIN_COMMIT} \
    TZ=UTC \
    PORT=3131

# The image stays root (the base image's user): the entrypoint must take
# ownership of a fresh /data volume, then drops to the bun user with gosu
# before anything long-lived starts.
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
       bash \
       ca-certificates \
       git \
       gosu \
       jq \
       tini \
       tzdata \
       util-linux \
    && rm -rf /var/lib/apt/lists/*

RUN test -n "${GBRAIN_VERSION}" && test -n "${GBRAIN_COMMIT}" \
    && git clone --no-checkout https://github.com/garrytan/gbrain.git /opt/gbrain \
    && git -C /opt/gbrain checkout --detach "${GBRAIN_COMMIT}" \
    && test "$(git -C /opt/gbrain rev-parse HEAD)" = "${GBRAIN_COMMIT}" \
    && test "$(bun -e 'console.log(require("/opt/gbrain/package.json").version)')" = "${GBRAIN_VERSION}"

WORKDIR /opt/gbrain
RUN bun install --frozen-lockfile

# Terminals use this image as their thin client (kb client add), so the build
# runs Gbrain's thin-client suite and the KataBrain probes, exactly as the agent
# image does. The probe is bind-mounted from the `probe` build context
# (clients/katabrain-memory/tests) and removed in the same step, so the tree
# stays pristine.
RUN --mount=type=bind,from=probe,target=/probe \
    cp /probe/thin-client-probe.test.ts test/katabrain-thin-client-probe.test.ts \
    && { bun test --timeout 15000 \
           test/cli-dispatch-thin-client.test.ts \
           test/katabrain-thin-client-probe.test.ts; \
         status=$?; } \
    && rm -f test/katabrain-thin-client-probe.test.ts \
    && exit "$status"

# `shared` is a named build context (images/shared), like `probe`.
# hadolint ignore=DL3022
COPY --from=shared secrets.sh /usr/local/lib/katabrain/secrets.sh
COPY entrypoint.sh /usr/local/bin/gbrain-entrypoint
COPY supervisor.sh /usr/local/bin/gbrain-supervisor
COPY gbrain-wrapper.sh /usr/local/bin/gbrain
COPY selfcheck.sh /usr/local/bin/gbrain-selfcheck
COPY activate-persistence.sh /usr/local/bin/gbrain-activate-persistence
COPY restamp.sh /usr/local/bin/gbrain-restamp
RUN chmod 0644 /usr/local/lib/katabrain/secrets.sh \
    && chmod 0755 \
      /usr/local/bin/gbrain \
      /usr/local/bin/gbrain-entrypoint \
      /usr/local/bin/gbrain-supervisor \
      /usr/local/bin/gbrain-selfcheck \
      /usr/local/bin/gbrain-activate-persistence \
      /usr/local/bin/gbrain-restamp \
    && bash -n /usr/local/bin/gbrain-restamp \
    && gbrain --version

EXPOSE 3131

ENTRYPOINT ["/usr/local/bin/gbrain-entrypoint"]

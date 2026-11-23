# syntax=docker/dockerfile:1.7
#
# The KataBrain client layer: Gbrain's thin client at the brain's exact
# release, compiled to one binary, with what an existing OpenClaw or AlphaClaw
# needs to use the brain. Nothing runs from this image; other images take its
# one directory:
#
#     COPY --from=ghcr.io/katabrainhub/katabrain-client:<gbrain version> /opt/katabrain /opt/katabrain
#
# The target image needs glibc and bash (every official OpenClaw and AlphaClaw
# image has both), and node for the brain relay. Build with
# scripts/build-image.sh client, which passes the pins and the `probe` and
# `shared` build contexts. No ARG has a default.

ARG BUN_VERSION
ARG BUN_DIGEST

FROM oven/bun:${BUN_VERSION}-slim@${BUN_DIGEST} AS build

# pipefail: a failing step in any pipeline below must fail the build.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ARG GBRAIN_VERSION
ARG GBRAIN_COMMIT

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
       ca-certificates \
       git \
    && rm -rf /var/lib/apt/lists/*

RUN test -n "${GBRAIN_VERSION}" && test -n "${GBRAIN_COMMIT}" \
    && git clone --no-checkout https://github.com/garrytan/gbrain.git /opt/gbrain-src \
    && git -C /opt/gbrain-src checkout --detach "${GBRAIN_COMMIT}" \
    && test "$(git -C /opt/gbrain-src rev-parse HEAD)" = "${GBRAIN_COMMIT}" \
    && test "$(bun -e 'console.log(require("/opt/gbrain-src/package.json").version)')" = "${GBRAIN_VERSION}"

# Gbrain's thin-client suite and the KataBrain probes on the pristine pinned
# tree, then the single-binary build. The probe is bind-mounted and removed in
# the same step, so it never reaches the binary.
WORKDIR /opt/gbrain-src
RUN --mount=type=bind,from=probe,target=/probe \
    bun install --frozen-lockfile \
    && cp /probe/thin-client-probe.test.ts test/katabrain-thin-client-probe.test.ts \
    && bun test --timeout 15000 \
       test/cli-dispatch-thin-client.test.ts \
       test/katabrain-thin-client-probe.test.ts \
    && rm -f test/katabrain-thin-client-probe.test.ts \
    && bun run build \
    && test "$(./bin/gbrain --version)" = "gbrain ${GBRAIN_VERSION}"

# `shared` is a named build context (images/shared), like `probe`.
# hadolint ignore=DL3022
COPY --from=shared brain-relay.js /tmp/katabrain/brain-relay.js
# hadolint ignore=DL3022
COPY --from=shared openclaw-workspace/ /opt/katabrain/workspace/
# hadolint ignore=DL3022
COPY --from=shared openclaw-workspace.history /tmp/katabrain/workspace.history
COPY gbrain verify.sh openclaw-setup.sh /tmp/katabrain/

RUN install -D -m 0755 bin/gbrain /opt/katabrain/bin/gbrain-thin \
    && install -m 0755 /tmp/katabrain/gbrain /opt/katabrain/bin/gbrain \
    && install -m 0755 /tmp/katabrain/verify.sh /opt/katabrain/bin/katabrain-verify \
    && install -m 0755 /tmp/katabrain/openclaw-setup.sh /opt/katabrain/bin/katabrain-openclaw-setup \
    && install -D -m 0644 /tmp/katabrain/brain-relay.js /opt/katabrain/lib/brain-relay.js \
    && install -m 0644 /tmp/katabrain/workspace.history /opt/katabrain/lib/workspace.history \
    && find /opt/katabrain/workspace -type f -exec sed -i 's#{{GBRAIN}}#/opt/katabrain/bin/gbrain#g' {} + \
    && ! grep -rq '{{GBRAIN}}' /opt/katabrain/workspace \
    && printf 'gbrain %s\ncommit %s\n' "${GBRAIN_VERSION}" "${GBRAIN_COMMIT}" > /opt/katabrain/VERSION \
    && for f in gbrain katabrain-verify katabrain-openclaw-setup; do bash -n "/opt/katabrain/bin/$f"; done \
    && chmod -R a+rX,go-w /opt/katabrain

FROM scratch

ARG GBRAIN_VERSION
ARG GBRAIN_COMMIT

LABEL org.opencontainers.image.title="KataBrain client layer (Gbrain thin client)" \
      org.opencontainers.image.description="COPY --from this image: /opt/katabrain holds Gbrain's thin client and the OpenClaw wiring for a KataBrain brain" \
      org.opencontainers.image.source="https://github.com/katabrainhub/katabrain" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${GBRAIN_VERSION}" \
      io.katabrain.gbrain.version="${GBRAIN_VERSION}" \
      io.katabrain.gbrain.revision="${GBRAIN_COMMIT}"

COPY --from=build /opt/katabrain /opt/katabrain

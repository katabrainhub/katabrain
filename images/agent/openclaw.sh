#!/usr/bin/env bash
#
# katabrain-openclaw: the openclaw CLI against the agent's persistent state on
# /data, as AlphaClaw runs it. A bare `openclaw` in a `docker compose exec`
# shell uses /root instead, and whatever it installs there is gone on the
# next restart.
#
#   ./kb openclaw plugins list        (or: ./kb compose exec agent katabrain-openclaw ...)

set -Eeuo pipefail

readonly OPENCLAW_DIR="/data/.openclaw"

# Commands that talk to the running gateway need its token, a Compose secret
# that a `docker compose exec` shell does not have. Only that one is loaded.
if [[ -z "${OPENCLAW_GATEWAY_TOKEN:-}" && -r /run/secrets/OPENCLAW_GATEWAY_TOKEN ]]; then
  OPENCLAW_GATEWAY_TOKEN="$(< /run/secrets/OPENCLAW_GATEWAY_TOKEN)"
  export OPENCLAW_GATEWAY_TOKEN
fi

exec env ALPHACLAW_ROOT_DIR=/data HOME=/data OPENCLAW_HOME=/data \
  OPENCLAW_CONFIG_PATH="$OPENCLAW_DIR/openclaw.json" OPENCLAW_STATE_DIR="$OPENCLAW_DIR" \
  XDG_CONFIG_HOME="$OPENCLAW_DIR" NODE_COMPILE_CACHE=/data/cache/openclaw-compile-cache \
  OPENCLAW_NO_RESPAWN=1 openclaw "$@"

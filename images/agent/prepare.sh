#!/usr/bin/env bash
#
# katabrain-agent-prepare: before AlphaClaw onboards, have OpenClaw create the
# main agent's credential store, so AlphaClaw writes the model key into it
# rather than into the legacy auth-profiles.json that OpenClaw 2026.10.2
# refuses (prepare-auth-store.mjs explains). `kb up` runs it once, before
# onboarding; it changes nothing when the store already exists.

set -Eeuo pipefail

# Started as root (a docker compose exec), this runs as the agent user instead.
if [[ -r /usr/local/lib/katabrain/as-agent.sh ]]; then
  # shellcheck source=as-agent.sh
  source /usr/local/lib/katabrain/as-agent.sh
  katabrain_as_agent "$0" "$@"
fi

readonly OPENCLAW_DIR="/data/.openclaw"

exec env ALPHACLAW_ROOT_DIR=/data HOME=/data OPENCLAW_HOME=/data \
  OPENCLAW_CONFIG_PATH="$OPENCLAW_DIR/openclaw.json" OPENCLAW_STATE_DIR="$OPENCLAW_DIR" \
  XDG_CONFIG_HOME="$OPENCLAW_DIR" NODE_COMPILE_CACHE=/data/cache/openclaw-compile-cache \
  OPENCLAW_NO_RESPAWN=1 node /usr/local/lib/katabrain/prepare-auth-store.mjs

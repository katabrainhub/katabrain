#!/usr/bin/env bash
#
# katabrain-openclaw: the openclaw CLI against the agent's persistent state on
# /data, with the credentials the gateway has. The container's command runs
# the gateway through it (`katabrain-openclaw gateway run`), and kb runs every
# other openclaw command through it, so both see the same state and keys.
#
#   ./kb openclaw plugins list        (or: ./kb compose exec agent katabrain-openclaw ...)

set -Eeuo pipefail

# Started as root (a docker compose exec), this runs as the agent user instead.
if [[ -r /usr/local/lib/katabrain/as-agent.sh ]]; then
  # shellcheck source=as-agent.sh
  source /usr/local/lib/katabrain/as-agent.sh
  katabrain_as_agent "$0" "$@"
fi

readonly OPENCLAW_DIR="/data/.openclaw"

# A `docker compose exec` shell starts from the image's environment, without
# what the entrypoint loaded: the gateway token, the model key, the agent's own
# keys (Compose secrets). Loaded here the same way, so a command that talks to
# the gateway or calls a provider (memory index embeds, infer transcribes)
# works from kb as it does in the gateway.
# shellcheck source=../shared/secrets.sh
source "${KATABRAIN_LIB_DIR:-/usr/local/lib/katabrain}/secrets.sh"
katabrain_load_secrets || exit 64
katabrain_load_agent_keys

# HOME=/data: what OpenClaw or a tool it runs keeps under ~ stays on the
# volume. OPENCLAW_NO_RESPAWN: the gateway restarts in place rather than
# forking a replacement tini would not supervise.
exec env HOME=/data OPENCLAW_HOME=/data \
  OPENCLAW_CONFIG_PATH="$OPENCLAW_DIR/openclaw.json" OPENCLAW_STATE_DIR="$OPENCLAW_DIR" \
  NODE_COMPILE_CACHE=/data/cache/openclaw-compile-cache \
  OPENCLAW_NO_RESPAWN=1 openclaw "$@"

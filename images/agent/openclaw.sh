#!/usr/bin/env bash
#
# katabrain-openclaw: the openclaw CLI against the agent's persistent state on
# /data, as AlphaClaw runs it. A bare `openclaw` in a `docker compose exec`
# shell uses /root instead, and whatever it installs there is gone on the
# next restart.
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

# Commands that talk to the running gateway need its token, a Compose secret
# that a `docker compose exec` shell does not have. Only that one is loaded.
if [[ -z "${OPENCLAW_GATEWAY_TOKEN:-}" && -r /run/secrets/OPENCLAW_GATEWAY_TOKEN ]]; then
  OPENCLAW_GATEWAY_TOKEN="$(< /run/secrets/OPENCLAW_GATEWAY_TOKEN)"
  export OPENCLAW_GATEWAY_TOKEN
fi

# Commands that call a model provider (memory index embeds, infer transcribes)
# need the provider keys the gateway has. AlphaClaw keeps them in /data/.env
# and hands them to the gateway; they are read here the way AlphaClaw reads
# them (KEY=value per line, the line trimmed, never run as shell). A variable
# already set wins, and none that changes how a program loads is taken.
env_file="${ALPHACLAW_ROOT_DIR:-/data}/.env"
if [[ -r "$env_file" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -n "$line" && "$line" != \#* && "$line" == *=* ]] || continue
    key="${line%%=*}"
    key="${key%"${key##*[![:space:]]}"}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ && -z "${!key+set}" ]] || continue
    case "$key" in LD_*|NODE_OPTIONS|NODE_PATH|BASH_ENV|ENV|PATH|IFS|PS4|SHELLOPTS) continue ;; esac
    export "$key=${line#*=}"
  done < "$env_file"
fi

exec env ALPHACLAW_ROOT_DIR=/data HOME=/data OPENCLAW_HOME=/data \
  OPENCLAW_CONFIG_PATH="$OPENCLAW_DIR/openclaw.json" OPENCLAW_STATE_DIR="$OPENCLAW_DIR" \
  XDG_CONFIG_HOME="$OPENCLAW_DIR" NODE_COMPILE_CACHE=/data/cache/openclaw-compile-cache \
  OPENCLAW_NO_RESPAWN=1 openclaw "$@"

#!/usr/bin/env bash
#
# katabrain-agent-onboard: sets up OpenClaw on an empty volume, with its own
# non-interactive onboarding. The entrypoint runs it on the first boot, before
# the gateway starts. It finishes by writing a marker; until then each boot
# resumes it (every step is safe to repeat), and afterwards it does nothing.
#
#   1. onboarding: the local gateway on the container's network (Docker
#      publishes it on this machine's loopback only), token auth, the
#      Anthropic key; credentials stay references to the environment, so
#      neither the key nor the gateway token is written to the volume;
#   2. the model kb setup chose (KATABRAIN_AGENT_MODEL);
#   3. Telegram, its bot token read from the Compose secret file, pairing
#      required, and no configuration writes from the chat;
#   4. the repository the hourly sync pushes (katabrain-agent-sync --init).
#
# Exit status: 0 done or already onboarded, 1 onboarding failed, 64 not set up.

set -Eeuo pipefail

# Started as root (a docker compose exec), this runs as the agent user instead.
if [[ -r /usr/local/lib/katabrain/as-agent.sh ]]; then
  # shellcheck source=as-agent.sh
  source /usr/local/lib/katabrain/as-agent.sh
  katabrain_as_agent "$0" "$@"
fi

readonly OPENCLAW_DIR="/data/.openclaw"
readonly WORKSPACE="$OPENCLAW_DIR/workspace"
readonly TELEGRAM_TOKEN_FILE="${KATABRAIN_TELEGRAM_TOKEN_FILE:-/run/secrets/telegram-bot-token}"
readonly DONE_MARK="$OPENCLAW_DIR/.katabrain-onboarded"

log() { printf '[agent-onboard] %s\n' "$*"; }
fail() { printf '[agent-onboard] ERROR: %s\n' "$1" >&2; exit "${2:-1}"; }

# shellcheck source=../shared/secrets.sh
source "${KATABRAIN_LIB_DIR:-/usr/local/lib/katabrain}/secrets.sh"
katabrain_load_secrets || exit 64

if [[ -f "$DONE_MARK" ]]; then
  log "already onboarded"
  exit 0
fi

[[ -n "${ANTHROPIC_API_KEY:-}" ]] || fail "no ANTHROPIC_API_KEY secret" 64
[[ -n "${OPENCLAW_GATEWAY_TOKEN:-}" ]] || fail "no OPENCLAW_GATEWAY_TOKEN secret" 64
[[ "${KATABRAIN_AGENT_MODEL:-}" =~ ^anthropic/[a-z0-9.-]+$ ]] || fail "KATABRAIN_AGENT_MODEL is not anthropic/<model>" 64
[[ -s "$TELEGRAM_TOKEN_FILE" ]] || fail "no Telegram bot token at $TELEGRAM_TOKEN_FILE" 64

oc() { katabrain-openclaw "$@"; }

# --- 1. Onboarding -------------------------------------------------------------------

if [[ -f "$OPENCLAW_DIR/openclaw.json" ]]; then
  log "resuming an onboarding that stopped part-way"
else
  log "onboarding OpenClaw (model key and gateway token by reference)"
  out="$(oc onboard --non-interactive --accept-risk --skip-health --mode local \
    --auth-choice apiKey --secret-input-mode ref \
    --gateway-auth token --gateway-token-ref-env OPENCLAW_GATEWAY_TOKEN \
    --gateway-bind lan --gateway-port 18789 --workspace "$WORKSPACE" \
    --skip-channels --skip-skills --skip-search --skip-ui --no-install-daemon --json 2>&1)" ||
    fail "openclaw onboard failed: $(tail -5 <<<"$out")"
  grep -Eq '"ok"[[:space:]]*:[[:space:]]*true' <<<"$out" || fail "openclaw onboard did not report ok: $(tail -5 <<<"$out")"
  [[ -f "$OPENCLAW_DIR/openclaw.json" ]] || fail "onboarding wrote no $OPENCLAW_DIR/openclaw.json"
fi

# OpenClaw starts a brand-new workspace as a git repository of its own. The
# agent's repository is /data/.openclaw, which holds the workspace; a nested
# one would hide the workspace from it. A fresh one has no commits to lose.
if [[ -d "$WORKSPACE/.git" ]] && ! git -C "$WORKSPACE" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
  rm -rf "$WORKSPACE/.git"
fi

# --- 2. The model ---------------------------------------------------------------------

oc config set agents.defaults.models "{\"$KATABRAIN_AGENT_MODEL\":{}}" --strict-json --replace >/dev/null ||
  fail "OpenClaw did not take the model $KATABRAIN_AGENT_MODEL"
oc config set agents.defaults.model.primary "\"$KATABRAIN_AGENT_MODEL\"" --strict-json >/dev/null ||
  fail "OpenClaw did not take the model $KATABRAIN_AGENT_MODEL"
log "model $KATABRAIN_AGENT_MODEL"

# --- 3. Telegram ------------------------------------------------------------------------

oc config set channels.telegram \
  "{\"enabled\":true,\"tokenFile\":\"$TELEGRAM_TOKEN_FILE\",\"dmPolicy\":\"pairing\",\"configWrites\":false}" \
  --strict-json >/dev/null || fail "OpenClaw did not take the Telegram channel"
log "Telegram: the bot answers only accounts you pair (./kb agent pair)"

# --- 4. The repository ------------------------------------------------------------------

katabrain-agent-sync --init || fail "could not create the agent's repository"

: > "$DONE_MARK"
log "onboarded"

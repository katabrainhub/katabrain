#!/usr/bin/env bash
#
# katabrain-agent entrypoint: the one program in the agent that keeps root,
# for its first steps only. It hands /data to the agent user, installs the
# hourly workspace sync and self-check (run as that user), starts cron; then,
# as the agent user, onboards OpenClaw on an empty volume, applies the cautious
# exec policy, runs the self-check once, and execs the command (the gateway,
# `katabrain-openclaw gateway run`) without capabilities
# (docs/adr/0001-agent-privileges.md).
#
# Why an entrypoint and nothing lighter. /etc/cron.d is in the container
# filesystem, so anything written there is lost on every restart; and
# OpenClaw's own automations run agent tasks, which would make the health
# check depend on the agent being healthy. A boot hook is the only durable
# place for anything of ours.
#
# Only a failed first onboarding stops the boot: without a configuration the
# gateway cannot start. A degraded sync is a correctness problem, not a reason
# to refuse to start.

set -uo pipefail

# Overridable so this can be exercised outside a container.
readonly SELFCHECK="${KATABRAIN_SELFCHECK_BIN:-/usr/local/bin/agent-selfcheck}"
readonly CRON_FILE="${KATABRAIN_CRON_FILE:-/etc/cron.d/katabrain-selfcheck}"
# On the persistent volume: a health log that cannot outlive a restart cannot
# answer "how long has this been broken".
readonly SELFCHECK_LOG="${KATABRAIN_SELFCHECK_LOG:-/data/agent-selfcheck.log}"
readonly LOG_MAX_BYTES="${KATABRAIN_LOG_MAX_BYTES:-524288}"
readonly SYNC_CRON_FILE="${KATABRAIN_SYNC_CRON_FILE:-/etc/cron.d/katabrain-agent-sync}"
readonly SYNC_BIN="${KATABRAIN_SYNC_BIN:-/usr/local/bin/katabrain-agent-sync}"
readonly ONBOARD_BIN="${KATABRAIN_ONBOARD_BIN:-/usr/local/bin/katabrain-agent-onboard}"
readonly OPENCLAW_BIN="${KATABRAIN_OPENCLAW_BIN:-/usr/local/bin/katabrain-openclaw}"
# Onboarding and the exec policy are for the gateway; any other command (a
# debugging shell, a one-off) starts without them.
readonly GATEWAY_COMMAND="${KATABRAIN_GATEWAY_COMMAND:-katabrain-openclaw gateway run}"
starts_gateway=0
[[ "$*" == "$GATEWAY_COMMAND" ]] && starts_gateway=1
readonly SYNC_LOG="${KATABRAIN_SYNC_LOG:-/data/openclaw-hourly-sync.log}"
readonly DATA_DIR="${KATABRAIN_DATA_DIR:-/data}"
readonly AGENT_USER="${KATABRAIN_AGENT_USER:-agent}"
readonly AGENT_HOME="${KATABRAIN_AGENT_HOME:-/home/$AGENT_USER}"

# as_agent <command...>: run it as the agent user without capabilities. Outside
# the image (a test) there is no such user, and the command runs as is.
as_agent() {
  if [[ "$EUID" -eq 0 ]] && id -u "$AGENT_USER" >/dev/null 2>&1; then
    HOME="$AGENT_HOME" setpriv --reuid="$AGENT_USER" --regid="$AGENT_USER" --init-groups --inh-caps=-all -- "$@"
  else
    "$@"
  fi
}

# exec_as_agent <command...>: the same, in place of this process, so no root
# process stays behind waiting for it.
exec_as_agent() {
  if [[ "$EUID" -eq 0 ]] && id -u "$AGENT_USER" >/dev/null 2>&1; then
    export HOME="$AGENT_HOME"
    exec setpriv --reuid="$AGENT_USER" --regid="$AGENT_USER" --init-groups --inh-caps=-all -- "$@"
  fi
  exec "$@"
}

log() {
  printf '[katabrain-entrypoint] %s\n' "$*"
}

# --- Secrets and the brain relay ---------------------------------------------
#
# Credentials arrive as Compose secrets (files in /run/secrets). Exported here,
# the gateway inherits them: its own token, the model key, gog's keyring
# password, the agent's own Gbrain client secret (the thin client reads it on
# every call), and the keys added with ./kb agent keys. The Telegram bot token
# and the workspace token stay files, read by OpenClaw and the sync. A secret
# that contradicts the environment is a configuration error, so it stops the
# boot.

# shellcheck source=../shared/secrets.sh
source "${KATABRAIN_LIB_DIR:-/usr/local/lib/katabrain}/secrets.sh"
katabrain_load_secrets || exit 64
katabrain_load_agent_keys

# The brain's OAuth issuer is http://localhost:<port>, so the thin client must
# reach it under that name; the relay forwards that one port to the brain over
# the Compose network. It is restarted if it exits, and tini reaps it.
if [[ -n "${KATABRAIN_BRAIN_RELAY:-}" ]]; then
  log "starting the brain relay to $KATABRAIN_BRAIN_RELAY"
  # The loop that restarts it runs as the agent too: nothing here needs root.
  exec_as_agent bash -c 'while :; do node "$1"; sleep 2; done' brain-relay \
    "${KATABRAIN_RELAY_JS:-/usr/local/lib/katabrain/brain-relay.js}" &
fi

# --- Hand /data to the agent user ----------------------------------------------
#
# A volume from before v0.2 is root's, and a restore or a `docker exec` as
# root leaves root-owned files behind; the agent user is given every one. On a
# volume already handed over this finds nothing, in about a second.

if [[ "$EUID" -eq 0 ]] && id -u "$AGENT_USER" >/dev/null 2>&1; then
  handed="$(find "$DATA_DIR" -xdev \( ! -user "$AGENT_USER" -o ! -group "$AGENT_USER" \) -print -exec chown -h "$AGENT_USER:$AGENT_USER" {} + 2>/dev/null | wc -l | tr -d ' ')"
  (( handed > 0 )) && log "handed $handed file(s) in $DATA_DIR to $AGENT_USER"
fi

# --- Keep the health log bounded --------------------------------------------

for logfile in "$SELFCHECK_LOG" "$SYNC_LOG"; do
  [[ -f "$logfile" ]] || continue
  # wc -c rather than GNU-only `stat -c %s`, whose silent failure would disable
  # trimming for good.
  size="$(wc -c < "$logfile" 2>/dev/null | tr -d ' ' || echo 0)"
  size="${size:-0}"
  if (( size > LOG_MAX_BYTES )); then
    tail -n 2000 "$logfile" > "${logfile}.tmp" 2>/dev/null \
      && mv "${logfile}.tmp" "$logfile" \
      && log "trimmed $logfile (was ${size} bytes)"
  fi
done
# The hourly jobs append as the agent user: the logs are its, whoever trimmed them.
if [[ "$EUID" -eq 0 ]] && id -u "$AGENT_USER" >/dev/null 2>&1; then
  touch "$SELFCHECK_LOG" "$SYNC_LOG" && chown "$AGENT_USER:$AGENT_USER" "$SELFCHECK_LOG" "$SYNC_LOG"
fi

# --- Reinstall the hourly check -----------------------------------------------
#
# At :30, clear of the sync at :00, so the check never reads a tree in the
# middle of a rebase.
#
# cron does not inherit the container environment, so the selfcheck's
# configuration (the KATABRAIN_* expectations and the image's GBRAIN_VERSION) is
# copied into the cron file. Only values made of safe characters are copied; a
# value that is not is reported and left out, so the hourly run uses the
# default rather than a mangled line.

cron_env_lines() {
  local name value
  while IFS= read -r name; do
    value="${!name}"
    if [[ "$value" =~ ^[A-Za-z0-9_./@|:+=,\ -]*$ ]]; then
      printf '%s=%s\n' "$name" "$value"
    else
      # stderr: stdout is the cron file, where a stray line can make cron
      # reject the whole file.
      log "WARNING: $name has characters cron cannot carry; the hourly selfcheck uses its default" >&2
    fi
  done < <(compgen -e | grep -E '^(KATABRAIN_(EXPECT_[A-Z_]+|GOVERNING_[A-Z_]+|SELFCHECK_WEBHOOK|AGENT_REPO)|GBRAIN_VERSION|GBRAIN_HOME)$' | sort)
}

if [[ -x "$SELFCHECK" ]]; then
  {
    printf 'SHELL=/bin/bash\n'
    printf 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n'
    cron_env_lines
    printf '30 * * * * %s %s >> %s 2>&1\n' "$AGENT_USER" "$SELFCHECK" "$SELFCHECK_LOG"
  } > "$CRON_FILE"
  chmod 0644 "$CRON_FILE"
  log "installed hourly self-check at $CRON_FILE (logging to $SELFCHECK_LOG)"
else
  log "WARNING: $SELFCHECK is missing or not executable; no hourly self-check installed"
fi

# --- The workspace sync -------------------------------------------------------
#
# Hourly at :00, as the agent user. It reads its token from the Compose secret
# file, and the repository from KATABRAIN_AGENT_REPO, copied into the entry.

if [[ -x "$SYNC_BIN" ]]; then
  {
    printf 'SHELL=/bin/bash\n'
    printf 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n'
    cron_env_lines | grep -E '^KATABRAIN_AGENT_REPO=' || true
    printf '0 * * * * %s %s >> %s 2>&1\n' "$AGENT_USER" "$SYNC_BIN" "$SYNC_LOG"
  } > "$SYNC_CRON_FILE"
  chmod 0644 "$SYNC_CRON_FILE"
  log "installed the hourly workspace sync at $SYNC_CRON_FILE (as $AGENT_USER)"
else
  log "WARNING: $SYNC_BIN is missing or not executable; no workspace sync installed"
fi

# cron itself runs as root, and runs each entry as the user it names.
if [[ "$EUID" -eq 0 ]] && command -v cron >/dev/null 2>&1 && ! pgrep -x cron >/dev/null 2>&1; then
  cron && log "started cron"
fi

# --- First boot: onboarding ----------------------------------------------------
#
# An empty volume is onboarded before the gateway starts, from the Compose
# secrets and KATABRAIN_AGENT_MODEL; one that stopped part-way is resumed, and
# one already onboarded is left as it is.

if (( starts_gateway )) && [[ -x "$ONBOARD_BIN" && ! -f "$DATA_DIR/.openclaw/.katabrain-onboarded" ]]; then
  log "first boot: onboarding OpenClaw"
  if ! as_agent "$ONBOARD_BIN"; then
    log "ERROR: onboarding failed (above); the gateway cannot start without it"
    exit 1
  fi
fi

# --- The cautious exec policy --------------------------------------------------
#
# Commands outside the allowlist ask first, and an unanswered request is
# denied (security allowlist, ask on-miss, askFallback deny). OpenClaw changes
# the policy only while no gateway runs, so it is applied here, on every boot:
# a loosened policy does not survive a restart. The allowlist is kept.

if (( starts_gateway )) && [[ -x "$OPENCLAW_BIN" && -f "$DATA_DIR/.openclaw/openclaw.json" ]]; then
  if as_agent "$OPENCLAW_BIN" exec-policy preset cautious >/dev/null 2>&1; then
    log "exec policy: cautious"
  else
    log "WARNING: could not apply the cautious exec policy; the self-check reports the posture"
  fi
fi

# --- Boot check --------------------------------------------------------------
#
# Runs before the gateway starts, so it reports the state the previous boot left
# behind. --boot skips the checks of what only exists once the gateway runs.

if [[ -x "$SELFCHECK" ]]; then
  log "running boot self-check"
  as_agent "$SELFCHECK" --boot 2>&1 | tee -a "$SELFCHECK_LOG"
  rc="${PIPESTATUS[0]}"
  case "$rc" in
    0) log "boot self-check: OK" ;;
    1) log "boot self-check: DEGRADED; see the conditions above; starting anyway" ;;
    *) log "boot self-check: could not run (exit $rc); starting anyway" ;;
  esac
fi

log "starting as $AGENT_USER: $*"
exec_as_agent "$@"

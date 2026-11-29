#!/usr/bin/env bash
#
# katabrain-agent entrypoint: the one program in the agent that keeps root,
# for its first steps only. It hands /data to the agent user, installs the
# hourly workspace sync and self-check (run as that user), starts cron, runs the
# self-check once, then execs the command (`alphaclaw start` by default) as the
# agent user, without capabilities (docs/adr/0001-agent-privileges.md).
#
# Why an entrypoint and nothing lighter. /etc/cron.d is in the container
# filesystem, so anything written there is lost on every restart; AlphaClaw
# rewrites its own hourly sync script on every boot; and AlphaClaw's cron jobs
# run agent tasks, which would make the health check depend on the agent being
# healthy. A boot hook is the only durable place for anything of ours.
#
# This never fails the boot. A degraded sync is a correctness problem, not a
# reason to refuse to start.

set -uo pipefail

# Overridable so this can be exercised outside a container.
readonly SELFCHECK="${KATABRAIN_SELFCHECK_BIN:-/usr/local/bin/agent-selfcheck}"
readonly CRON_FILE="${KATABRAIN_CRON_FILE:-/etc/cron.d/katabrain-selfcheck}"
# On the persistent volume: a health log that cannot outlive a restart cannot
# answer "how long has this been broken".
readonly SELFCHECK_LOG="${KATABRAIN_SELFCHECK_LOG:-/data/agent-selfcheck.log}"
readonly LOG_MAX_BYTES="${KATABRAIN_LOG_MAX_BYTES:-524288}"
readonly SYNC_CRON_FILE="${KATABRAIN_SYNC_CRON_FILE:-/etc/cron.d/openclaw-hourly-sync}"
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
# AlphaClaw and the gateway it spawns inherit them: the setup password, the
# gateway and webhook tokens, and the agent's own Gbrain client secret, which
# the thin client reads on every call. A secret that contradicts the
# environment is a configuration error, so it stops the boot.

# shellcheck source=../shared/secrets.sh
source "${KATABRAIN_LIB_DIR:-/usr/local/lib/katabrain}/secrets.sh"
katabrain_load_secrets || exit 64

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
# At :30, clear of AlphaClaw's sync at :00, so the check never reads a tree in
# the middle of a rebase.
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
  done < <(compgen -e | grep -E '^(KATABRAIN_(EXPECT_[A-Z_]+|GOVERNING_[A-Z_]+)|GBRAIN_VERSION|GBRAIN_HOME)$' | sort)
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
# AlphaClaw installs this entry itself, running as root. As the agent user it
# cannot (ALPHACLAW_SKIP_SYSTEM_CRON_INSTALL tells it not to try), so it is
# written here, to run as that user, on the schedule AlphaClaw keeps in its
# config. AlphaClaw still rewrites the script itself on every boot.

sync_config="$DATA_DIR/.openclaw/cron/system-sync.json"
sync_schedule="0 * * * *"
if [[ -f "$sync_config" ]]; then
  read -r sync_enabled sync_schedule_cfg < <(node -e '
    try { const c = require(process.argv[1]); console.log(c.enabled === false ? 0 : 1, c.schedule || ""); }
    catch { console.log(1, ""); }' "$sync_config" 2>/dev/null || echo "1 ")
  [[ "${sync_schedule_cfg:-}" =~ ^[0-9*/,\ -]+$ ]] && sync_schedule="$sync_schedule_cfg"
else
  sync_enabled=1
fi
if [[ "${sync_enabled:-1}" == 1 ]]; then
  {
    printf 'SHELL=/bin/bash\n'
    printf 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n'
    printf 'ALPHACLAW_ROOT_DIR=%s\n' "$DATA_DIR"
    printf 'HOME=%s\n' "$AGENT_HOME"
    printf '%s %s bash "%s/.openclaw/.alphaclaw/hourly-git-sync.sh" >> %s 2>&1\n' \
      "$sync_schedule" "$AGENT_USER" "$DATA_DIR" "$SYNC_LOG"
  } > "$SYNC_CRON_FILE"
  chmod 0644 "$SYNC_CRON_FILE"
  log "installed the workspace sync at $SYNC_CRON_FILE ($sync_schedule, as $AGENT_USER)"
else
  rm -f "$SYNC_CRON_FILE"
  log "the workspace sync is disabled in $sync_config"
fi

# cron itself runs as root, and runs each entry as the user it names. Started
# here, since AlphaClaw as the agent user cannot (it only starts one when none
# runs).
if [[ "$EUID" -eq 0 ]] && command -v cron >/dev/null 2>&1 && ! pgrep -x cron >/dev/null 2>&1; then
  cron && log "started cron"
fi

# --- Boot check --------------------------------------------------------------
#
# Runs before the gateway starts, so it reports the state the previous boot left
# behind. --boot skips the cron plumbing assertions: AlphaClaw installs its own
# cron entry and starts the daemon after this returns.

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

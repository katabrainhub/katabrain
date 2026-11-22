#!/usr/bin/env bash
#
# katabrain-agent entrypoint: installs the hourly agent selfcheck, runs it once
# at boot, then execs the command (`alphaclaw start` by default).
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
  (
    while :; do
      node "${KATABRAIN_RELAY_JS:-/usr/local/lib/katabrain/brain-relay.js}"
      sleep 2
    done
  ) &
fi

# --- Keep the health log bounded --------------------------------------------

if [[ -f "$SELFCHECK_LOG" ]]; then
  # wc -c rather than GNU-only `stat -c %s`, whose silent failure would disable
  # trimming for good.
  size="$(wc -c < "$SELFCHECK_LOG" 2>/dev/null | tr -d ' ' || echo 0)"
  size="${size:-0}"
  if (( size > LOG_MAX_BYTES )); then
    tail -n 2000 "$SELFCHECK_LOG" > "${SELFCHECK_LOG}.tmp" 2>/dev/null \
      && mv "${SELFCHECK_LOG}.tmp" "$SELFCHECK_LOG" \
      && log "trimmed $SELFCHECK_LOG (was ${size} bytes)"
  fi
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
    printf '30 * * * * root %s >> %s 2>&1\n' "$SELFCHECK" "$SELFCHECK_LOG"
  } > "$CRON_FILE"
  chmod 0644 "$CRON_FILE"
  log "installed hourly self-check at $CRON_FILE (logging to $SELFCHECK_LOG)"
else
  log "WARNING: $SELFCHECK is missing or not executable; no hourly self-check installed"
fi

# --- Boot check --------------------------------------------------------------
#
# Runs before the gateway starts, so it reports the state the previous boot left
# behind. --boot skips the cron plumbing assertions: AlphaClaw installs its own
# cron entry and starts the daemon after this returns.

if [[ -x "$SELFCHECK" ]]; then
  log "running boot self-check"
  "$SELFCHECK" --boot 2>&1 | tee -a "$SELFCHECK_LOG"
  rc="${PIPESTATUS[0]}"
  case "$rc" in
    0) log "boot self-check: OK" ;;
    1) log "boot self-check: DEGRADED; see the conditions above; starting anyway" ;;
    *) log "boot self-check: could not run (exit $rc); starting anyway" ;;
  esac
fi

log "starting: $*"
exec "$@"

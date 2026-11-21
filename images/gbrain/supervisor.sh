#!/usr/bin/env bash
#
# gbrain-supervisor: runs the HTTP MCP server and autopilot side by side, and
# treats either one exiting as the whole service failing, so the container's
# restart policy brings back both rather than leaving half a brain running.

set -Eeuo pipefail

readonly GBRAIN_CLI="/opt/gbrain/src/cli.ts"

# Graceful-stop budget for the children, in seconds. It must stay well under the
# container runtime's SIGTERM-to-SIGKILL window (compose sets
# stop_grace_period: 30s), or the SIGKILL escalation below becomes unreachable
# and a truncated drain leaves no log line. 20s covers a full measured autopilot
# cycle (~15s) and leaves time for escalation and reaping.
readonly GRACEFUL_STOP_SECONDS=20

# Hold autopilot back until a previous container can no longer hold the
# autopilot lock. During a restart the outgoing container may still be
# draining; an autopilot that starts inside that window finds the peer's lock,
# exits 0, and the loop below (correctly) treats that as a failed service. 30s
# is the honest upper bound on how long an outgoing container can live after
# SIGTERM. HTTP starts immediately, so /health is unaffected.
readonly AUTOPILOT_START_DELAY_SECONDS="${GBRAIN_AUTOPILOT_START_DELAY_SECONDS:-30}"

log() {
  printf '[gbrain-supervisor] %s\n' "$*"
}

fail() {
  printf '[gbrain-supervisor] ERROR: %s\n' "$*" >&2
  exit 64
}

[[ "$EUID" -ne 0 ]] || fail "supervisor must run as the unprivileged bun user"
[[ -d "$GBRAIN_KNOWLEDGE_DIR/.git" ]] || \
  fail "knowledge checkout is missing at $GBRAIN_KNOWLEDGE_DIR"
[[ "$GBRAIN_AUTOPILOT_INTERVAL_SECONDS" =~ ^[0-9]+$ ]] || \
  fail "GBRAIN_AUTOPILOT_INTERVAL_SECONDS must be an integer"
(( GBRAIN_AUTOPILOT_INTERVAL_SECONDS >= 300 && \
   GBRAIN_AUTOPILOT_INTERVAL_SECONDS <= 86400 )) || \
  fail "GBRAIN_AUTOPILOT_INTERVAL_SECONDS must be between 300 and 86400"

http_pid=""
autopilot_pid=""
shutdown_started=0

pid_is_alive() {
  local pid="$1"
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

terminate_children() {
  (( shutdown_started == 0 )) || return 0
  shutdown_started=1
  trap - TERM INT HUP

  log "stopping HTTP and autopilot"
  pid_is_alive "$autopilot_pid" && kill -TERM "$autopilot_pid" 2>/dev/null || true
  pid_is_alive "$http_pid" && kill -TERM "$http_pid" 2>/dev/null || true

  local deadline=$((SECONDS + GRACEFUL_STOP_SECONDS))
  while pid_is_alive "$autopilot_pid" || pid_is_alive "$http_pid"; do
    (( SECONDS < deadline )) || break
    sleep 1
  done

  if pid_is_alive "$autopilot_pid"; then
    log "autopilot exceeded the graceful-stop window; sending SIGKILL"
    kill -KILL "$autopilot_pid" 2>/dev/null || true
  fi
  if pid_is_alive "$http_pid"; then
    log "HTTP exceeded the graceful-stop window; sending SIGKILL"
    kill -KILL "$http_pid" 2>/dev/null || true
  fi

  [[ -z "$autopilot_pid" ]] || wait "$autopilot_pid" 2>/dev/null || true
  [[ -z "$http_pid" ]] || wait "$http_pid" 2>/dev/null || true
}

handle_signal() {
  log "received termination signal"
  terminate_children
  exit 0
}

trap handle_signal TERM INT HUP

log "starting HTTP MCP"
bun "$GBRAIN_CLI" serve \
  --http \
  --port "$PORT" \
  --bind 0.0.0.0 \
  --public-url "$GBRAIN_PUBLIC_URL" \
  --suppress-bootstrap-token &
http_pid=$!

# Sleep in one-second steps: bash runs a trap only after the current foreground
# command returns, so a single long sleep would stall shutdown past the
# runtime's kill window.
if (( AUTOPILOT_START_DELAY_SECONDS > 0 )); then
  log "holding autopilot for ${AUTOPILOT_START_DELAY_SECONDS}s so a draining peer can release its lock"
  for (( delay_elapsed = 0; delay_elapsed < AUTOPILOT_START_DELAY_SECONDS; delay_elapsed++ )); do
    (( shutdown_started == 0 )) || break
    sleep 1
  done
fi

# HTTP is unsupervised during the hold. The wording matches the `wait -n` path
# below on purpose: it is the same event reached by two paths, and
# tests/gbrain/static.sh asserts on these words.
if ! pid_is_alive "$http_pid"; then
  log "HTTP exited unexpectedly during the autopilot hold; stopping the peer so the container restarts the complete service"
  terminate_children
  exit 1
fi

log "starting autopilot (interval=${GBRAIN_AUTOPILOT_INTERVAL_SECONDS}s, self-upgrade=notify)"
bun "$GBRAIN_CLI" autopilot \
  --repo "$GBRAIN_KNOWLEDGE_DIR" \
  --interval "$GBRAIN_AUTOPILOT_INTERVAL_SECONDS" \
  --json &
autopilot_pid=$!

log "children started (http_pid=$http_pid autopilot_pid=$autopilot_pid)"

exited_pid=""
set +e
wait -n -p exited_pid "$http_pid" "$autopilot_pid"
child_status=$?
set -e

if [[ "$exited_pid" == "$http_pid" ]]; then
  exited_name="HTTP"
elif [[ "$exited_pid" == "$autopilot_pid" ]]; then
  exited_name="autopilot"
else
  exited_name="unknown child"
fi

log "$exited_name exited unexpectedly with status $child_status; stopping the peer so the container restarts the complete service"
terminate_children

# A long-running child exiting cleanly is still an unhealthy service event.
(( child_status != 0 )) || child_status=1
exit "$child_status"

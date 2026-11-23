#!/usr/bin/env bash
#
# gbrain-selfcheck: durability and worker digest for the brain.
#
# Runs at the end of every boot and on demand:
#
#     gbrain-selfcheck            # no network
#     gbrain-selfcheck --fetch    # refresh origin first
#
# It reports, per knowledge source, the two failures that otherwise stay
# invisible:
#
#   - commits that never reach origin: knowledge that exists only on this
#     machine's volume;
#   - a dirty working tree: a single untracked file makes Gbrain skip its pull
#     on every later boot while still reporting the source clean, so the
#     checkout drifts behind origin with no symptom.
#
# It also checks that the worker answers (doctor, job queue) and that the
# schema pack the dream cycle needs is active.
#
# It cannot tell you the service is down: a check inside the container reports
# nothing when the container is not running.
#
# Exit status: 0 = all clear, 1 = at least one degraded condition, 64 = the
# check itself could not run. The boot ignores this status on purpose.

set -uo pipefail

readonly GBRAIN_CLI="/opt/gbrain/src/cli.ts"

# The same sources file the entrypoint booted from, so every source is covered.
# A durability check that quietly covers a subset is worse than none, because
# it is believed.
readonly SOURCES_FILE="${GBRAIN_SOURCES_FILE:-/etc/katabrain/sources.json}"

do_fetch=0
[[ "${1:-}" == "--fetch" ]] && do_fetch=1

log() {
  printf '[gbrain-selfcheck] %s\n' "$*"
}

# Findings are collected rather than thrown, so one never hides another.
degraded=()
note_degraded() {
  degraded+=("$1")
  printf '[gbrain-selfcheck] DEGRADED: %s\n' "$1" >&2
}

# A manual run as root would make git refuse the bun-owned checkout ("dubious
# ownership"). Re-exec the way the entrypoint does instead of weakening the
# repository with safe.directory.
if [[ "$EUID" -eq 0 ]]; then
  exec gosu bun "$0" "$@"
fi

# doctor needs the database URL; a `docker compose exec` starts without it.
# shellcheck source=../shared/secrets.sh
source "${KATABRAIN_LIB_DIR:-/usr/local/lib/katabrain}/secrets.sh"
katabrain_load_secrets || exit 64

CHECK_IDS=(); CHECK_PATHS=(); CHECK_BRANCHES=()
if [[ -f "$SOURCES_FILE" ]] && jq -e . "$SOURCES_FILE" >/dev/null 2>&1; then
  while IFS=$'\t' read -r c_id c_path c_branch; do
    CHECK_IDS+=("$c_id"); CHECK_PATHS+=("$c_path"); CHECK_BRANCHES+=("$c_branch")
  done < <(jq -r '.sources[] | [.id, .path, .branch] | @tsv' "$SOURCES_FILE")
  log "sources file $SOURCES_FILE declares ${#CHECK_IDS[@]} source(s)"
else
  printf '[gbrain-selfcheck] ERROR: no readable sources file at %s\n' "$SOURCES_FILE" >&2
  exit 64
fi

(( ${#CHECK_IDS[@]} > 0 )) || {
  printf '[gbrain-selfcheck] ERROR: no sources to check\n' >&2
  exit 64
}

# --- Checkout identity, per source ---------------------------------------------
#
# Managed persistence stamps each checkout with its directory's identity and
# refuses one that changed (a restore re-creates it): every autopilot cycle
# then fails with recovery_required. gbrain-restamp is the recovery.
for i in "${!CHECK_IDS[@]}"; do
  c_path="${CHECK_PATHS[$i]}"
  [[ -f "$c_path/.gbrain-owner.json" ]] || continue
  if [[ "$(jq -r '"\(.device) \(.inode)"' "$c_path/.gbrain-owner.json" 2>/dev/null)" != "$(stat -c '%d %i' "$c_path" 2>/dev/null)" ]]; then
    note_degraded "source ${CHECK_IDS[$i]}: its checkout was re-created (a restore?) and managed persistence refuses it until it is re-stamped; run ./kb doctor --fix"
  fi
done

# --- Durability, per source --------------------------------------------------
#
# Untracked files count: one untracked file is enough to stop the pull. A
# missing checkout degrades that source rather than stopping the check, so the
# others are still reported.

checkable=0
for (( ci = 0; ci < ${#CHECK_IDS[@]}; ci++ )); do
  c_id="${CHECK_IDS[$ci]}"
  c_path="${CHECK_PATHS[$ci]}"
  c_branch="${CHECK_BRANCHES[$ci]}"

  if [[ ! -d "$c_path/.git" ]]; then
    note_degraded "source $c_id has no git checkout at $c_path; page writes for this source cannot reach Git"
    continue
  fi
  checkable=$(( checkable + 1 ))

  log "checking $c_id at $c_path (branch $c_branch)"

  if (( do_fetch )); then
    if git -C "$c_path" fetch --quiet origin "$c_branch" 2>/dev/null; then
      log "  fetched origin/$c_branch"
    else
      note_degraded "source $c_id: could not fetch origin/$c_branch; counts below are against the last known ref"
    fi
  fi

  dirty="$(git -C "$c_path" status --porcelain 2>/dev/null)"
  dirty_count=0
  [[ -n "$dirty" ]] && dirty_count="$(printf '%s\n' "$dirty" | wc -l | tr -d ' ')"

  ahead="$(git -C "$c_path" rev-list --count "origin/$c_branch..HEAD" 2>/dev/null || echo unknown)"
  behind="$(git -C "$c_path" rev-list --count "HEAD..origin/$c_branch" 2>/dev/null || echo unknown)"
  head_sha="$(git -C "$c_path" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  branch="$(git -C "$c_path" branch --show-current 2>/dev/null || echo unknown)"

  log "  git: branch=$branch head=$head_sha ahead=$ahead behind=$behind dirty=$dirty_count"

  if [[ "$branch" != "$c_branch" ]]; then
    note_degraded "source $c_id is on branch $branch, but the sources file declares $c_branch; pushes and pulls are going somewhere the file does not describe"
  fi

  if [[ "$dirty_count" != "0" ]]; then
    note_degraded "source $c_id: working tree is dirty ($dirty_count entries); Gbrain will skip its pull on every boot while still reporting the source clean, so the checkout drifts behind origin/$c_branch silently"
    printf '%s\n' "$dirty" | while IFS= read -r entry; do
      log "  dirty: $entry"
    done
  fi

  if [[ "$ahead" != "0" && "$ahead" != "unknown" ]]; then
    note_degraded "source $c_id: $ahead commit(s) on $branch have not reached origin/$c_branch; that knowledge exists only on this machine's volume"
  fi

  if [[ "$behind" != "0" && "$behind" != "unknown" ]]; then
    log "  note: $behind commit(s) on origin/$c_branch are not in this checkout (expected between refreshes)"
  fi
done

(( checkable > 0 )) || {
  printf '[gbrain-selfcheck] ERROR: none of the %d declared source(s) had a git checkout\n' "${#CHECK_IDS[@]}" >&2
  exit 64
}

# --- Worker and queue -------------------------------------------------------
#
# The autopilot child can hang without exiting, which the supervisor cannot
# see, and /health is served by the HTTP child. These payloads are Gbrain's, so
# every field is read defensively: a schema change across an upgrade degrades
# this digest instead of failing the boot.

extract() {
  jq -r "$1 // \"unavailable\"" 2>/dev/null || printf 'unavailable'
}

if doctor_json="$(bun "$GBRAIN_CLI" doctor --json 2>/dev/null)"; then
  doctor_status="$(printf '%s' "$doctor_json" | extract '.status')"
  # Checks carry `status` (ok|warn|fail). Warnings stay informational:
  # `postgres_tls` warns permanently by design under sslmode=disable.
  doctor_fail="$(printf '%s' "$doctor_json" | jq -r '[.checks[]? | select(.status == "fail")] | length' 2>/dev/null || printf 'unavailable')"
  log "doctor: status=$doctor_status failing_checks=$doctor_fail"
  if [[ "$doctor_fail" != "0" && "$doctor_fail" != "unavailable" ]]; then
    note_degraded "gbrain doctor reports $doctor_fail failing check(s); run 'gbrain doctor' for detail"
  fi
else
  note_degraded "gbrain doctor did not complete; the worker may be wedged, or the database unreachable"
fi

if jobs_json="$(bun "$GBRAIN_CLI" jobs stats --json 2>/dev/null)"; then
  jobs_failed="$(printf '%s' "$jobs_json" | jq -r '[.by_type[]?.failed] | add // 0' 2>/dev/null || printf 'unavailable')"
  jobs_waiting="$(printf '%s' "$jobs_json" | extract '.queue_health.waiting')"
  jobs_active="$(printf '%s' "$jobs_json" | extract '.queue_health.active')"
  jobs_stalled="$(printf '%s' "$jobs_json" | extract '.queue_health.stalled')"
  log "jobs: waiting=$jobs_waiting active=$jobs_active stalled=$jobs_stalled failed_24h=$jobs_failed"
  if [[ "$jobs_failed" =~ ^[0-9]+$ ]] && (( jobs_failed > 0 )); then
    note_degraded "$jobs_failed failed job(s) in the last 24h; inspect with 'gbrain jobs list --status failed'"
  fi
  if [[ "$jobs_stalled" =~ ^[0-9]+$ ]] && (( jobs_stalled > 0 )); then
    note_degraded "$jobs_stalled stalled job(s); the worker has stopped making progress"
  fi
else
  log "jobs: stats unavailable"
fi

# --- Schema pack ------------------------------------------------------------
#
# The dream-cycle phases extract_atoms and synthesize_concepts run only when
# the active pack declares them, and skip silently otherwise, which looks
# exactly like "nothing to synthesize yet". So the pack is asserted every run.
# No `| head -1`: under pipefail, head closing early hands the CLI an EPIPE.
if pack_out="$(bun "$GBRAIN_CLI" schema active 2>/dev/null)"; then
  pack_line="${pack_out%%$'\n'*}"
  log "schema: ${pack_line}"
  [[ "$pack_line" == *"gbrain-creator"* ]] || \
    note_degraded "active schema pack is not gbrain-creator (${pack_line}); extract_atoms and synthesize_concepts skip silently"
else
  note_degraded "schema active unavailable; the schema pack was not checked"
fi

# --- Verdict ----------------------------------------------------------------

if (( ${#degraded[@]} == 0 )); then
  log "OK: $checkable source(s) clean and pushed, worker responding"
  exit 0
fi

log "DEGRADED: ${#degraded[@]} condition(s) above need attention"
exit 1

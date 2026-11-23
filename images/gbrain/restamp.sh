#!/usr/bin/env bash
#
# gbrain-restamp [--check]: managed persistence stamps each knowledge checkout
# with its directory's identity (device and inode, in .gbrain-owner.json) and
# refuses a checkout whose identity changed: every autopilot cycle then fails
# with recovery_required. A restore re-creates the checkout at the same path,
# with a new identity. Gbrain's recovery for that is a deliberate
# relocated-root self-transfer, which this runs for each such source.
#
#   gbrain-restamp --check   exit 0: every stamp matches; 3: some checkout
#                            was re-created (names it); 64: could not check
#   gbrain-restamp           re-stamps every re-created checkout, then checks
#
# Run as the bun user inside the brain: `kb up` does after `kb restore`, and
# `kb doctor --fix` when the brain's self-check reports one.

set -Eeuo pipefail

readonly SOURCES_FILE="${GBRAIN_SOURCES_FILE:-/etc/katabrain/sources.json}"

# shellcheck source=../shared/secrets.sh
source "${KATABRAIN_LIB_DIR:-/usr/local/lib/katabrain}/secrets.sh"
katabrain_load_secrets || exit 64

log() { printf '[gbrain-restamp] %s\n' "$*"; }
fail() { printf '[gbrain-restamp] ERROR: %s\n' "$*" >&2; exit 64; }

[[ "$EUID" -ne 0 ]] || fail "run as the bun user (-u bun)"
[[ -f "$SOURCES_FILE" ]] || fail "no sources file at $SOURCES_FILE"

# relocated_sources: "<id> <path>" for every source whose stamp no longer
# names its checkout. A checkout without a stamp is not managed yet.
relocated_sources() {
  local id path stamp live
  while IFS=$'\t' read -r id path; do
    [[ -f "$path/.gbrain-owner.json" ]] || continue
    stamp="$(jq -r '"\(.device) \(.inode)"' "$path/.gbrain-owner.json")" || fail "cannot read the stamp of $path"
    live="$(stat -c '%d %i' "$path")" || fail "cannot stat $path"
    [[ "$stamp" == "$live" ]] || printf '%s %s\n' "$id" "$path"
  done < <(jq -r '.sources[] | [.id, .path] | @tsv' "$SOURCES_FILE")
}

# admin_state rotates after every change, so each step reads it fresh.
admin_state() {
  local state
  state="$(gbrain sources writer status --json | jq -r '.admin_state // empty')"
  [[ -n "$state" ]] || fail "sources writer status reported no admin_state"
  printf '%s' "$state"
}

relocated="$(relocated_sources)"
if [[ "${1:-}" == --check ]]; then
  [[ -z "$relocated" ]] && exit 0
  while read -r id path; do log "re-created checkout: source $id at $path"; done <<<"$relocated"
  exit 3
fi
[[ $# -eq 0 ]] || fail "usage: gbrain-restamp [--check]"
if [[ -z "$relocated" ]]; then
  log "every checkout matches its stamp"
  exit 0
fi

while read -r id path; do
  log "re-stamping source $id at $path (a relocated-root self-transfer)"
  prepared="$(gbrain sources writer transfer prepare "$id" --self-transfer --confirm-relocated-root \
    --admin-intent writer_transfer_prepare --expected-state "$(admin_state)" --json)" ||
    fail "transfer prepare failed for $id"
  epoch="$(jq -r '.owner_epoch // empty' <<<"$prepared")"
  manifest="$(jq -r '.manifest.digest // empty' <<<"$prepared")"
  [[ -n "$epoch" && -n "$manifest" ]] || fail "transfer prepare for $id reported no epoch or manifest"
  gbrain sources writer transfer accept "$id" --path "$path" --expected-epoch "$epoch" --manifest "$manifest" \
    --self-transfer --confirm-relocated-root \
    --admin-intent writer_transfer_accept --expected-state "$(admin_state)" --json >/dev/null ||
    fail "transfer accept failed for $id"
done <<<"$relocated"

[[ -z "$(relocated_sources)" ]] || fail "a checkout still does not match its stamp after the transfer"
log "every checkout matches its stamp"

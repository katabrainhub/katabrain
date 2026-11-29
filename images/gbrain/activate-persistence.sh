#!/usr/bin/env bash
#
# gbrain-activate-persistence: turns on Gbrain's managed persistence, once per
# brain, so page writes (captures included) are committed and pushed to each
# knowledge repository. Until then Gbrain refuses page writes to a source with
# owner_unavailable.
#
# Gbrain requires a quiesced brain: run it in a one-off container while the
# gbrain service is stopped, which is what `kb up` does:
#
#     docker compose stop gbrain
#     docker compose run --rm --no-deps -T -u bun \
#       --entrypoint gbrain-activate-persistence gbrain
#
# Safe to rerun: every step reads the current state first, and a brain that is
# already managed exits 0 without changing anything.

set -Eeuo pipefail

readonly SOURCES_FILE="${GBRAIN_SOURCES_FILE:-/etc/katabrain/sources.json}"
readonly SECRETS_DIR="${KATABRAIN_SECRETS_DIR:-/run/secrets}"

# shellcheck source=../shared/secrets.sh
source "${KATABRAIN_LIB_DIR:-/usr/local/lib/katabrain}/secrets.sh"
katabrain_load_secrets || exit 64

log() { printf '[gbrain-activate-persistence] %s\n' "$*"; }
fail() { printf '[gbrain-activate-persistence] ERROR: %s\n' "$*" >&2; exit 64; }

[[ "$EUID" -ne 0 ]] || fail "run as the bun user (-u bun)"
[[ -f "$SOURCES_FILE" ]] || fail "no sources file at $SOURCES_FILE"

status_json() { gbrain sources writer status --json; }
# admin_state rotates after every change, so each step reads it fresh.
admin_state() {
  local state
  state="$(status_json | jq -r '.admin_state // empty')"
  [[ -n "$state" ]] || fail "sources writer status reported no admin_state"
  printf '%s' "$state"
}
source_state() {
  status_json | jq -r --arg id "$1" '.onboarding.sources[]? | select(.source_id == $id) | .state'
}

enabled="$(status_json | jq -r '.enabled')"
if [[ "$enabled" == "true" ]]; then
  log "managed persistence is already active"
  exit 0
fi
[[ "$enabled" == "false" ]] || fail "could not read managed persistence state (got: $enabled)"

SOURCE_IDS=(); SOURCE_PATHS=(); SOURCE_CREDENTIAL_ENVS=()
while IFS=$'\t' read -r s_id s_path s_cred; do
  SOURCE_IDS+=("$s_id"); SOURCE_PATHS+=("$s_path"); SOURCE_CREDENTIAL_ENVS+=("$s_cred")
done < <(jq -r '.sources[] | [.id, .path, .credential_env] | @tsv' "$SOURCES_FILE")

# 1. Claim every filesystem source. A claim alone fences legacy sync, so
# activation must follow in the same run.
for i in "${!SOURCE_IDS[@]}"; do
  s_id="${SOURCE_IDS[$i]}"
  state="$(source_state "$s_id")"
  case "$state" in
    claim_required)
      log "source $s_id: claiming ${SOURCE_PATHS[$i]}"
      gbrain sources writer claim "$s_id" --path "${SOURCE_PATHS[$i]}" \
        --admin-intent writer_claim --expected-state "$(admin_state)" --json >/dev/null
      ;;
    activation_required|ready)
      log "source $s_id: already claimed"
      ;;
    *)
      fail "source $s_id is in state '${state:-unknown}'; inspect it with: gbrain sources writer status $s_id --json"
      ;;
  esac
done

# 2. Activate. The dry run reports blockers without changing anything.
log "checking activation (dry run)"
gbrain sources writer activate --confirm-quiesced --dry-run --json >/dev/null
log "activating managed persistence"
gbrain sources writer activate --confirm-quiesced \
  --admin-intent writer_activate --expected-state "$(admin_state)" --json >/dev/null

# 3. Git durability: the writer commits and pushes page writes itself, with the
# source's own push credential (a Compose secret file, never copied).
for i in "${!SOURCE_IDS[@]}"; do
  s_id="${SOURCE_IDS[$i]}"
  pat_file="$SECRETS_DIR/${SOURCE_CREDENTIAL_ENVS[$i]}"
  [[ -r "$pat_file" ]] || fail "source $s_id: no readable credential at $pat_file"
  log "source $s_id: enabling git durability"
  gbrain sources writer git-durability "$s_id" --enable --pat-file "$pat_file" \
    --admin-intent writer_git_durability --expected-state "$(admin_state)" --json >/dev/null

  # Durability rewrites the managed block in the checkout's AGENTS.md; publish
  # it so the repository and the brain agree.
  if [[ -n "$(git -C "${SOURCE_PATHS[$i]}" status --porcelain -- AGENTS.md)" ]]; then
    # Gbrain commits, then says it did not push (a managed checkout publishes
    # through its owner), then pushes: only a failure needs its words.
    (
      cd "${SOURCE_PATHS[$i]}"
      out="$(gbrain git commit-push -m "chore(gbrain): managed-persistence durability rules" -- AGENTS.md 2>&1)" ||
        { printf '%s\n' "$out" >&2; exit 1; }
      out="$(gbrain git commit-push --push-only --keep-checkout 2>&1)" || { printf '%s\n' "$out" >&2; exit 1; }
    ) || fail "source $s_id: the durability rules in AGENTS.md could not be committed and pushed"
    log "source $s_id: durability rules committed to AGENTS.md and pushed"
  fi
done

[[ "$(status_json | jq -r '.enabled')" == "true" ]] || fail "activation finished but status does not report it enabled"
log "managed persistence is active"

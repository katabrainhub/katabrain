#!/usr/bin/env bash
#
# gbrain-entrypoint: validates the environment and the sources file, prepares
# the database and every knowledge checkout, then hands off to the supervisor
# (HTTP + autopilot) or to HTTP alone.
#
# Fail-closed throughout: a boot that cannot prove its configuration exits 64
# rather than serving a brain that silently does not persist.

set -Eeuo pipefail

readonly EXPECTED_GBRAIN_HOME="/data"
readonly EXPECTED_CONFIG_DIR="/data/.gbrain"
readonly GBRAIN_CLI="/opt/gbrain/src/cli.ts"

# The sources file is the ALLOWLIST of repositories this brain may clone and
# push to, so it is a security control as much as configuration. It is mounted
# read-only from the host; the knowledge-repository credential comes from the
# environment, and the file decides which repositories that credential may be
# pointed at.
readonly SOURCES_FILE="${GBRAIN_SOURCES_FILE:-/etc/katabrain/sources.json}"

# Credentials arrive as Compose secrets (files in /run/secrets) or, for anyone
# running the image by hand, as plain environment variables.
# shellcheck source=../shared/secrets.sh
source "${KATABRAIN_LIB_DIR:-/usr/local/lib/katabrain}/secrets.sh"
katabrain_load_secrets || exit 64

log() {
  printf '[gbrain-entrypoint] %s\n' "$*"
}

# Everything above the `gosu` privilege drop runs twice: once as root, once as
# the bun user after the re-exec. Informational lines are printed on the
# unprivileged pass only, so the boot log reads once. Errors always print.
log_boot() {
  if (( EUID != 0 )); then
    log "$@"
  fi
}

# Boot timing. Every source's clone and verification runs before HTTP starts,
# so /health cannot answer until all of it finishes; the marks make that cost
# visible. T0 is exported so it survives the gosu re-exec.
export GBRAIN_BOOT_T0="${GBRAIN_BOOT_T0:-$(date +%s)}"
mark() {
  log "timing: $* at $(( $(date +%s) - GBRAIN_BOOT_T0 ))s"
}

fail() {
  printf '[gbrain-entrypoint] ERROR: %s\n' "$*" >&2
  exit 64
}

run_gbrain() {
  bun "$GBRAIN_CLI" "$@"
}

# --- Sources file -------------------------------------------------------------

[[ -f "$SOURCES_FILE" ]] || \
  fail "no sources file at $SOURCES_FILE; mount one read-only (see config/sources.example.json)"

jq -e . "$SOURCES_FILE" >/dev/null 2>&1 || \
  fail "$SOURCES_FILE is not valid JSON"

log_boot "using sources file $SOURCES_FILE"

# Structural validation, per source. tests/gbrain/static.sh extracts this jq
# program and runs it against the example file, so keep it between the markers.
# BEGIN sources validator
sources_error="$(jq -r '
  . as $m
  | ($m.sources // []) as $srcs
  | ($m.default_source // "") as $default
  | ($srcs | map(.id)) as $ids
  | if ($m.version // 0) != 1 then "sources file version must be 1"
    elif ($srcs | length) == 0 then "sources file declares no sources"
    elif ($ids | unique | length) != ($srcs | length) then "duplicate source id"
    elif ($srcs | map(.path) | unique | length) != ($srcs | length) then "duplicate source path"
    elif ($srcs | map(select((.id // "") | test("^[a-z][a-z0-9-]{0,31}$") | not)) | length) > 0
      then "every source id must match ^[a-z][a-z0-9-]{0,31}$"
    elif ($srcs | map(select((.path // "") | startswith("/data/") | not)) | length) > 0
      then "every source path must live under /data/"
    elif ($srcs | map(select((.repository // "") | test("^https://github\\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+\\.git$") | not)) | length) > 0
      then "every source repository must be an https github.com .git URL"
    elif ($srcs | map(select((.branch // "") == "")) | length) > 0
      then "every source must declare a branch"
    elif ($srcs | map(select((.name // "") == "")) | length) > 0
      then "every source must declare a name"
    elif ($srcs | map(select((.credential_env // "") | test("^[A-Z][A-Z0-9_]*$") | not)) | length) > 0
      then "every source must declare credential_env as an environment variable NAME"
    elif $default == "" then "sources file must declare default_source"
    elif ($ids | index($default)) == null
      then "default_source names a source that is not in the file"
    else "" end' "$SOURCES_FILE")"
# END sources validator
[[ -z "$sources_error" ]] || fail "$SOURCES_FILE: $sources_error"

DEFAULT_SOURCE="$(jq -r '.default_source' "$SOURCES_FILE")"
readonly DEFAULT_SOURCE

# Parallel arrays, indexed together; jq output is read once rather than
# re-queried inside every loop.
SOURCE_IDS=(); SOURCE_NAMES=(); SOURCE_REPOS=()
SOURCE_BRANCHES=(); SOURCE_PATHS=(); SOURCE_CREDENTIAL_ENVS=(); SOURCE_FEDERATED=()
while IFS=$'\t' read -r s_id s_name s_repo s_branch s_path s_cred s_fed; do
  SOURCE_IDS+=("$s_id");        SOURCE_NAMES+=("$s_name")
  SOURCE_REPOS+=("$s_repo");    SOURCE_BRANCHES+=("$s_branch")
  SOURCE_PATHS+=("$s_path");    SOURCE_CREDENTIAL_ENVS+=("$s_cred")
  SOURCE_FEDERATED+=("$s_fed")
done < <(jq -r '.sources[] | [.id, .name, .repository, .branch, .path, .credential_env, ((.federated // false) | tostring)] | @tsv' "$SOURCES_FILE")

readonly SOURCE_COUNT="${#SOURCE_IDS[@]}"
log_boot "sources file declares $SOURCE_COUNT source(s); default is $DEFAULT_SOURCE"

default_index=-1
for (( i = 0; i < SOURCE_COUNT; i++ )); do
  [[ "${SOURCE_IDS[$i]}" == "$DEFAULT_SOURCE" ]] && default_index="$i"
done
(( default_index >= 0 )) || fail "internal: default source not found after validation"

# --- Environment --------------------------------------------------------------
#
# The required set is derived from the sources file: every source names the
# variable that carries its credential, and a missing one fails the boot here
# rather than at the first push.

require_environment() {
  local missing=0
  local name

  for name in \
    DATABASE_URL \
    OPENAI_API_KEY \
    ANTHROPIC_API_KEY \
    GBRAIN_ADMIN_BOOTSTRAP_TOKEN \
    PORT; do
    if [[ -z "${!name:-}" ]]; then
      printf '[gbrain-entrypoint] ERROR: required environment variable %s is missing\n' "$name" >&2
      missing=1
    fi
  done

  local i
  for (( i = 0; i < SOURCE_COUNT; i++ )); do
    name="${SOURCE_CREDENTIAL_ENVS[$i]}"
    if [[ -z "${!name:-}" ]]; then
      printf '[gbrain-entrypoint] ERROR: source %s declares credential_env %s, which is missing\n' \
        "${SOURCE_IDS[$i]}" "$name" >&2
      missing=1
    fi
  done

  (( missing == 0 )) || exit 64
}

require_environment

[[ "${GBRAIN_HOME:-}" == "$EXPECTED_GBRAIN_HOME" ]] || \
  fail "GBRAIN_HOME must be $EXPECTED_GBRAIN_HOME"
# Port 5432 is asserted, not merely allowed: Gbrain treats any :6543 URL as a
# transaction pooler and disables prepared statements for it.
[[ "$DATABASE_URL" =~ ^postgres(ql)?://.+@[^@/]+:5432/[^/]+$ ]] || \
  fail "DATABASE_URL must be a direct connection of the form user:password@host:5432/database?sslmode=disable"
# Gbrain requires TLS to any Postgres host not on this machine, Docker service
# names included. Postgres is reachable only on the internal compose network,
# so the URL opts out explicitly; requiring the parameter turns a deep
# connection error into this message.
[[ "$DATABASE_URL" == *"?sslmode="* || "$DATABASE_URL" == *"&sslmode="* ]] || \
  fail "DATABASE_URL must set sslmode (Gbrain requires TLS to non-local hosts); append ?sslmode=disable for the internal compose network"
# Gbrain reads this variable on its own and would route DDL and bulk writes to
# it, splitting one brain across two databases without any error.
[[ -z "${GBRAIN_DIRECT_DATABASE_URL:-}" ]] || \
  fail "KataBrain uses one direct database connection; unset GBRAIN_DIRECT_DATABASE_URL"
[[ "$GBRAIN_ADMIN_BOOTSTRAP_TOKEN" =~ ^[A-Za-z0-9_-]{32,}$ ]] || \
  fail "GBRAIN_ADMIN_BOOTSTRAP_TOKEN must be at least 32 characters using letters, digits, underscore, or hyphen"
[[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT >= 1 && PORT <= 65535 )) || \
  fail "PORT must be an integer from 1 through 65535"
[[ "${GBRAIN_AUTOPILOT_ENABLED:-}" == "true" || \
   "${GBRAIN_AUTOPILOT_ENABLED:-}" == "false" ]] || \
  fail "GBRAIN_AUTOPILOT_ENABLED must be true or false"
[[ "${GBRAIN_AUTOPILOT_INTERVAL_SECONDS:-}" =~ ^[0-9]+$ ]] && \
  (( GBRAIN_AUTOPILOT_INTERVAL_SECONDS >= 300 && \
     GBRAIN_AUTOPILOT_INTERVAL_SECONDS <= 86400 )) || \
  fail "GBRAIN_AUTOPILOT_INTERVAL_SECONDS must be between 300 and 86400"

mark "assertions done"

data_mount_target="$(findmnt --noheadings --output TARGET --target /data 2>/dev/null | head -n 1 || true)"
[[ "$data_mount_target" == "/data" ]] || \
  fail "a persistent volume must be mounted at exactly /data"

# A fresh volume is root-owned. Create and transfer only the approved persistent
# paths, then replace the root bootstrap with tini running as the unprivileged
# bun user, so tini and every long-lived child share one UID and signals
# forward cleanly. Knowledge checkouts are not pre-created: the clone below
# requires the final path not to exist.
if (( EUID == 0 )); then
  mkdir -p "$EXPECTED_CONFIG_DIR"
  chown bun:bun /data "$EXPECTED_CONFIG_DIR"
  chmod 0750 /data
  chmod 0700 "$EXPECTED_CONFIG_DIR"
  for (( i = 0; i < SOURCE_COUNT; i++ )); do
    if [[ -d "${SOURCE_PATHS[$i]}" ]]; then
      chown bun:bun "${SOURCE_PATHS[$i]}"
    fi
  done
  exec gosu bun /usr/bin/tini -- "$0" "$@"
fi

[[ "$EUID" -ne 0 ]] || fail "Gbrain must not run as root"

export GBRAIN_DATABASE_URL="$DATABASE_URL"

# Bootstrap credentials live in a private directory on /data, not /tmp, so the
# boot does not depend on /tmp semantics. /data persists, so the directory is
# always removed on exit, including after a crash.
bootstrap_directory="$(mktemp -d /data/.gbrain-bootstrap.XXXXXX)"
recovery_clone_directory=""

cleanup_bootstrap_credentials() {
  if [[ -n "${recovery_clone_directory:-}" && -d "$recovery_clone_directory" ]]; then
    rm -rf -- "$recovery_clone_directory"
  fi
  if [[ -n "${bootstrap_directory:-}" && -d "$bootstrap_directory" ]]; then
    rm -rf -- "$bootstrap_directory"
  fi
}

# A signal must clean up AND terminate. Bash resumes execution after a trap
# handler unless the handler exits, so a plain `trap cleanup TERM` would delete
# the credentials mid-boot and carry on without them.
on_fatal_signal() {
  local signal_name="$1" signal_status="$2"
  cleanup_bootstrap_credentials
  printf '[gbrain-entrypoint] ERROR: received SIG%s during startup; aborting rather than continuing without bootstrap credentials\n' \
    "$signal_name" >&2
  exit "$signal_status"
}
trap cleanup_bootstrap_credentials EXIT
trap 'on_fatal_signal INT 130' INT
trap 'on_fatal_signal TERM 143' TERM
trap 'on_fatal_signal HUP 129' HUP
umask 077

# One PAT file and one credential file per source. A source's credential is
# never visible to another source's git invocation, so a misrouted write fails
# at the boundary instead of reaching the wrong repository.
declare -a SOURCE_PAT_FILES=() SOURCE_CREDENTIAL_FILES=()
for (( i = 0; i < SOURCE_COUNT; i++ )); do
  cred_name="${SOURCE_CREDENTIAL_ENVS[$i]}"
  pat_file="$bootstrap_directory/pat-${SOURCE_IDS[$i]}"
  cred_file="$bootstrap_directory/git-credentials-${SOURCE_IDS[$i]}"
  printf '%s\n' "${!cred_name}" > "$pat_file"
  printf 'https://x-access-token:%s@github.com\n' "${!cred_name}" > "$cred_file"
  chmod 0600 "$pat_file" "$cred_file"
  SOURCE_PAT_FILES+=("$pat_file")
  SOURCE_CREDENTIAL_FILES+=("$cred_file")
done

# The long-lived server has no need for the raw credential values.
for (( i = 0; i < SOURCE_COUNT; i++ )); do
  unset "${SOURCE_CREDENTIAL_ENVS[$i]}"
done

if [[ ! -f "$EXPECTED_CONFIG_DIR/config.json" ]]; then
  log "initializing the Gbrain configuration"
  # Reads GBRAIN_DATABASE_URL (exported above) rather than --url, which keeps
  # the password out of the process list.
  #
  # --db-only: left alone, a fresh brain binds its default source to a Git-less
  # content directory inside /data/.gbrain and activates managed persistence
  # there. KataBrain's canonical root is the knowledge repository checkout, so
  # the source starts with no path, the reconcile below attaches the checkout,
  # and `kb up` activates managed persistence on it.
  run_gbrain init \
    --non-interactive \
    --db-only \
    --embedding-model openai:text-embedding-3-large \
    --embedding-dimensions 1536 \
    --expansion-model anthropic:claude-haiku-4-5-20251001 \
    --chat-model anthropic:claude-sonnet-5 \
    --json
else
  log "applying pending Gbrain schema migrations"
  run_gbrain init --migrate-only --json
fi

mark "database ready (init/migrate complete)"

# Independent single-row writes to distinct config keys, each paying a full
# CLI spawn (~1s). They run concurrently in waves: no ordering dependency, one
# idempotent upsert each, and the wave cap bounds peak memory. Every writer's
# exit status is reaped, and any failure aborts the boot.
readonly CONFIG_SET_MAX_CONCURRENT=4
config_set_pids=()
config_set_keys=()
config_flush() {
  local i
  for i in "${!config_set_pids[@]}"; do
    wait "${config_set_pids[$i]}" || \
      fail "config set failed for key: ${config_set_keys[$i]}"
  done
  config_set_pids=()
  config_set_keys=()
}
config_set() {
  (( ${#config_set_pids[@]} < CONFIG_SET_MAX_CONCURRENT )) || config_flush
  run_gbrain config set "$@" &
  config_set_pids+=("$!")
  config_set_keys+=("$1")
}

config_set search.mode "$GBRAIN_SEARCH_MODE"
config_set search.reranker.enabled false
# Gbrain's database-backed model resolver evaluates explicit tier overrides
# before its built-in defaults; the init-time --chat-model is only a fallback,
# so every tier is persisted here.
config_set models.tier.utility anthropic:claude-haiku-4-5-20251001
config_set models.tier.reasoning anthropic:claude-sonnet-5
config_set models.tier.deep anthropic:claude-sonnet-5
config_set models.tier.subagent anthropic:claude-sonnet-5
# Releases of this repository are the update path: Gbrain only notifies.
config_set self_upgrade.mode notify
config_set autopilot.nightly_quality_probe false
config_flush

# The creator pack enables the pack-gated dream-cycle phases (extract_atoms,
# synthesize_concepts); without it they skip silently as not_in_active_pack.
# `schema use` validates the pack and writes schema_pack into the config file
# on the persistent volume (`config set schema_pack` is not an allowed key).
run_gbrain schema use gbrain-creator

# --- Per-source lifecycle -----------------------------------------------------
#
# Every check runs per source, in file order. A failure on ANY source aborts the
# whole boot: serving the healthy sources is how one silently disappears.

mark "config applied"
sources_json="$(run_gbrain sources list --json)"

# Clones a source's checkout into a scratch directory, then moves it into place,
# with hardened git flags. The EXIT trap removes the scratch directory if the
# boot fails before the move.
clone_source_checkout() {
  local s_id="$1" s_repo="$2" s_branch="$3" s_cred_file="$4" s_path="$5"
  recovery_clone_directory="$(mktemp -d /data/.knowledge-clone.XXXXXX)"
  GIT_TERMINAL_PROMPT=0 \
  GIT_CONFIG_COUNT=1 \
  GIT_CONFIG_KEY_0=credential.helper \
  GIT_CONFIG_VALUE_0="store --file $s_cred_file" \
    git \
      -c http.followRedirects=false \
      -c protocol.file.allow=never \
      -c protocol.ext.allow=never \
      clone \
      --no-recurse-submodules \
      --depth=1 \
      --branch "$s_branch" \
      -- "$s_repo" "$recovery_clone_directory"
  [[ -d "$recovery_clone_directory/.git" ]] || \
    fail "clone for $s_id completed without a Git checkout"
  [[ ! -e "$s_path" ]] || \
    fail "$s_path appeared during the clone; refusing to overwrite it"
  mv "$recovery_clone_directory" "$s_path"
  recovery_clone_directory=""
}

# A brain initialized with --db-only seeds a `default` source with no local
# path, and no Gbrain command attaches a path to an existing source. On that
# first boot only (the seeded row, path still NULL), the path and name come
# from the sources file; the clone below then fills the empty volume.
attach_seeded_source() {
  local s_id="$1" s_path="$2" s_name="$3" attached
  # Bun's built-in client, the one Gbrain itself uses; values are bound
  # parameters, never spliced into the statement.
  attached="$(
    KATABRAIN_SOURCE_ID="$s_id" KATABRAIN_SOURCE_PATH="$s_path" KATABRAIN_SOURCE_NAME="$s_name" bun -e '
const { GBRAIN_DATABASE_URL: url, KATABRAIN_SOURCE_ID: id, KATABRAIN_SOURCE_PATH: path, KATABRAIN_SOURCE_NAME: name } = process.env;
const sql = new Bun.SQL(url, { max: 1 });
const rows = await sql`UPDATE sources SET local_path = ${path}, name = ${name}
  WHERE id = ${id} AND local_path IS NULL RETURNING id`;
await sql.close();
console.log(rows.length);'
  )" || fail "source $s_id: could not attach $s_path to the seeded source"
  [[ "$attached" == "1" ]] || fail "source $s_id: expected to attach exactly one seeded source, attached ${attached:-none}"
}

for (( i = 0; i < SOURCE_COUNT; i++ )); do
  s_id="${SOURCE_IDS[$i]}"
  s_name="${SOURCE_NAMES[$i]}"
  s_repo="${SOURCE_REPOS[$i]}"
  s_branch="${SOURCE_BRANCHES[$i]}"
  s_path="${SOURCE_PATHS[$i]}"
  s_cred_file="${SOURCE_CREDENTIAL_FILES[$i]}"
  federated_flag=()
  [[ "${SOURCE_FEDERATED[$i]}" == "true" ]] && federated_flag=(--federated)

  log "source $s_id: reconciling"

  if jq -e --arg id "$s_id" 'any(.sources[]; .id == $id)' <<<"$sources_json" >/dev/null; then
    registered_path="$(jq -r --arg id "$s_id" \
      '.sources[] | select(.id == $id) | .local_path' <<<"$sources_json")"
    if [[ "$registered_path" == "null" && "$s_id" == "default" ]]; then
      log "source $s_id: attaching $s_path to the source every new brain seeds"
      attach_seeded_source "$s_id" "$s_path" "$s_name"
      registered_path="$s_path"
    fi
    [[ "$registered_path" == "$s_path" ]] || \
      fail "source $s_id is registered at an unexpected local path: $registered_path"

    if [[ ! -d "$s_path/.git" ]]; then
      if [[ -e "$s_path" ]]; then
        [[ -d "$s_path" ]] || fail "$s_path exists and is not a directory"
        [[ -z "$(find "$s_path" -mindepth 1 -maxdepth 1 -print -quit)" ]] || \
          fail "source $s_id exists, but its checkout path contains non-Git data"
        rmdir "$s_path"
      fi

      log "source $s_id: restoring the missing checkout"
      clone_source_checkout "$s_id" "$s_repo" "$s_branch" "$s_cred_file" "$s_path"
    fi
  else
    if [[ -d "$s_path/.git" ]]; then
      log "source $s_id: registering the existing checkout"
      run_gbrain sources add "$s_id" \
        --path "$s_path" \
        --name "$s_name" \
        "${federated_flag[@]}"
    else
      if [[ -e "$s_path" ]]; then
        [[ -d "$s_path" ]] || fail "$s_path exists and is not a directory"
        [[ -z "$(find "$s_path" -mindepth 1 -maxdepth 1 -print -quit)" ]] || \
          fail "$s_path exists but is not an initialized Git checkout"
        rmdir "$s_path"
      fi

      log "source $s_id: cloning and registering $s_repo"
      clone_source_checkout "$s_id" "$s_repo" "$s_branch" "$s_cred_file" "$s_path"
      run_gbrain sources add "$s_id" \
        --path "$s_path" \
        --name "$s_name" \
        "${federated_flag[@]}"
    fi
  fi

  remote_url="$(git -C "$s_path" remote get-url origin)"
  [[ "$remote_url" == "$s_repo" ]] || \
    fail "source $s_id has an unexpected origin URL: $remote_url"
  current_branch="$(git -C "$s_path" branch --show-current)"
  [[ "$current_branch" == "$s_branch" ]] || \
    fail "source $s_id must be on branch $s_branch (found: $current_branch)"

  git -C "$s_path" config user.name "$GBRAIN_GIT_AUTHOR_NAME"
  git -C "$s_path" config user.email "$GBRAIN_GIT_AUTHOR_EMAIL"
  mark "source $s_id reconciled"
done

mark "all sources reconciled"
run_gbrain sources default "$DEFAULT_SOURCE"

# --- Credentials and hardening ------------------------------------------------
#
# Gbrain's credential wiring APPENDS to $GBRAIN_HOME/.gbrain/git-credentials and
# never removes a line, while git's store helper returns the FIRST match for a
# host. Without a purge, a rotated token lands below the expired one and every
# push keeps using the dead token. Purging, then re-seeding from the
# environment, makes the environment the single authority on every boot.
#
# Gbrain strips GIT_CONFIG_* from every git it spawns, so each checkout is
# pointed at the re-seeded store directly. The lines use the exact format
# Gbrain writes, so it sees them as already wired.
log "wiring the knowledge-repository credentials"
rm -f "$EXPECTED_CONFIG_DIR/git-credentials"
for (( i = 0; i < SOURCE_COUNT; i++ )); do
  rm -f "$EXPECTED_CONFIG_DIR/.source-${SOURCE_IDS[$i]}-hardened-"*
done
(
  umask 077
  for (( i = 0; i < SOURCE_COUNT; i++ )); do
    cat "${SOURCE_CREDENTIAL_FILES[$i]}"
  done | sort -u > "$EXPECTED_CONFIG_DIR/git-credentials"
)
for (( i = 0; i < SOURCE_COUNT; i++ )); do
  git -C "${SOURCE_PATHS[$i]}" config credential.helper \
    "store --file $EXPECTED_CONFIG_DIR/git-credentials"
done

# Gbrain refuses page writes to a Postgres source until a managed writer owns
# it (owner_unavailable). Managed persistence is activated once, by the
# operator, on a quiesced brain; the writer then commits and pushes page writes
# itself, authenticating with the store above. `sources harden` refuses on a
# managed source, so it runs only while the brain is still classic. Startup
# never claims or activates, and a failed status read aborts the boot.
writer_enabled="$(run_gbrain sources writer status --json | jq -r '.enabled')"
if [[ "$writer_enabled" == "true" ]]; then
  log "managed persistence is active: the writer commits and pushes page writes; sources harden does not run"
else
  [[ "$writer_enabled" == "false" ]] || \
    fail "could not read managed persistence state from sources writer status (got: $writer_enabled)"
  for (( i = 0; i < SOURCE_COUNT; i++ )); do
    log "source ${SOURCE_IDS[$i]}: hardening"
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0=credential.helper \
    GIT_CONFIG_VALUE_0="store --file ${SOURCE_CREDENTIAL_FILES[$i]}" \
      run_gbrain sources harden "${SOURCE_IDS[$i]}" \
        --pat-file "${SOURCE_PAT_FILES[$i]}" \
        --branch "${SOURCE_BRANCHES[$i]}" \
        --no-cron \
        --json
    mark "source ${SOURCE_IDS[$i]} hardened"
  done
fi

mark "all sources ready"
cleanup_bootstrap_credentials
trap - EXIT INT TERM HUP

# The durability digest runs concurrently with server startup. It is pure
# diagnostics and deliberately non-fatal: failing the boot on a dirty tree
# would turn silent drift into a certain outage. The child is reparented to
# tini (PID 1, TINI_SUBREAPER=1), which reaps it.
log "running the boot self-check (concurrent with startup)"
/usr/local/bin/gbrain-selfcheck || true &

mark "pre-listen total; handing off to the server"

export GBRAIN_KNOWLEDGE_DIR="${SOURCE_PATHS[$default_index]}"

if [[ "$GBRAIN_AUTOPILOT_ENABLED" == "true" ]]; then
  log "starting supervised Gbrain ${GBRAIN_VERSION} (${GBRAIN_REVISION:0:12}) with autopilot"
  exec /usr/local/bin/gbrain-supervisor
fi

log "starting HTTP-only Gbrain ${GBRAIN_VERSION} (${GBRAIN_REVISION:0:12}) on port $PORT"
exec bun "$GBRAIN_CLI" serve \
  --http \
  --port "$PORT" \
  --bind 0.0.0.0 \
  --public-url "$GBRAIN_PUBLIC_URL" \
  --suppress-bootstrap-token

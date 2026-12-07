# shellcheck shell=bash
#
# kb backup and kb restore: one encrypted file holds the whole deployment.
#
#   ./kb backup [--to DIR]     the database, the brain's and the agent's volumes,
#                              the settings and the secrets, in one file
#   ./kb backup list           this instance's backups, newest first
#   ./kb backup key            the recovery passphrase, to keep in your password manager
#   ./kb backup schedule [HH:MM] / unschedule
#   ./kb restore --test FILE   proves the file restores, in a throwaway brain
#   ./kb restore FILE          replaces this brain's data with the file's
#
# The database is dumped live (pg_dump is transactional); each volume is
# archived while its container is paused for a moment, so a checkout or a
# SQLite file is never caught mid-write. The archive is encrypted with
# AES-256 and a passphrase from the secret store (PBKDF2, 600,000 rounds), so
# the file can live in a synced folder or on another disk. On this machine the
# passphrase comes from the store; on a new one, from you.

readonly KB_BACKUP_FORMAT=1
readonly KB_BACKUP_ITER=600000
# Secrets tied to the data in the backup: the agent's client secret only works
# against the client registration in the restored database. A restore puts
# these back; every other secret is kept as it is now, and restored only where
# it is missing (a new machine).
readonly KB_BACKUP_BOUND_SECRETS="agent-client-secret"

kb_backup_dir() { printf '%s' "${KATABRAIN_BACKUP_DIR:-$KB_CONFIG_DIR/backups}"; }

# --- The backup directory ----------------------------------------------------------
#
# macOS keeps a program that launchd starts (the nightly backup, the routine
# update and its rollback) off an external drive until that program was
# granted access, and once it has asked with nobody there to answer, it
# refuses silently. Docker Desktop holds that access already, so kb touches
# backups only through a throwaway container: the pinned Postgres image, which
# the database already uses, running as this user, without network. Linux
# takes the same path, so there is one to test.

# kb_dir_sh [-i] <dir> <script> [args...]: a POSIX sh script run in <dir>, in
# that container. Its stdout passes through; with -i, so does stdin, which
# is otherwise kept from the container (it would eat a prompt's answer).
kb_dir_sh() {
  local stdin=0 dir script
  if [[ "$1" == -i ]]; then stdin=1; shift; fi
  dir="$1" script="$2"
  shift 2
  local run=("$KB_DOCKER" run --rm --network none --user "$(id -u):$(id -g)" -v "$dir:/d"
    --entrypoint sh "$PGVECTOR_IMAGE" -c "umask 077; cd /d && $script" sh "$@")
  if (( stdin )); then "${run[@]:0:2}" -i "${run[@]:2}"; else "${run[@]}" < /dev/null; fi
}

# kb_abs_dir <file>: the absolute directory of <file>, which a bind mount needs.
kb_abs_dir() { (cd "$(dirname "$1")" 2>/dev/null && pwd) || dirname "$1"; }

# kb_backup_put <name>: stdin becomes <name> in the backup directory, written
# as <name>.partial and renamed once complete. Prints its size in bytes.
kb_backup_put() {
  kb_dir_sh -i "$(kb_backup_dir)" \
    'if cat > "$1.partial" && mv "$1.partial" "$1"; then wc -c < "$1"; else rm -f "$1.partial"; exit 1; fi' "$1"
}

# kb_backup_names: "<name> <bytes>" for each of this instance's backups in the
# backup directory, newest first.
kb_backup_names() {
  kb_dir_sh "$(kb_backup_dir)" \
    'for f in katabrain-"$1"-*.kbbackup; do [ -f "$f" ] && printf "%s %s\n" "$f" "$(wc -c < "$f")"; done; true' \
    "$KB_INSTANCE" | sort -r
}

kb_backup_exists() { kb_dir_sh "$(kb_abs_dir "$1")" 'test -f "$1"' "$(basename "$1")"; }
kb_backup_read() { kb_dir_sh "$(kb_abs_dir "$1")" 'cat -- "$1"' "$(basename "$1")"; }

kb_cmd_backup() {
  local sub="${1:-}"
  case "$sub" in
    ""|--to) kb_backup_run "$@" ;;
    list) kb_backup_list ;;
    key) kb_backup_key ;;
    schedule) shift; kb_backup_schedule "${1:-03:30}" ;;
    unschedule) kb_backup_unschedule ;;
    *) die "usage: ./kb backup [--to DIR] | list | key | schedule [HH:MM] | unschedule" ;;
  esac
}

kb_cmd_restore() {
  local file="" test=0 yes=0 arg
  for arg in "$@"; do
    case "$arg" in
      --test) test=1 ;;
      --yes) yes=1 ;;
      -*) die "usage: ./kb restore [--test] FILE" ;;
      *) file="$arg" ;;
    esac
  done
  [[ -n "$file" ]] || die "usage: ./kb restore [--test] FILE  (./kb backup list shows them)"
  kb_restore "$file" "$test" "$yes"
}

kb_sha256() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi; }

# --- Backup -------------------------------------------------------------------------

# A backup that fails, from any step, leaves backup.failed for the alerts and
# doctor; the next one that succeeds removes it.
# kb_copy_agent_tools <from> <to>: the agent's tools folder, without the
# top-level entries its .backupignore names (one name or glob per line, #
# comments): a large program you can download again need not fill every
# backup. What is left out is said.
kb_copy_agent_tools() {
  local from="$1" to="$2" entry name pattern skip skipped=""
  local patterns=()
  if [[ -f "$from/.backupignore" ]]; then
    while IFS= read -r pattern || [[ -n "$pattern" ]]; do
      pattern="${pattern%%#*}"
      pattern="${pattern#"${pattern%%[![:space:]]*}"}"
      pattern="${pattern%"${pattern##*[![:space:]]}"}"
      [[ -z "$pattern" ]] || patterns+=("$pattern")
    done < "$from/.backupignore"
  fi
  mkdir -p "$to"
  for entry in "$from"/* "$from"/.[!.]* "$from"/..?*; do
    [[ -e "$entry" || -L "$entry" ]] || continue
    name="${entry##*/}"
    skip=0
    for pattern in ${patterns[@]+"${patterns[@]}"}; do
      # shellcheck disable=SC2053 # the pattern is a glob on purpose
      [[ "$name" == $pattern ]] && skip=1
    done
    if (( skip )); then
      skipped+="${skipped:+, }$name"
    else
      cp -Rp "$entry" "$to/"
    fi
  done
  [[ -z "$skipped" ]] || say "  left out of the backup, as the agent's .backupignore asks: $skipped"
}

kb_backup_finish() {
  local rc=$?
  kb_backup_cleanup
  if (( rc != 0 )); then date +%s > "$KB_CONFIG_DIR/backup.failed" 2>/dev/null || true; fi
}

KB_PAUSED=""
kb_backup_cleanup() {
  local container
  for container in $KB_PAUSED; do "$KB_DOCKER" unpause "$container" >/dev/null 2>&1 || true; done
  KB_PAUSED=""
  [[ -z "${KB_BACKUP_WORK:-}" ]] || rm -rf "$KB_BACKUP_WORK"
}

kb_backup_run() {
  local to=""
  if [[ "${1:-}" == --to ]]; then
    to="${2:-}"
    [[ -n "$to" ]] || die "usage: ./kb backup --to DIR"
  fi
  trap kb_backup_finish EXIT
  kb_brain_prepare
  kb_require_secret_store
  kb_guard_foreign_project
  kb_brain_running || die "the brain is not running; a backup reads it live: ./kb up first"
  if [[ -n "$to" ]]; then
    mkdir -p "$to" || die "cannot create $to"
    KATABRAIN_BACKUP_DIR="$(cd "$to" && pwd)"
    kb_write_settings
    ok "backups go to $KATABRAIN_BACKUP_DIR from now on"
  fi
  local dir new_key=0 passphrase
  dir="$(kb_backup_dir)"
  # Docker creates a missing directory itself; here first, where it can.
  mkdir -p "$dir" 2>/dev/null || true
  kb_dir_sh "$dir" 'chmod 0700 . 2>/dev/null; : > .kb-write-test && rm -f .kb-write-test' ||
    die "cannot write backups to $dir"
  if ! passphrase="$(secret_get backup-passphrase)"; then
    passphrase="$(secret_generate backup-passphrase)"
    secret_set backup-passphrase "$passphrase"
    new_key=1
  fi

  KB_BACKUP_WORK="$(mktemp -d)"
  chmod 0700 "$KB_BACKUP_WORK"
  local work="$KB_BACKUP_WORK"

  step "Backing up \"$KB_INSTANCE\""
  kb_compose exec -T postgres pg_dump -U gbrain -Fc gbrain > "$work/postgres.dump" ||
    die "pg_dump failed"
  ok "database dumped ($(kb_human_size "$work/postgres.dump"))"
  kb_backup_volume gbrain gbrain-data "$work/gbrain-data.tar"
  local agent=no
  if kb_agent_enabled && "$KB_DOCKER" volume inspect "${KB_INSTANCE}_agent-data" >/dev/null 2>&1; then
    kb_backup_volume agent agent-data "$work/agent-data.tar"
    agent=yes
  fi
  kb_backup_settle

  mkdir -p "$work/config"
  cp "$KB_SETTINGS" "$work/config/settings.env"
  cp "$KB_SOURCES" "$work/config/sources.json"
  # The programs you wrote for the agent live only on this machine.
  if [[ -d "$(kb_agent_tools_dir)" ]] && [[ -n "$(ls -A "$(kb_agent_tools_dir)" 2>/dev/null)" ]]; then
    kb_copy_agent_tools "$(kb_agent_tools_dir)" "$work/config/agent-tools"
  fi
  # Every secret in use except the passphrase itself, which would be useless
  # inside the file it opens.
  (
    umask 077
    {
      while IFS= read -r name; do
        [[ "$name" != backup-passphrase ]] && kb_secret_in_use "$name" || continue
        value="$(secret_get "$name")" || continue
        printf '%s=%s\n' "$name" "$value"
      done < <(secret_names)
      # The agent's own keys (./kb agent keys).
      if [[ "${KATABRAIN_AGENT:-}" == yes ]]; then
        for name in ${KATABRAIN_AGENT_KEYS:-}; do
          value="$(secret_get "$(kb_agent_key_secret "$name")")" || continue
          printf 'agent-key-%s=%s\n' "$name" "$value"
        done
      fi
    } > "$work/secrets.env"
  )

  local facts pages clients
  facts="$(kb_compose exec -T -u bun gbrain sh -c \
    'printf "%s %s" "$(gbrain health --json 2>/dev/null | jq -r ".page_count // 0")" \
       "$(gbrain auth clients --json 2>/dev/null | jq -r "[.clients[]? | select(.revoked | not)] | length")"' 2>/dev/null || true)"
  pages="${facts%% *}" clients="${facts##* }"
  {
    printf 'KB_BACKUP_FORMAT=%s\n' "$KB_BACKUP_FORMAT"
    printf 'INSTANCE=%s\n' "$KB_INSTANCE"
    printf 'CREATED_AT=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'GBRAIN_VERSION=%s\n' "$GBRAIN_VERSION"
    printf 'OPENCLAW_VERSION=%s\n' "$OPENCLAW_VERSION"
    printf 'PAGES=%s\n' "${pages:-?}"
    printf 'CLIENTS=%s\n' "${clients:-?}"
    printf 'AGENT=%s\n' "$agent"
  } > "$work/manifest.env"
  ( cd "$work" && find . -type f ! -name SHA256SUMS | sort | sed 's#^\./##' | while IFS= read -r f; do kb_sha256 "$f"; done ) \
    > "$work/SHA256SUMS"

  # Names have one-second resolution and sort by time; two backups in the
  # same second (an update's, then a rollback's) must not share one.
  local existing name size file
  existing="$(kb_backup_names | cut -d' ' -f1)"
  name="katabrain-$KB_INSTANCE-$(date -u +%Y%m%dT%H%M%SZ).kbbackup"
  while grep -qxF "$name" <<<"$existing"; do
    sleep 1
    name="katabrain-$KB_INSTANCE-$(date -u +%Y%m%dT%H%M%SZ).kbbackup"
  done
  size="$( (
    tar -C "$work" -czf - . |
      openssl enc -aes-256-cbc -pbkdf2 -iter "$KB_BACKUP_ITER" -salt -pass fd:3 3< <(printf '%s' "$passphrase")
  ) | kb_backup_put "$name")" || die "could not write the backup to $dir"
  file="$dir/$name"
  unset passphrase
  kb_backup_cleanup

  printf '%s %s\n' "$(date +%s)" "$file" > "$KB_CONFIG_DIR/backup.last"
  rm -f "$KB_CONFIG_DIR/backup.failed"
  kb_backup_prune
  ok "$(kb_human_bytes "${size//[!0-9]/}") written to $file (${pages:-?} pages, ${clients:-?} clients$([[ $agent == yes ]] && printf ', the agent'))"
  if (( new_key )); then
    warn "first backup: the recovery passphrase is in $(kb_secret_store_name)."
    warn "To restore on another machine you need it too: save ./kb backup key in your password manager."
  fi
  next "./kb restore --test $file  proves it restores"
}

# Docker reports a paused container unhealthy until its next health check, up
# to a minute after it resumes. What runs after a backup (an update, doctor
# --fix) must see the real health, so the backup waits for every container it
# paused, once and after all volumes are archived, so the waits overlap.
KB_RESUMED=""
kb_backup_settle() {
  local container
  [[ -n "${KB_RESUMED// /}" ]] || return 0
  say "  waiting for the paused services' next health check (up to a minute)"
  for container in $KB_RESUMED; do
    kb_wait_healthy "$container" "$KB_HEALTH_SETTLE_SECONDS" ||
      warn "$container has not reported healthy since the pause; ./kb status"
  done
  KB_RESUMED=""
}

# kb_backup_volume <service> <volume> <out>: the volume as a tar, its
# container paused meanwhile, archived by the pinned Postgres image (it has tar).
kb_backup_volume() {
  local container="$KB_INSTANCE-$1-1" volume="${KB_INSTANCE}_$2" out="$3"
  "$KB_DOCKER" volume inspect "$volume" >/dev/null 2>&1 || die "no volume $volume"
  if [[ "$("$KB_DOCKER" inspect -f '{{.State.Running}}' "$container" 2>/dev/null)" == true ]] &&
      "$KB_DOCKER" pause "$container" >/dev/null 2>&1; then
    KB_PAUSED+=" $container"
  fi
  # GNU tar skips the sockets a running brain keeps under .gbrain/run, which a
  # restore does not need; it need not say so for each one.
  "$KB_DOCKER" run --rm --network none -v "$volume:/data:ro" --entrypoint tar "$PGVECTOR_IMAGE" \
    --warning=no-file-ignored -C /data -cf - . > "$out" || die "could not archive $volume"
  if [[ " $KB_PAUSED " == *" $container "* ]]; then
    "$KB_DOCKER" unpause "$container" >/dev/null 2>&1 || warn "could not unpause $container: docker unpause $container"
    KB_PAUSED="${KB_PAUSED/ $container/}"
    KB_RESUMED+=" $container"
  fi
  ok "$2 archived ($(kb_human_size "$out"))"
}

kb_human_size() { kb_human_bytes "$(wc -c < "$1" | tr -d ' ')"; }
kb_human_bytes() {
  local bytes="${1:-0}"
  if (( bytes >= 1048576 )); then printf '%s MB' $(( bytes / 1048576 )); else printf '%s KB' $(( (bytes + 1023) / 1024 )); fi
}

# Keeps the newest KATABRAIN_BACKUP_KEEP (default 14) of this instance's backups.
kb_backup_prune() {
  local keep="${KATABRAIN_BACKUP_KEEP:-14}" old=()
  [[ "$keep" =~ ^[0-9]+$ ]] && (( keep > 0 )) || keep=14
  while IFS= read -r name; do [[ -n "$name" ]] && old+=("$name"); done < <(kb_backup_names | cut -d' ' -f1 | tail -n +"$(( keep + 1 ))")
  (( ${#old[@]} > 0 )) || return 0
  kb_dir_sh "$(kb_backup_dir)" 'rm -f -- "$@"' "${old[@]}" || { warn "could not remove the oldest backups"; return 0; }
  ok "kept the newest $keep backups"
}

kb_backup_list() {
  kb_load_settings
  kb_load_pins
  kb_require_docker
  local dir names name size
  dir="$(kb_backup_dir)"
  step "Backups of \"$KB_INSTANCE\" in $dir"
  names="$(kb_backup_names)"
  [[ -n "$names" ]] || { say "  none yet"; next "./kb backup"; return 0; }
  while read -r name size; do say "  $name  $(kb_human_bytes "$size")"; done <<<"$names"
  next "./kb restore --test $dir/$(head -1 <<<"$names" | cut -d' ' -f1)"
}

kb_backup_key() {
  # After `kb uninstall` the settings are gone, and the passphrase stays for the
  # backups it kept: in the keychain or keyring, or in the file store's folder.
  if [[ -f "$KB_SETTINGS" ]]; then
    kb_load_settings
  elif [[ -f "$(kb_secret_file "$KB_KEYCHAIN_SERVICE" backup-passphrase)" ]]; then
    KATABRAIN_KEYSTORE=file
  fi
  kb_require_secret_store
  secret_get backup-passphrase || die "no backup yet, so no passphrase: ./kb backup"
  printf '\n'
}

# --- Restore ---------------------------------------------------------------------------

# kb_restore_open <file> <work>: decrypts and unpacks, then checks every file
# against the checksums inside.
kb_restore_open() {
  local file="$1" work="$2" passphrase
  if ! passphrase="$(secret_get backup-passphrase 2>/dev/null)"; then
    passphrase="$(ask_secret "Recovery passphrase (./kb backup key printed it on the old machine)")" ||
      die "restore cancelled"
  fi
  kb_backup_read "$file" |
    openssl enc -d -aes-256-cbc -pbkdf2 -iter "$KB_BACKUP_ITER" -pass fd:3 3< <(printf '%s' "$passphrase") 2>/dev/null |
    tar -xzf - -C "$work" 2>/dev/null || die "cannot open $file: wrong passphrase, or not a KataBrain backup"
  unset passphrase
  [[ -f "$work/manifest.env" && -f "$work/SHA256SUMS" ]] || die "$file is not a KataBrain backup"
  ( cd "$work" && kb_sha256 -c SHA256SUMS >/dev/null 2>&1 ) || die "$file is damaged: a checksum does not match"
  [[ "$(kb_manifest "$work" KB_BACKUP_FORMAT)" == "$KB_BACKUP_FORMAT" ]] ||
    die "$file was written by a newer kb; update this checkout"
}

kb_manifest() { sed -n "s/^$2=//p" "$1/manifest.env" | head -n 1; }

# kb_version_newer <a> <b>: true when dotted version a is newer than b.
kb_version_newer() {
  local IFS=. i x y
  local -a a b
  # shellcheck disable=SC2206
  a=($1) b=($2)
  for (( i = 0; i < ${#a[@]} || i < ${#b[@]}; i++ )); do
    x="${a[i]:-0}" y="${b[i]:-0}"
    x="${x//[!0-9]/}" y="${y//[!0-9]/}"
    (( 10#${x:-0} > 10#${y:-0} )) && return 0
    (( 10#${x:-0} < 10#${y:-0} )) && return 1
  done
  return 1
}

kb_restore() {
  local file="$1" test="$2" yes="$3" work
  # A new machine has no settings yet; the store comes from detection.
  kb_read_env_file "$KB_SETTINGS" "${KB_SETTING_KEYS[@]}" 2>/dev/null || true
  kb_load_pins
  kb_require_docker
  kb_require_secret_store
  kb_backup_exists "$file" || die "no backup at $file  (./kb backup list shows them)"
  work="$(mktemp -d)"
  chmod 0700 "$work"
  KB_BACKUP_WORK="$work"
  trap kb_backup_cleanup EXIT
  kb_restore_open "$file" "$work"

  local created pages clients from_gbrain from_openclaw
  created="$(kb_manifest "$work" CREATED_AT)" pages="$(kb_manifest "$work" PAGES)"
  clients="$(kb_manifest "$work" CLIENTS)" from_gbrain="$(kb_manifest "$work" GBRAIN_VERSION)"
  from_openclaw="$(kb_manifest "$work" OPENCLAW_VERSION)"
  ok "backup of \"$(kb_manifest "$work" INSTANCE)\" from $created: $pages pages, $clients clients, Gbrain $from_gbrain"
  # Gbrain's migrations only go forward: an older brain cannot open a newer
  # brain's database, while a newer one migrates an older database on start.
  if kb_version_newer "$from_gbrain" "$GBRAIN_VERSION"; then
    die "the backup comes from Gbrain $from_gbrain, newer than this checkout's $GBRAIN_VERSION; update the checkout first"
  fi
  # OpenClaw's state migrates forward only, like Gbrain's. A backup from
  # before v0.3.0 holds an AlphaClaw agent, which this release does not run:
  # its brain is restored, and the agent starts afresh.
  if [[ "$(kb_manifest "$work" AGENT)" == yes && -z "$(kb_manifest "$work" ALPHACLAW_VERSION)" ]] &&
      kb_version_newer "$from_openclaw" "$OPENCLAW_VERSION"; then
    die "the backup comes from OpenClaw $from_openclaw, newer than this checkout's $OPENCLAW_VERSION; update the checkout first"
  fi

  if (( test )); then
    kb_restore_test "$work" "$pages" "$clients"
  else
    kb_restore_live "$work" "$file" "$yes"
  fi
}

# --test: the backup restored into a throwaway brain beside this one, checked,
# then removed. It cannot push (its GitHub token is a dummy), runs no
# autopilot, and has its own database password and port.
kb_restore_test() {
  local work="$1" want_pages="$2" want_clients="$3"
  local project="${KB_INSTANCE}-restoretest" port cfg password admin_token
  port="$(kb_free_port 3190)"
  # The throwaway brain's own credentials, made once: Postgres keeps the
  # password it was first started with, and every later command must use it.
  password="$(openssl rand -hex 24)" admin_token="$(openssl rand -hex 32)"
  cfg="$work/test-config"
  mkdir -p "$cfg"
  cp "$work/config/sources.json" "$cfg/sources.json"

  tc() {
    (
      kb_compose_env
      unset COMPOSE_PROFILES
      export COMPOSE_PROJECT_NAME="$project" KATABRAIN_CONFIG_DIR="$cfg" KATABRAIN_PORT="$port" KATABRAIN_AUTOPILOT=false \
        KATABRAIN_BRAIN_URL="http://localhost:$port" KATABRAIN_BRAIN_RELAY_TARGET="gbrain:$port"
      kb_restore_test_secrets "$work" "$password" "$admin_token"
      exec "$KB_DOCKER" compose --project-directory "$KB_ROOT" -f "$KB_ROOT/compose.yaml" "$@"
    )
  }
  teardown() { tc down --volumes --remove-orphans >/dev/null 2>&1 || true; }

  step "Restoring into a throwaway brain (\"$project\", port $port)"
  teardown
  tc up --detach --wait postgres >/dev/null 2>&1 || { teardown; die "the test database did not start"; }
  if ! tc exec -T postgres pg_restore -U gbrain -d gbrain --no-owner --exit-on-error < "$work/postgres.dump"; then
    teardown
    die "the database dump did not restore"
  fi
  ok "database restored"
  kb_restore_volume "${project}_gbrain-data" "$project" gbrain-data "$work/gbrain-data.tar"
  if ! tc up --detach --wait --wait-timeout 600 gbrain >/dev/null 2>&1; then
    warn "the restored brain did not become healthy; its last log lines:"
    tc logs --tail 30 gbrain >&2 || true
    teardown
    die "the backup does not restore into a working brain"
  fi
  ok "the restored brain is healthy"

  local facts pages clients managed
  facts="$(tc exec -T -u bun gbrain sh -c \
    'printf "%s %s %s" "$(gbrain health --json 2>/dev/null | jq -r ".page_count // 0")" \
       "$(gbrain auth clients --json 2>/dev/null | jq -r "[.clients[]? | select(.revoked | not)] | length")" \
       "$(gbrain sources writer status --json 2>/dev/null | jq -r .enabled)"' 2>/dev/null || true)"
  read -r pages clients managed <<<"$facts"
  local failed=0
  if [[ "$pages" == "$want_pages" ]]; then ok "$pages pages, as backed up"; else warn "$pages pages, but the backup recorded $want_pages"; failed=1; fi
  if [[ "$clients" == "$want_clients" ]]; then ok "$clients clients, as backed up"; else warn "$clients clients, but the backup recorded $want_clients"; failed=1; fi
  if [[ "$managed" == true ]]; then ok "managed persistence state restored"; else warn "managed persistence is not active in the restored brain"; failed=1; fi
  # What kb up does after a live restore; without it every maintenance cycle
  # of the restored brain fails.
  if tc exec -T -u bun gbrain gbrain-restamp >/dev/null 2>&1; then
    ok "the restored checkout re-stamps, so maintenance runs"
  else
    warn "the restored checkout could not be re-stamped"; failed=1
  fi
  if [[ -f "$work/agent-data.tar" ]]; then
    if tar -tf "$work/agent-data.tar" 2>/dev/null | grep -q '^\./\.openclaw/openclaw\.json$'; then
      ok "the agent's volume is complete (its configuration is in it)"
    else
      warn "the agent's volume archive lacks .openclaw/openclaw.json"; failed=1
    fi
  fi
  teardown
  ok "throwaway brain removed"
  (( failed == 0 )) || die "the backup restored, but not completely; see the lines above"
  printf '%s %s\n' "$(date +%s)" "$file" > "$KB_CONFIG_DIR/restore.tested"
  next "nothing; this backup restores. ./kb restore FILE would put it in place"
}

# The throwaway brain's secrets: the backup's own model keys (proving the
# secrets in the file restore too), and new values for the rest.
# kb_restore_test_secrets <work> <database password> <admin token>
kb_restore_test_secrets() {
  local work="$1" password="$2" admin_token="$3"
  export KATABRAIN_SECRET_POSTGRES_PASSWORD="$password"
  export KATABRAIN_SECRET_DATABASE_URL="postgresql://gbrain:${password}@postgres:5432/gbrain?sslmode=disable"
  export KATABRAIN_SECRET_OPENAI_API_KEY="$(sed -n 's/^openai-api-key=//p' "$work/secrets.env")"
  export KATABRAIN_SECRET_ANTHROPIC_API_KEY="$(sed -n 's/^anthropic-api-key=//p' "$work/secrets.env")"
  export KATABRAIN_SECRET_ADMIN_TOKEN="$admin_token"
  export KATABRAIN_SECRET_GITHUB_PAT="restore-test-cannot-push"
}

# kb_restore_volume <volume> <project> <name> <tar>: a fresh volume, labeled
# as Compose and kb label their own, filled from the archive (owners kept).
kb_restore_volume() {
  local volume="$1" project="$2" name="$3" archive="$4"
  "$KB_DOCKER" volume rm "$volume" >/dev/null 2>&1 || true
  "$KB_DOCKER" volume create --label "com.docker.compose.project=$project" \
    --label "com.docker.compose.volume=$name" --label io.katabrain.kb=1 "$volume" >/dev/null ||
    die "could not create $volume"
  "$KB_DOCKER" run --rm -i --network none -v "$volume:/data" --entrypoint tar "$PGVECTOR_IMAGE" \
    -C /data -xpf - < "$archive" || die "could not restore $volume"
  ok "$name restored"
}

kb_restore_live() {
  local work="$1" file="$2" yes="$3"
  local fresh=0
  [[ -f "$KB_SETTINGS" ]] || fresh=1

  if (( ! yes )); then
    warn "this replaces everything \"$KB_INSTANCE\" holds now (database, brain and agent volumes)"
    warn "with the backup from $(kb_manifest "$work" CREATED_AT)."
    confirm "Restore it" || die "nothing changed"
  fi

  # A safety copy of what is about to be replaced, while it still exists.
  if (( ! fresh )) && kb_find_docker && kb_brain_running; then
    say "  taking a backup of the current state first"
    kb_self backup || die "could not back up the current state; nothing changed"
  fi

  if (( fresh )); then
    mkdir -p "$KB_CONFIG_DIR" && chmod 0700 "$KB_CONFIG_DIR"
    # The secret store is the machine's own choice, not the old one's.
    grep -v '^KATABRAIN_KEYSTORE=' "$work/config/settings.env" > "$KB_SETTINGS"
    cp "$work/config/sources.json" "$KB_SOURCES"
    chmod 0600 "$KB_SETTINGS"
    ok "settings restored to $KB_CONFIG_DIR"
  fi
  kb_load_settings
  # The agent's tools come back where there are none; ones here are kept.
  local tools
  tools="$(kb_agent_tools_dir)"
  if [[ -d "$work/config/agent-tools" ]] && [[ -z "$(ls -A "$tools" 2>/dev/null)" ]]; then
    mkdir -p "$tools" && chmod 0700 "$tools"
    cp -Rp "$work/config/agent-tools/." "$tools/"
    ok "the agent's tools restored to $tools"
  fi
  kb_require_secret_store

  # Only the secrets kb knows, each in the shape kb expects: a backup is data
  # from outside this machine, and these values land in the secret store.
  local line name value key
  while IFS= read -r line; do
    name="${line%%=*}" value="${line#*=}"
    # Secrets of AlphaClaw's dashboard and webhooks, in backups from before v0.3.0.
    case "$name" in setup-password|webhook-token) continue ;; esac
    if [[ "$name" =~ ^agent-key-([A-Z][A-Z0-9_]*)$ ]]; then
      key="${BASH_REMATCH[1]}"
      name="$(kb_agent_key_secret "$key")"
      if secret_shape "$name" "$value"; then
        secret_has "$name" || secret_set "$name" "$value"
        [[ " ${KATABRAIN_AGENT_KEYS:-} " == *" $key "* ]] ||
          KATABRAIN_AGENT_KEYS="${KATABRAIN_AGENT_KEYS:+$KATABRAIN_AGENT_KEYS }$key"
      else
        warn "ignored the backup's agent key $key: it is not one line of printable characters"
      fi
      continue
    fi
    if [[ "$name" == backup-passphrase ]] || ! secret_field "$name" 1 >/dev/null; then
      warn "ignored an entry the backup should not hold: ${name:0:40}"
      continue
    fi
    if ! secret_shape "$name" "$value"; then
      warn "ignored the backup's $name: it is not in the shape kb expects (set it with ./kb secrets rotate $name)"
      continue
    fi
    if [[ " $KB_BACKUP_BOUND_SECRETS " == *" $name "* ]] || ! secret_has "$name"; then
      secret_set "$name" "$value"
    fi
  done < "$work/secrets.env"
  kb_write_settings
  ok "secrets in $(kb_secret_store_name): the ones tied to the data restored, the rest kept"

  # Every secret the services need, before anything is replaced: the agent's
  # brain credential is registered again by kb up, the passphrase is not one.
  local missing=""
  while IFS= read -r name; do
    kb_secret_in_use "$name" || continue
    case "$(secret_field "$name" 2)" in register|backup) continue ;; esac
    secret_has "$name" || missing+=" $name"
  done < <(secret_names)
  [[ -z "$missing" ]] ||
    die "nothing was replaced: no usable$missing in the backup or $(kb_secret_store_name); set each with ./kb secrets rotate <name>, then restore again"

  step "Replacing the data of \"$KB_INSTANCE\""
  kb_compose down --remove-orphans >/dev/null 2>&1 || true
  local v
  for v in postgres-data gbrain-data agent-data; do
    "$KB_DOCKER" volume rm "${KB_INSTANCE}_$v" >/dev/null 2>&1 || true
  done
  kb_compose_secrets up --detach --wait postgres >/dev/null 2>&1 || die "the database did not start"
  kb_compose exec -T postgres pg_restore -U gbrain -d gbrain --no-owner --exit-on-error < "$work/postgres.dump" ||
    die "the database dump did not restore; the data of \"$KB_INSTANCE\" is now incomplete: restore another backup"
  ok "database restored"
  kb_restore_volume "${KB_INSTANCE}_gbrain-data" "$KB_INSTANCE" gbrain-data "$work/gbrain-data.tar"
  # The restored checkout has a new directory identity: kb up re-stamps it.
  printf '%s\n' "$file" > "$KB_CONFIG_DIR/restamp.pending"
  if [[ -f "$work/agent-data.tar" && -n "$(kb_manifest "$work" ALPHACLAW_VERSION)" ]]; then
    warn "the backup's agent ran on AlphaClaw, which this release does not run: ./kb up starts a fresh agent (its brain is restored)"
    KATABRAIN_TELEGRAM_CHAT_ID="" KATABRAIN_GOOGLE_ACCOUNT=""
    kb_write_settings
  elif [[ -f "$work/agent-data.tar" ]]; then
    kb_restore_volume "${KB_INSTANCE}_agent-data" "$KB_INSTANCE" agent-data "$work/agent-data.tar"
  fi
  kb_backup_cleanup
  trap - EXIT
  ok "restored from $file"
  (( fresh )) && warn "terminals are not part of a backup: on this machine, add them again with ./kb client add"
  next "./kb up"
}

# --- Schedule ---------------------------------------------------------------------------

kb_backup_schedule() {
  local at="$1" hour minute
  [[ "$at" =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]] || die "the time must be HH:MM"
  hour=$(( 10#${at%%:*} )) minute=$(( 10#${at##*:} ))
  kb_load_settings
  mkdir -p "$KB_CONFIG_DIR/notify"
  if [[ "$(uname -s)" == Darwin ]]; then
    kb_schedule_launchd backup \
      "<key>StartCalendarInterval</key><dict><key>Hour</key><integer>$hour</integer><key>Minute</key><integer>$minute</integer></dict>" \
      backup
  else
    command -v systemctl >/dev/null && systemctl --user show-environment >/dev/null 2>&1 ||
      die "no systemd user session here; run $KB_ROOT/kb backup daily from your scheduler of choice"
    kb_schedule_systemd backup "OnCalendar=*-*-* $(printf '%02d:%02d' "$hour" "$minute"):00" backup
  fi
  ok "a backup every day at $(printf '%02d:%02d' "$hour" "$minute"), to $(kb_backup_dir)"
  next "./kb backup  takes one now"
}

kb_backup_unschedule() {
  kb_load_settings
  kb_schedule_remove backup
  ok "daily backups unscheduled"
}

# When the last backup attempt failed (see kb_backup_finish), as local time;
# nothing once a backup has succeeded since.
kb_backup_failed_at() {
  local when
  [[ -f "$KB_CONFIG_DIR/backup.failed" ]] || return 1
  read -r when < "$KB_CONFIG_DIR/backup.failed" || return 1
  [[ "$when" =~ ^[0-9]+$ ]] || return 1
  date -r "$when" '+%b %d %H:%M' 2>/dev/null || date -d "@$when" '+%b %d %H:%M'
}

# For kb status and the morning summary: seconds since the last backup, or
# nothing when there is none.
kb_backup_age() {
  local when
  [[ -f "$KB_CONFIG_DIR/backup.last" ]] || return 1
  read -r when _ < "$KB_CONFIG_DIR/backup.last" || return 1
  [[ "$when" =~ ^[0-9]+$ ]] || return 1
  printf '%s' $(( $(date +%s) - when ))
}

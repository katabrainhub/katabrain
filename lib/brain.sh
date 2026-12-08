# shellcheck shell=bash
#
# kb up, down, status, open and compose: running the brain and seeing into it.

kb_brain_prepare() {
  kb_load_settings
  kb_load_pins
  kb_require_docker
}

kb_cmd_up() {
  [[ $# -eq 0 ]] || die "usage: ./kb up"
  kb_brain_prepare
  kb_require_secret_store
  kb_guard_foreign_project
  kb_make_missing_secrets

  step "Building and starting the brain (the first run builds the image: a few minutes)"
  # The first boot clones the knowledge repository before it serves, inside
  # the healthcheck's start period.
  # The images in use: the brain, and the agent when there is one (which
  # builds the client layer it takes its thin client from).
  local images=(gbrain)
  if kb_agent_enabled; then images+=(agent); fi
  kb_compose build "${images[@]}" || die "an image did not build; see the lines above"
  kb_settle_health "$KB_INSTANCE-postgres-1" "$(kb_brain_container)"
  if ! kb_compose_secrets up --detach --wait --wait-timeout 900 postgres gbrain; then
    warn "the brain did not become healthy; its last log lines:"
    kb_compose logs --tail 40 gbrain >&2 || true
    die "see the lines above; ./kb compose logs gbrain shows everything"
  fi
  ok "brain healthy on http://localhost:$KATABRAIN_PORT"

  kb_activate_persistence
  kb_restamp_restored

  step "Self-check"
  # Right after a first start Gbrain's doctor has not completed yet: autopilot's
  # first pass, a minute or two later, lets it. That alone is waited for, so a
  # new install does not end on a warning that resolves itself.
  local rc out tries=0 wait="${KATABRAIN_SELFCHECK_WAIT_SECONDS:-15}"
  while :; do
    rc=0
    out="$(kb_compose exec -T gbrain gbrain-selfcheck 2>&1)" || rc=$?
    if (( rc != 0 && tries < 12 )) && grep -q 'gbrain doctor did not complete' <<<"$out" &&
        ! grep 'DEGRADED:' <<<"$out" | grep -vqE 'gbrain doctor did not complete|condition\(s\) above need attention'; then
      (( tries++ == 0 )) && say "  waiting for the brain's first maintenance pass (up to three minutes)"
      sleep "$wait"
      continue
    fi
    break
  done
  printf '%s\n' "$out" | sed 's/^/  /'
  if (( rc != 0 )); then
    warn "the self-check reported something above; ./kb status shows it again."
  fi

  if kb_tunnel_on; then
    step "Starting the tunnel to https://$KATABRAIN_TUNNEL_HOSTNAME"
    kb_compose_secrets up --detach --wait --wait-timeout 120 tunnel ||
      die "the tunnel did not connect, and every client reaches the brain through it; ./kb compose logs tunnel"
    ok "tunnel connected"
  fi

  if kb_agent_enabled; then
    kb_agent_up
    if [[ -z "${KATABRAIN_TELEGRAM_CHAT_ID:-}" ]]; then
      next "./kb agent pair  (then talk to @$KATABRAIN_TELEGRAM_BOT in Telegram)"
      return 0
    fi
  fi
  if [[ -z "$(kb_client_names)" ]]; then
    next "./kb client add claude-code"
  else
    next "./kb status"
  fi
}

# Gbrain refuses page writes until a managed writer owns each source. Turning
# that on needs the brain stopped, so it runs once, in a one-off container,
# and never again once the brain reports it enabled.
# A restore re-creates the brain's knowledge checkout with a new directory
# identity, which managed persistence refuses (every maintenance cycle fails
# with recovery_required) until it is re-stamped. kb restore leaves
# restamp.pending for the kb up that follows it; kb doctor --fix re-stamps a
# checkout re-created any other way.
kb_restamp_restored() {
  [[ -f "$KB_CONFIG_DIR/restamp.pending" ]] || return 0
  step "Re-stamping the restored knowledge checkout"
  local out
  out="$(kb_compose exec -T -u bun gbrain gbrain-restamp 2>&1)" || {
    printf '%s\n' "$out" | sed 's/^/  /' >&2
    die "the restored checkout could not be re-stamped; ./kb doctor"
  }
  rm -f "$KB_CONFIG_DIR/restamp.pending"
  ok "managed persistence accepts the restored checkout"
}

kb_activate_persistence() {
  local enabled
  enabled="$(kb_compose exec -T -u bun gbrain sh -c 'gbrain sources writer status --json | jq -r .enabled')" ||
    die "could not read the brain's persistence state"
  if [[ "$enabled" == true ]]; then
    ok "managed persistence active: captures are committed and pushed to $(kb_repo_slug "$KATABRAIN_KNOWLEDGE_REPO")"
    return 0
  fi
  [[ "$enabled" == false ]] || die "unexpected persistence state from the brain: $enabled"

  step "Activating managed persistence (once per brain)"
  say "  The brain stops for a moment so nothing writes while the knowledge repository changes owner."
  kb_compose stop gbrain >/dev/null 2>&1 || die "could not stop the brain"
  if ! kb_compose_secrets run --rm --no-deps -T -u bun --entrypoint gbrain-activate-persistence gbrain 2>&1 |
      sed 's/^/  /'; then
    warn "activation failed; starting the brain again unchanged"
    kb_compose_secrets up --detach --wait gbrain >/dev/null 2>&1 || true
    die "see the lines above"
  fi
  kb_compose_secrets up --detach --wait --wait-timeout 600 gbrain >/dev/null ||
    die "the brain did not come back after activation; ./kb compose logs gbrain"
  ok "managed persistence active: captures are committed and pushed to $(kb_repo_slug "$KATABRAIN_KNOWLEDGE_REPO")"
}

# ./kb uninstall [--yes]: removes this instance from this machine. What it
# keeps is what you would want afterwards: the knowledge repository on GitHub,
# the backups, the programs you wrote for the agent, and the backup passphrase
# while any backup remains (without it they cannot be opened).
kb_cmd_uninstall() {
  local yes=0
  case "${1:-}" in "") ;; --yes) yes=1 ;; *) die "usage: ./kb uninstall [--yes]" ;; esac
  kb_brain_prepare
  kb_require_secret_store
  kb_guard_foreign_project

  local backups tools
  backups="$(kb_backup_dir)" tools="$(kb_agent_tools_dir)"
  warn "this removes \"$KB_INSTANCE\" from this machine: its containers and volumes (the brain's"
  warn "database and checkout, and the agent), its scheduled jobs, the skills and Claude Desktop entry kb installed, its"
  warn "secrets in $(kb_secret_store_name), and its settings."
  say "  It keeps $(kb_repo_slug "$KATABRAIN_KNOWLEDGE_REPO") on GitHub (every page is there)."
  [[ -n "$(ls -A "$backups" 2>/dev/null)" ]] && say "  It keeps the backups in $backups."
  [[ -n "$(ls -A "$tools" 2>/dev/null)" ]] && say "  It keeps the agent's tools in $tools."
  if (( ! yes )); then
    [[ "$(ask "Type the instance name, $KB_INSTANCE, to remove it")" == "$KB_INSTANCE" ]] || die "nothing removed"
  fi

  if kb_phone_on && [[ -n "$(kb_phone_served "$KATABRAIN_PHONE_HOST")" ]]; then
    kb_tailscale serve --https="$KB_PHONE_SERVE_PORT" off >/dev/null 2>&1 ||
      warn "tailscale serve could not stop; run: tailscale serve --https=$KB_PHONE_SERVE_PORT off"
  fi

  step "Stopping and removing the containers and volumes"
  KATABRAIN_AGENT=yes KB_WITH_TUNNEL=1 kb_compose down --volumes --remove-orphans >/dev/null 2>&1 ||
    die "Docker could not remove the containers; nothing else was removed"
  ok "containers and volumes removed"

  local job
  for job in backup notify-alerts notify-summary update; do kb_schedule_remove "$job"; done
  ok "scheduled jobs removed"

  local name skill
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    skill="$(kb_client_env "$name" KATABRAIN_SKILL_DIR || true)"
    if [[ "$(kb_client_env "$name" KATABRAIN_CLIENT_TARGET || true)" == claude-desktop && -n "$skill" ]]; then
      kb_desktop_remove "$skill/scripts/gbrain"
    fi
    if [[ -n "$skill" && -f "$skill/.katabrain" ]] && grep -qx "client=$name instance=$KB_INSTANCE" "$skill/.katabrain"; then
      rm -rf "$skill"
      ok "skill removed from $skill"
    fi
    store_delete "$KB_CLIENT_KEYCHAIN_SERVICE" "$name" || true
  done < <(kb_client_names)

  local kept_passphrase=0
  while IFS= read -r name; do
    if [[ "$name" == backup-passphrase ]] && [[ -n "$(ls -A "$backups" 2>/dev/null)" ]]; then
      kept_passphrase=1
      continue
    fi
    store_delete "$KB_KEYCHAIN_SERVICE" "$name" || true
  done < <(secret_names)
  # The agent's own keys (./kb agent keys), and AlphaClaw's dashboard password
  # and webhook token where an earlier release stored them.
  for name in ${KATABRAIN_AGENT_KEYS:-}; do
    store_delete "$KB_KEYCHAIN_SERVICE" "$(kb_agent_key_secret "$name")" || true
  done
  for name in setup-password webhook-token; do store_delete "$KB_KEYCHAIN_SERVICE" "$name" || true; done
  ok "secrets removed from $(kb_secret_store_name)"
  (( kept_passphrase )) && say "  The backup passphrase stays, for the backups that remain: ./kb backup key prints it."

  # The settings and kb's state; the backups and the tools stay where they are.
  local entry
  for entry in "$KB_CONFIG_DIR"/* "$KB_CONFIG_DIR"/.[!.]*; do
    [[ -e "$entry" ]] || continue
    [[ "$entry" == "$backups" || "$entry" == "$tools" ]] && continue
    # The file store keeps that passphrase here; the other secrets in it are gone.
    [[ "$entry" == "$KB_SECRET_FILE_DIR" ]] && (( kept_passphrase )) && continue
    rm -rf "$entry"
  done
  rmdir "$KB_CONFIG_DIR" 2>/dev/null || true
  ok "settings removed"
  say "  Left for you: the GitHub tokens kb used (revoke them on GitHub), and the images"
  say "  Docker built (docker image prune removes unused ones)."
}

kb_cmd_down() {
  [[ $# -eq 0 ]] || die "usage: ./kb down"
  kb_brain_prepare
  kb_guard_foreign_project
  step "Stopping the brain (your data stays in its volumes)"
  kb_compose down
  next "./kb up  starts it again"
}

# ./kb gbrain <args>: Gbrain's own CLI inside the brain, as the user every
# Gbrain process runs as, with the brain's credentials loaded by its wrapper.
kb_cmd_gbrain() {
  (( $# )) || die "usage: ./kb gbrain <command> (e.g. ./kb gbrain sources list, ./kb gbrain doctor)"
  kb_brain_prepare
  kb_brain_running || die "the brain is not running; run: ./kb up"
  kb_exec_in gbrain -u bun -- gbrain "$@"
}

kb_cmd_status() {
  [[ $# -eq 0 ]] || die "usage: ./kb status"
  kb_brain_prepare

  step "KataBrain \"$KB_INSTANCE\""
  say "  config     $KB_CONFIG_DIR"
  say "  knowledge  $(kb_repo_slug "$KATABRAIN_KNOWLEDGE_REPO") ($KATABRAIN_KNOWLEDGE_BRANCH)"
  say "  Gbrain     $GBRAIN_VERSION"
  if kb_tunnel_on; then
    say "  reachable  https://$KATABRAIN_TUNNEL_HOSTNAME ${KB_DIM}(Cloudflare Tunnel; ./kb tunnel check)${KB_RESET}"
  elif [[ -n "${KATABRAIN_TUNNEL_HOSTNAME:-}" ]]; then
    say "  reachable  this machine only ${KB_DIM}(remote access not finished: ./kb tunnel setup)${KB_RESET}"
  else
    say "  reachable  this machine only"
  fi
  local release available="" label=""
  if release="$(kb_current_release 2>/dev/null)"; then
    if [[ -f "$KB_CONFIG_DIR/update.available" ]]; then read -r available label < "$KB_CONFIG_DIR/update.available" || true; fi
    if [[ -n "$available" && "$available" != "$release" ]]; then
      say "  release    $release ${KB_DIM}($available, $label, is available: ./kb update)${KB_RESET}"
    else
      say "  release    $release"
    fi
  fi

  step "Services"
  local line any=0
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    any=1
    say "  $line"
  done < <(kb_compose ps --all --format '{{.Service}}\t{{.State}}\t{{.Health}}\t{{.RunningFor}}' 2>/dev/null |
    awk -F'\t' '{ printf "%-10s %s%s, up %s\n", $1, $2, ($3 == "" ? "" : " (" $3 ")"), $4 }')
  if (( ! any )); then
    say "  nothing is running"
    next "./kb up"
    return 0
  fi
  if ! kb_brain_running; then
    next "./kb up"
    return 0
  fi

  step "Brain"
  if kb_brain_http_ok; then
    ok "answering on http://localhost:$KATABRAIN_PORT"
  else
    warn "not answering on http://localhost:$KATABRAIN_PORT yet"
  fi
  # One read inside the container, formatted there with jq: the host needs no
  # jq, and nothing secret leaves the container.
  kb_compose exec -T -u bun gbrain sh -c '
    w="$(gbrain sources writer status --json 2>/dev/null | jq -r .enabled 2>/dev/null)"
    case "$w" in
      true) echo "  ✓ managed persistence: captures are committed and pushed" ;;
      false) echo "  ! managed persistence is off: captures fail until ./kb up activates it" ;;
      *) echo "  ! managed persistence state unavailable" ;;
    esac
    gbrain sources status --json 2>/dev/null | jq -r "
      .sources[]? |
      \"  source \(.source_id): \(.total_pages) pages, \(.embed_coverage_pct)% embedded, \" +
      \"last sync \(.last_sync_at // \"not yet\" | sub(\"\\\\.[0-9]+Z$\"; \"Z\")), \" +
      \"\(.failed_jobs_24h) failed jobs in 24h\"" 2>/dev/null || true
  ' || warn "could not read the brain's state"

  if kb_agent_enabled; then
    step "Agent"
    if [[ "$("$KB_DOCKER" inspect -f '{{.State.Running}}' "$(kb_agent_container)" 2>/dev/null)" != true ]]; then
      warn "not running; ./kb up starts it"
    else
      ok "dashboard on $(kb_agent_url) (./kb open agent)"
      if [[ -n "${KATABRAIN_TELEGRAM_CHAT_ID:-}" ]]; then
        ok "paired with your Telegram account; talk to @$KATABRAIN_TELEGRAM_BOT"
      else
        warn "not paired yet: ./kb agent pair"
      fi
      kb_compose exec -T agent agent-selfcheck 2>/dev/null | grep -E 'DEGRADED|OK:' | sed 's/^\[[a-z-]*\] /  /' || true
    fi
    if kb_notify_scheduled; then
      ok "morning summary and alerts scheduled (./kb notify unschedule stops them)"
    elif [[ -n "${KATABRAIN_TELEGRAM_CHAT_ID:-}" ]]; then
      warn "no morning summary or alerts yet: ./kb notify schedule"
    fi
  fi

  step "Backups"
  local age
  if age="$(kb_backup_age)"; then
    if (( age > 2 * 86400 )); then warn "last backup $(( age / 86400 )) days ago: ./kb backup"
    else ok "last backup $(( age / 3600 )) hours ago, in $(kb_backup_dir)"; fi
  else
    warn "none yet: ./kb backup (./kb backup schedule makes them daily)"
  fi
  kb_job_scheduled backup && ok "daily backups scheduled"

  step "Clients"
  local name
  local names
  names="$(kb_client_names)"
  if [[ -z "$names" ]]; then
    say "  none yet"
    next "./kb client add claude-code"
    return 0
  fi
  while IFS= read -r name; do
    say "  $name"
  done <<<"$names"
  next "./kb open brain  for the dashboard; ./kb compose logs -f gbrain for the logs"
}

kb_brain_http_ok() {
  "$KB_CURL_BIN" -fsS -o /dev/null --max-time 5 "http://localhost:$KATABRAIN_PORT/health" 2>/dev/null
}

kb_cmd_open() {
  local what="${1:-}"
  [[ $# -eq 1 && ( "$what" == brain || "$what" == agent ) ]] || die "usage: ./kb open brain | agent"
  if [[ "$what" == agent ]]; then
    kb_open_agent
    return
  fi
  kb_brain_prepare
  kb_brain_running || die "the brain is not running; run: ./kb up"

  # A single-use owner login link, valid five minutes, minted inside the brain
  # with the admin token, which never leaves the container.
  local url
  url="$(kb_compose exec -T -u bun gbrain sh -c \
    'gbrain mcp admin login-link --url "http://localhost:$PORT" --json | jq -r .url')" ||
    die "could not get a login link from the brain"
  [[ "$url" =~ ^http://localhost:[0-9]+/admin/auth/[a-f0-9]{64}$ ]] ||
    die "the brain returned an unexpected login link"
  if kb_open_url "$url"; then
    step "Opening the brain's dashboard (a single-use login link, valid five minutes)"
  else
    # No browser here (a server, an SSH session).
    step "The brain's dashboard: a single-use login link, valid five minutes"
    say "  $url"
    say "  No browser here: from your own machine, run"
    say "    ssh -L $KATABRAIN_PORT:localhost:$KATABRAIN_PORT <this host>"
    say "  then open the link there."
  fi
  next "./kb status"
}

# kb compose <args>: Compose with this instance's settings. Commands that
# create or start containers get the secrets too.
kb_cmd_compose() {
  [[ $# -gt 0 ]] || die "usage: ./kb compose <docker compose arguments>"
  kb_brain_prepare
  case "$1" in
    up|run|create|start|restart) kb_guard_foreign_project; kb_compose_secrets "$@" ;;
    *) kb_compose "$@" ;;
  esac
}

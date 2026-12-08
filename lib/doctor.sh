# shellcheck shell=bash
#
# kb doctor [--fix]: everything kb knows how to check, in one pass, with what
# to do about each finding. --fix applies the repairs kb can make on its own
# (start or rebuild the services, refresh the terminals' skills, take a
# backup, prove the newest backup restores), then checks again.
#
# Exit status: 0 when nothing failed (warnings allowed), 1 otherwise.

KB_DOC_FAILED=0 KB_DOC_FIXES=""

doc_ok() { printf '  %sOK%s    %s\n' "$KB_GREEN" "$KB_RESET" "$*"; }
# doc_warn|doc_fail <message> [fix]: fix is one of up, refresh, backup,
# restore-test, or a command line for you to run.
doc_warn() { printf '  %sWARN%s  %s\n' "$KB_YELLOW" "$KB_RESET" "$1"; doc_fix "${2:-}"; }
doc_fail() { printf '  %sFAIL%s  %s\n' "$KB_RED" "$KB_RESET" "$1"; KB_DOC_FAILED=1; doc_fix "${2:-}"; }
doc_fix() {
  local fix="$1"
  [[ -n "$fix" ]] || return 0
  case "$fix" in
    up|restamp|refresh|backup|restore-test) [[ " $KB_DOC_FIXES " == *" $fix "* ]] || KB_DOC_FIXES+=" $fix" ;;
    *) printf '        %s\n' "fix: $fix" ;;
  esac
}

kb_cmd_doctor() {
  local fix=0
  case "${1:-}" in
    "") ;;
    --fix) fix=1 ;;
    *) die "usage: ./kb doctor [--fix]" ;;
  esac
  kb_doctor_run
  if [[ -z "$KB_DOC_FIXES" ]]; then
    (( KB_DOC_FAILED == 0 )) && next "nothing; all clear" || next "the fixes listed above"
    return "$KB_DOC_FAILED"
  fi
  # The fixes in the order --fix applies them.
  local f fixes=()
  for f in up restamp refresh backup restore-test; do
    [[ " $KB_DOC_FIXES " != *" $f "* ]] || fixes+=("$f")
  done
  if (( ! fix )); then
    say ""
    say "  kb can fix: $(printf '%s\n' "${fixes[@]}" | paste -sd '~' - | sed 's/~/ · /g')"
    next "./kb doctor --fix"
    return "$KB_DOC_FAILED"
  fi
  for f in "${fixes[@]}"; do
    case "$f" in
      up) step "Fix: starting and rebuilding the services"; kb_self up || warn "kb up did not finish" ;;
      restamp)
        step "Fix: re-stamping the re-created knowledge checkout"
        kb_compose exec -T -u bun gbrain gbrain-restamp 2>&1 | sed 's/^/  /' || warn "the re-stamp did not finish"
        ;;
      refresh) step "Fix: refreshing the terminals' skills"; kb_self client refresh || warn "the refresh did not finish" ;;
      backup) step "Fix: taking a backup"; kb_self backup || warn "the backup did not finish" ;;
      restore-test)
        local newest
        newest="$(kb_backup_names | head -n 1 | cut -d' ' -f1)"
        if [[ -n "$newest" ]]; then
          newest="$(kb_backup_dir)/$newest"
          step "Fix: proving the newest backup restores"
          kb_self restore --test "$newest" || warn "the newest backup did not restore cleanly"
        fi
        ;;
    esac
  done
  step "Checking again"
  KB_DOC_FAILED=0 KB_DOC_FIXES=""
  kb_doctor_run
  return "$KB_DOC_FAILED"
}

kb_doctor_run() {
  step "This machine"
  if ! kb_find_docker; then
    doc_fail "Docker is not installed" "install Docker Desktop (macOS) or Docker Engine (Linux)"
    return
  fi
  if ! "$KB_DOCKER" info >/dev/null 2>&1; then
    doc_fail "Docker is not running" "start Docker Desktop (or: sudo systemctl start docker)"
    return
  fi
  doc_ok "Docker $("$KB_DOCKER" version --format '{{.Server.Version}}' 2>/dev/null) with Compose $("$KB_DOCKER" compose version --short 2>/dev/null)"

  step "Settings and secrets"
  if ! kb_read_env_file "$KB_SETTINGS" "${KB_SETTING_KEYS[@]}" 2>/dev/null || [[ ! -f "$KB_SOURCES" ]]; then
    doc_fail "this instance is not set up" "./kb setup"
    return
  fi
  kb_load_pins
  kb_require_secret_store
  local name missing=""
  while IFS= read -r name; do
    kb_secret_in_use "$name" || continue
    case "$(secret_field "$name" 2)" in register|backup) continue ;; esac
    secret_has "$name" || missing+=" $name"
  done < <(secret_names)
  if [[ -n "$missing" ]]; then doc_fail "missing from $(kb_secret_store_name):$missing" "./kb setup"
  else doc_ok "every secret in $(kb_secret_store_name)"; fi

  step "This checkout"
  if kb_git rev-parse --git-dir >/dev/null 2>&1; then
    local release available
    release="$(kb_current_release)"
    if [[ -n "$(kb_git status --porcelain --untracked-files=no)" ]]; then
      doc_warn "release $release, with local changes (kb update refuses to run over them)" "git -C $KB_ROOT status"
    else
      doc_ok "release $release"
    fi
    if [[ -f "$KB_CONFIG_DIR/update.available" ]]; then
      read -r available _ < "$KB_CONFIG_DIR/update.available" || true
      [[ -n "$available" && "$available" != "$release" ]] && doc_warn "release $available is available" "./kb update"
    fi
  fi

  step "Services"
  local service container state health any_down=0 services="postgres gbrain"
  if kb_agent_enabled; then services+=" agent"; fi
  if kb_tunnel_on; then services+=" tunnel"; fi
  for service in $services; do
    container="$KB_INSTANCE-$service-1"
    state="$("$KB_DOCKER" inspect -f '{{.State.Status}}' "$container" 2>/dev/null || printf 'missing')"
    health="$("$KB_DOCKER" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$container" 2>/dev/null || true)"
    if [[ "$state" == running && ( -z "$health" || "$health" == healthy ) ]]; then
      doc_ok "$service running${health:+ ($health)}"
    else
      doc_fail "$service is $state${health:+ ($health)}" up
      any_down=1
    fi
  done
  (( any_down )) && return

  step "Drift from the pins (versions.env)"
  kb_doctor_drift

  step "The brain"
  local enabled degraded line
  enabled="$(kb_compose exec -T -u bun gbrain sh -c 'gbrain sources writer status --json | jq -r .enabled' 2>/dev/null || true)"
  if [[ "$enabled" == true ]]; then doc_ok "managed persistence active"
  else doc_fail "managed persistence is not active; captures fail" up; fi
  degraded="$(kb_compose exec -T gbrain gbrain-selfcheck 2>&1 | sed -n 's/^\[gbrain-selfcheck\] DEGRADED: //p' |
    grep -v 'condition(s) above need attention' || true)"
  if [[ -z "$degraded" ]]; then doc_ok "self-check clear"; fi
  while IFS= read -r line; do
    case "$line" in
      "") ;;
      *"checkout was re-created"*) doc_fail "self-check: ${line%%; run ./kb doctor --fix}" restamp ;;
      *) doc_warn "self-check: $line" ;;
    esac
  done <<<"$degraded"

  if kb_agent_enabled; then
    step "The agent"
    degraded="$(kb_compose exec -T agent agent-selfcheck 2>&1 | sed -n 's/^\[agent-selfcheck\] DEGRADED: //p' |
      grep -v 'condition(s) above need attention' || true)"
    if [[ -z "$degraded" ]]; then doc_ok "self-check clear"; fi
    while IFS= read -r line; do
      if [[ -n "$line" ]]; then doc_warn "self-check: $line"; fi
    done <<<"$degraded"
    if [[ -z "${KATABRAIN_TELEGRAM_CHAT_ID:-}" ]]; then
      doc_warn "no Telegram account is paired" "./kb agent pair"
    fi
  fi

  if [[ -n "${KATABRAIN_TUNNEL_HOSTNAME:-}" ]]; then
    step "Remote access"
    if ! kb_tunnel_on; then
      doc_warn "set up for https://$KATABRAIN_TUNNEL_HOSTNAME, but not finished" "./kb tunnel setup"
    else
      local finding
      while IFS= read -r finding; do
        case "$finding" in
          "ok "*) doc_ok "${finding#ok }" ;;
          "fail "*) doc_fail "${finding#fail }" "docs/remote-access.md" ;;
        esac
      done < <(kb_tunnel_findings)
    fi
  fi

  step "Backups"
  local age tested
  if ! age="$(kb_backup_age)"; then
    doc_warn "no backup yet" backup
  elif (( age > 2 * 86400 )); then
    doc_warn "the last backup is $(( age / 86400 )) days old" backup
  else
    doc_ok "last backup $(( age / 3600 )) hours ago"
  fi
  if kb_backup_failed_at >/dev/null; then
    doc_warn "the last backup attempt failed, at $(kb_backup_failed_at); its log: $(kb_job_log backup)" backup
  fi
  if [[ -f "$KB_CONFIG_DIR/restore.tested" ]]; then
    read -r tested _ < "$KB_CONFIG_DIR/restore.tested" || tested=0
    doc_ok "a backup was proven to restore $(( ( $(date +%s) - tested ) / 86400 )) days ago"
  else
    doc_warn "no backup has been proven to restore yet (./kb restore --test)" restore-test
  fi
  kb_job_scheduled backup || doc_warn "backups are not scheduled" "./kb backup schedule"

  step "Terminals"
  local target env skill any=0
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    target="$(kb_client_env "$name" KATABRAIN_CLIENT_TARGET || printf 'claude-code')"
    [[ "$target" == openclaw ]] && continue
    any=1
    env="$(kb_client_env "$name" KATABRAIN_CLIENT_IMAGE || true)"
    skill="$(kb_client_env "$name" KATABRAIN_SKILL_DIR || true)"
    if [[ "$env" != "$KB_GBRAIN_IMAGE" ]]; then
      doc_warn "$name runs ${env:-an unknown image}, not this release's $KB_GBRAIN_IMAGE" refresh
    elif [[ -n "$skill" ]] && ! cmp -s "$KB_ROOT/clients/katabrain-memory/scripts/gbrain" "$skill/scripts/gbrain"; then
      doc_warn "$name's launcher is from another release" refresh
    elif [[ "$target" == claude-desktop ]] && ! kb_desktop_current "$skill/scripts/gbrain"; then
      doc_warn "$name's Claude Desktop entry is missing or out of date" refresh
    else
      doc_ok "$name up to date"
    fi
  done < <(kb_client_names)
  (( any )) || doc_ok "no terminal clients"
}

# What runs must be what versions.env pins: the images, the Gbrain release
# inside them, OpenClaw, and every official OpenClaw plugin at the gateway's
# own version (a newer plugin needs a newer OpenClaw).
kb_doctor_drift() {
  local image version
  image="$("$KB_DOCKER" inspect -f '{{.Config.Image}}' "$(kb_brain_container)" 2>/dev/null || true)"
  if [[ "$image" != "$KB_GBRAIN_IMAGE" ]]; then
    doc_fail "the brain runs $image, not $KB_GBRAIN_IMAGE" up
  else
    version="$(kb_compose exec -T gbrain gbrain --version 2>/dev/null || true)"
    if [[ "$version" == "gbrain $GBRAIN_VERSION" ]]; then doc_ok "brain: Gbrain $GBRAIN_VERSION"
    else doc_fail "the brain reports '${version:-nothing}', not gbrain $GBRAIN_VERSION" up; fi
  fi
  kb_agent_enabled || return 0
  image="$("$KB_DOCKER" inspect -f '{{.Config.Image}}' "$(kb_agent_container)" 2>/dev/null || true)"
  if [[ "$image" != "$KB_AGENT_IMAGE" ]]; then
    doc_fail "the agent runs $image, not $KB_AGENT_IMAGE" up
    return
  fi
  local report openclaw plugin version drifted=0 ready
  report="$(kb_compose exec -T agent katabrain-agent-versions 2>/dev/null || true)"
  openclaw="$(sed -n 's/^openclaw //p' <<<"$report")"
  if [[ "$openclaw" == "$OPENCLAW_VERSION" ]]; then
    doc_ok "agent: OpenClaw $OPENCLAW_VERSION"
  else
    doc_fail "the agent reports OpenClaw ${openclaw:-?}, not $OPENCLAW_VERSION" up
  fi
  # Ready means every channel connected too: a bot token Telegram refuses
  # leaves the gateway alive but unreachable from the chat.
  ready="$(kb_compose exec -T agent curl -sS --max-time 10 http://127.0.0.1:18789/readyz 2>/dev/null || true)"
  if grep -q '"ready"[[:space:]]*:[[:space:]]*true' <<<"$ready"; then
    doc_ok "agent: the gateway and its channels are ready"
  elif [[ -n "$ready" ]]; then
    doc_warn "the gateway is not ready; failing: $(sed -n 's/.*"failing"[[:space:]]*:[[:space:]]*\[\([^]]*\)\].*/\1/p' <<<"$ready" | tr -d '"')" \
      "./kb compose logs agent | grep -i telegram   (a refused bot token: ./kb secrets rotate telegram-bot-token)"
  fi
  if ! grep -q '^plugin ' <<<"$report"; then
    doc_warn "could not list the agent's OpenClaw plugins"
    return
  fi
  while read -r _ plugin version; do
    [[ "$version" != "$OPENCLAW_VERSION" ]] || continue
    drifted=1
    doc_warn "plugin $plugin is $version, not the gateway's $OPENCLAW_VERSION" \
      "./kb openclaw plugins install $plugin@$OPENCLAW_VERSION --pin --force --no-enable && ./kb compose restart agent"
  done < <(grep '^plugin ' <<<"$report")
  if (( ! drifted )); then doc_ok "every official OpenClaw plugin at $OPENCLAW_VERSION"; fi
}

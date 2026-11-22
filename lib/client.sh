# shellcheck shell=bash
#
# kb client: give a terminal its own credential for the brain.
#
# Each client is a separate OAuth client in the brain (revocable on its own),
# whose secret lives in the keychain. The terminal runs Gbrain's thin client
# from the brain's own image, so it is always the brain's exact release and
# needs nothing installed on this machine besides Docker.

KB_CLIENTS_DIR="$KB_CONFIG_DIR/clients"

kb_client_names() {
  local dir
  [[ -d "$KB_CLIENTS_DIR" ]] || return 0
  for dir in "$KB_CLIENTS_DIR"/*/; do
    [[ -f "$dir/client.env" ]] && basename "$dir"
  done
  return 0
}

kb_cmd_client() {
  local sub="${1:-}"
  shift || true
  case "$sub" in
    add) kb_client_add "$@" ;;
    list)
      local names
      names="$(kb_client_names)"
      [[ -n "$names" ]] && printf '%s\n' "$names" || say "no clients yet"
      next "./kb client add claude-code"
      ;;
    *) die "usage: ./kb client add claude-code [--name NAME] [--force] | ./kb client list" ;;
  esac
}

# Where each terminal loads skills from. Codex and Copilot arrive in milestone 3.
kb_client_skills_dir() {
  case "$1" in
    claude-code) printf '%s' "${KATABRAIN_CLAUDE_SKILLS_DIR:-$HOME/.claude/skills}" ;;
    *) return 1 ;;
  esac
}

kb_client_add() {
  local target="${1:-}" name="" force=0
  [[ -n "$target" ]] || die "usage: ./kb client add claude-code [--name NAME] [--force]"
  shift
  while (( $# )); do
    case "$1" in
      --name) name="${2:-}"; shift 2 || die "--name needs a value" ;;
      --force) force=1; shift ;;
      *) die "unknown option: $1" ;;
    esac
  done
  local skills_root
  skills_root="$(kb_client_skills_dir "$target")" ||
    die "unknown terminal '$target'; this release supports claude-code (Codex and Copilot arrive in milestone 3)"
  name="${name:-$target}"
  [[ "$name" =~ ^[a-z][a-z0-9-]{0,63}$ ]] || die "client names are lowercase letters, digits and hyphens"

  kb_brain_prepare
  kb_require_secret_store
  kb_brain_running || die "the brain is not running; run: ./kb up"

  local client_dir="$KB_CLIENTS_DIR/$name"
  local skill_dir="$skills_root/katabrain-memory"
  [[ ! -e "$client_dir/client.env" ]] ||
    die "a client named $name already exists; choose another with --name"
  if [[ -e "$skill_dir" && ! -f "$skill_dir/.katabrain" ]] && (( ! force )); then
    die "$skill_dir exists and was not installed by kb; move it away, or rerun with --force to replace it (it is kept as a backup)"
  fi

  step "Registering $name with the brain"
  local default_source output client_id="" client_secret="" line
  default_source="$(jq_from_json default_source <"$KB_SOURCES")"
  # Gbrain prints the secret once. It is captured here, never shown, and goes
  # straight to the keychain.
  output="$(kb_brain auth register-client "$name" \
    --grant-types client_credentials --scopes "read write" \
    --source "$default_source" --federated-read "$default_source" 2>&1)" ||
    die "the brain refused to register $name: $(printf '%s' "$output" | grep -v 'Secret' | tail -3)"
  while IFS= read -r line; do
    case "$line" in
      *"Client ID:"*) client_id="${line##* }" ;;
      *"Client Secret:"*) client_secret="${line##* }" ;;
    esac
  done <<<"$output"
  unset output
  [[ "$client_id" =~ ^gbrain_cl_[0-9a-f]+$ ]] || die "could not read the new client's ID"
  [[ -n "$client_secret" ]] || die "the brain issued no client secret"
  store_set "$KB_CLIENT_KEYCHAIN_SERVICE" "$name" "KataBrain ($KB_INSTANCE) client $name" "$client_secret"
  unset client_secret
  ok "client $client_id registered; its secret is in the keychain"

  step "Installing the katabrain-memory skill for $target"
  mkdir -p "$client_dir/home"
  chmod 0700 "$client_dir" "$client_dir/home"
  {
    printf '# KataBrain client %s (instance %s). Not secret.\n' "$name" "$KB_INSTANCE"
    printf 'KATABRAIN_CLIENT_NAME=%s\n' "$name"
    printf 'KATABRAIN_CLIENT_ID=%s\n' "$client_id"
    printf 'KATABRAIN_BRAIN_URL=http://localhost:%s\n' "$KATABRAIN_PORT"
    printf 'KATABRAIN_BRAIN_CONTAINER=%s\n' "$(kb_brain_container)"
    printf 'KATABRAIN_CLIENT_IMAGE=%s\n' "$KB_GBRAIN_IMAGE"
    printf 'KATABRAIN_KEYCHAIN_SERVICE=%s\n' "$KB_CLIENT_KEYCHAIN_SERVICE"
    printf 'KATABRAIN_DOCKER=%s\n' "$KB_DOCKER"
  } > "$client_dir/client.env"

  if [[ -e "$skill_dir" && ! -f "$skill_dir/.katabrain" ]]; then
    local backup
    backup="$skill_dir.backup-$(date +%Y%m%d%H%M%S)"
    mv "$skill_dir" "$backup"
    warn "moved the existing skill to $backup"
  fi
  mkdir -p "$skill_dir/scripts"
  cp "$KB_ROOT/clients/katabrain-memory/SKILL.md" "$skill_dir/SKILL.md"
  cp "$KB_ROOT/clients/katabrain-memory/scripts/gbrain" "$skill_dir/scripts/gbrain"
  chmod 0755 "$skill_dir/scripts/gbrain"
  printf 'KATABRAIN_CLIENT_DIR=%s\n' "$client_dir" > "$skill_dir/scripts/client.conf"
  printf 'Installed by ./kb client add %s (instance %s, client %s).\n' "$target" "$KB_INSTANCE" "$name" \
    > "$skill_dir/.katabrain"
  ok "skill installed in $skill_dir"

  step "Checking the connection"
  local init
  init="$("$skill_dir/scripts/gbrain" init --mcp-only --non-interactive --force --json 2>&1)" ||
    die "the thin client could not be configured: $(printf '%s' "$init" | tail -3)"
  grep -Eq '"oauth_secret_in_config"[[:space:]]*:[[:space:]]*false' <<<"$init" ||
    die "the thin client wrote its secret to disk; refusing to continue"
  local check
  check="$("$skill_dir/scripts/gbrain" search "katabrain" --json 2>&1)" ||
    die "$name could not reach the brain: $(printf '%s' "$check" | tail -3)"
  ok "$name reads the brain"

  next "open Claude Code and ask it to remember something, e.g. \"remember that my KataBrain is set up\"."
}

# jq_from_json <key>: a top-level string from JSON on stdin, without needing jq
# on this machine. Only for files kb wrote itself.
jq_from_json() {
  sed -n "s/^[[:space:]]*\"$1\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" | head -n 1
}

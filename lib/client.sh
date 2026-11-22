# shellcheck shell=bash
#
# kb client: give a terminal its own credential for the brain, list them, and
# revoke one without touching the others.
#
# Each client is a separate OAuth client in the brain, whose secret lives in
# the secret store. The terminal runs Gbrain's thin client from the brain's own
# image, so it is always the brain's exact release and needs nothing installed
# besides Docker.

KB_CLIENTS_DIR="$KB_CONFIG_DIR/clients"
readonly KB_CLIENT_TARGETS="claude-code codex copilot openclaw"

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
    list) kb_client_list "$@" ;;
    revoke) kb_client_revoke "$@" ;;
    secret) kb_client_secret "$@" ;;
    refresh) kb_client_refresh "$@" ;;
    *) die "usage: ./kb client add <claude-code|codex|copilot|openclaw> [--name NAME] [--force] | list | revoke <name> | secret <name> | refresh" ;;
  esac
}

# Where each terminal loads personal skills from, by its own documentation.
# Copilot also reads ~/.claude/skills and ~/.agents/skills, so with Claude Code
# or Codex set up too it may use their copy (and their credential) instead of
# its own; each copy still stops working the moment its client is revoked.
kb_client_skills_dir() {
  case "$1" in
    claude-code) printf '%s' "${KATABRAIN_CLAUDE_SKILLS_DIR:-$HOME/.claude/skills}" ;;
    codex) printf '%s' "${KATABRAIN_CODEX_SKILLS_DIR:-$HOME/.agents/skills}" ;;
    copilot) printf '%s' "${KATABRAIN_COPILOT_SKILLS_DIR:-$HOME/.copilot/skills}" ;;
    *) return 1 ;;
  esac
}

kb_client_title() {
  case "$1" in
    claude-code) printf 'Claude Code' ;;
    codex) printf 'Codex' ;;
    copilot) printf 'GitHub Copilot CLI' ;;
    openclaw) printf 'OpenClaw, in its own container' ;;
  esac
}

# kb_client_env <name> <key>: one value from a client's client.env.
kb_client_env() {
  local file="$KB_CLIENTS_DIR/$1/client.env" line
  [[ -f "$file" ]] || return 1
  while IFS= read -r line; do
    [[ "$line" == "$2="* ]] && { printf '%s' "${line#*=}"; return 0; }
  done < "$file"
  return 1
}

kb_client_add() {
  local target="${1:-}" name="" force=0
  [[ -n "$target" ]] || die "usage: ./kb client add <claude-code|codex|copilot> [--name NAME] [--force]"
  shift
  while (( $# )); do
    case "$1" in
      --name) name="${2:-}"; shift 2 || die "--name needs a value" ;;
      --force) force=1; shift ;;
      *) die "unknown option: $1" ;;
    esac
  done
  if [[ "$target" == openclaw ]]; then
    kb_client_add_openclaw "${name:-openclaw}"
    return
  fi
  local skills_root
  skills_root="$(kb_client_skills_dir "$target")" ||
    die "unknown terminal '$target'; choose one of: $KB_CLIENT_TARGETS"
  name="${name:-$target}"
  [[ "$name" =~ ^[a-z][a-z0-9-]{0,63}$ ]] || die "client names are lowercase letters, digits and hyphens"
  [[ "$name" != "$KB_AGENT_CLIENT_NAME" ]] || die "$name is the agent's client name; choose another with --name"

  kb_brain_prepare
  kb_require_secret_store
  kb_brain_running || die "the brain is not running; run: ./kb up"

  local client_dir="$KB_CLIENTS_DIR/$name"
  local skill_dir="$skills_root/katabrain-memory"
  [[ ! -e "$client_dir/client.env" ]] ||
    die "a client named $name already exists; choose another with --name, or ./kb client revoke $name first"
  if [[ -e "$skill_dir" && ! -f "$skill_dir/.katabrain" ]] && (( ! force )); then
    die "$skill_dir exists and was not installed by kb; move it away, or rerun with --force to replace it (it is kept as a backup)"
  fi
  if [[ -f "$skill_dir/.katabrain" ]] && ! grep -qx "client=$name instance=$KB_INSTANCE" "$skill_dir/.katabrain"; then
    die "$skill_dir belongs to another KataBrain client ($(head -1 "$skill_dir/.katabrain")); revoke that one first"
  fi

  step "Registering $name with the brain"
  kb_register_client "$name" "$KB_CLIENT_KEYCHAIN_SERVICE" "$name" "KataBrain ($KB_INSTANCE) client $name"
  local client_id="$KB_REGISTERED_ID"
  ok "client $client_id registered; its secret is in $(kb_secret_store_name)"

  step "Installing the katabrain-memory skill for $(kb_client_title "$target")"
  mkdir -p "$client_dir/home"
  chmod 0700 "$client_dir" "$client_dir/home"
  {
    printf '# KataBrain client %s (instance %s). Not secret.\n' "$name" "$KB_INSTANCE"
    printf 'KATABRAIN_CLIENT_NAME=%s\n' "$name"
    printf 'KATABRAIN_CLIENT_TARGET=%s\n' "$target"
    printf 'KATABRAIN_CLIENT_ID=%s\n' "$client_id"
    printf 'KATABRAIN_SKILL_DIR=%s\n' "$skill_dir"
    printf 'KATABRAIN_BRAIN_URL=%s\n' "$(kb_brain_url)"
    printf 'KATABRAIN_BRAIN_CONTAINER=%s\n' "$(kb_client_brain_container)"
    printf 'KATABRAIN_CLIENT_IMAGE=%s\n' "$KB_GBRAIN_IMAGE"
    printf 'KATABRAIN_KEYSTORE=%s\n' "$KB_SECRET_STORE"
    printf 'KATABRAIN_SECRET_SERVICE=%s\n' "$KB_CLIENT_KEYCHAIN_SERVICE"
    printf 'KATABRAIN_SECRET_FILE_DIR=%s\n' "$KB_SECRET_FILE_DIR"
    printf 'KATABRAIN_DOCKER=%s\n' "$KB_DOCKER"
  } > "$client_dir/client.env"

  if [[ -e "$skill_dir" && ! -f "$skill_dir/.katabrain" ]]; then
    local backup
    backup="$skill_dir.backup-$(date +%Y%m%d%H%M%S)"
    mv "$skill_dir" "$backup"
    warn "moved the existing skill to $backup"
  fi
  kb_install_skill "$skill_dir" "$client_dir" "$name"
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

  next "open $(kb_client_title "$target") and ask it to remember something, e.g. \"remember that my KataBrain is set up\"."
}

# An OpenClaw (or AlphaClaw) running in its own container: its own client, and
# what to give the container. The client layer (integrations/openclaw) does
# the rest inside it.
kb_client_add_openclaw() {
  local name="$1"
  [[ "$name" =~ ^[a-z][a-z0-9-]{0,63}$ ]] || die "client names are lowercase letters, digits and hyphens"
  [[ "$name" != "$KB_AGENT_CLIENT_NAME" ]] || die "$name is the agent's client name; choose another with --name"
  kb_brain_prepare
  kb_require_secret_store
  kb_brain_running || die "the brain is not running; run: ./kb up"
  local client_dir="$KB_CLIENTS_DIR/$name"
  [[ ! -e "$client_dir/client.env" ]] ||
    die "a client named $name already exists; choose another with --name, or ./kb client revoke $name first"

  step "Registering $name with the brain"
  kb_register_client "$name" "$KB_CLIENT_KEYCHAIN_SERVICE" "$name" "KataBrain ($KB_INSTANCE) client $name"
  local client_id="$KB_REGISTERED_ID"
  mkdir -p "$client_dir"
  chmod 0700 "$client_dir"
  {
    printf '# KataBrain client %s (instance %s). Not secret.\n' "$name" "$KB_INSTANCE"
    printf 'KATABRAIN_CLIENT_NAME=%s\n' "$name"
    printf 'KATABRAIN_CLIENT_TARGET=openclaw\n'
    printf 'KATABRAIN_CLIENT_ID=%s\n' "$client_id"
    printf 'KATABRAIN_BRAIN_URL=%s\n' "$(kb_brain_url)"
  } > "$client_dir/client.env"
  ok "client $client_id registered; its secret is in $(kb_secret_store_name)"

  step "What $name's container needs"
  say "  Its image: COPY --from the KataBrain client layer (integrations/openclaw/README.md)."
  if kb_tunnel_on; then
    say "  Its network: any with internet access; the brain is https://$KATABRAIN_TUNNEL_HOSTNAME."
  else
    say "  Its network: the brain's, $(kb_brain_network)."
  fi
  say "  Its environment:"
  say "    GBRAIN_HOME=<a directory on its persistent volume, e.g. /data/.katabrain>"
  say "    GBRAIN_REMOTE_ISSUER_URL=$(kb_brain_url)/"
  say "    GBRAIN_REMOTE_MCP_URL=$(kb_brain_url)/mcp"
  say "    GBRAIN_REMOTE_CLIENT_ID=$client_id"
  say "    GBRAIN_REMOTE_CLIENT_SECRET=<from ./kb client secret $name; keep it in your secret store>"
  if ! kb_tunnel_on; then say "    KATABRAIN_BRAIN_RELAY=gbrain:$KATABRAIN_PORT"; fi
  next "inside the container: /opt/katabrain/bin/katabrain-openclaw-setup, then /opt/katabrain/bin/katabrain-verify"
}

# kb client refresh: after an update, every terminal's installed copy gets
# this release's launcher and SKILL.md, and points at this release's image.
# Nothing is registered again; the credentials stay.
kb_client_refresh() {
  [[ $# -eq 0 ]] || die "usage: ./kb client refresh"
  kb_brain_prepare
  local name target skill env tmp refreshed=0
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    target="$(kb_client_env "$name" KATABRAIN_CLIENT_TARGET || printf 'claude-code')"
    [[ "$target" == openclaw ]] && continue
    skill="$(kb_client_env "$name" KATABRAIN_SKILL_DIR || true)"
    env="$KB_CLIENTS_DIR/$name/client.env"
    tmp="$(mktemp "$KB_CLIENTS_DIR/$name/.client.XXXXXX")"
    sed -e "s#^KATABRAIN_CLIENT_IMAGE=.*#KATABRAIN_CLIENT_IMAGE=$KB_GBRAIN_IMAGE#" \
        -e "s#^KATABRAIN_BRAIN_URL=.*#KATABRAIN_BRAIN_URL=$(kb_brain_url)#" \
        -e "s#^KATABRAIN_BRAIN_CONTAINER=.*#KATABRAIN_BRAIN_CONTAINER=$(kb_client_brain_container)#" \
        -e "s#^KATABRAIN_DOCKER=.*#KATABRAIN_DOCKER=$KB_DOCKER#" "$env" > "$tmp"
    mv "$tmp" "$env"
    if [[ -n "$skill" && -f "$skill/.katabrain" ]] && grep -qx "client=$name instance=$KB_INSTANCE" "$skill/.katabrain"; then
      kb_install_skill "$skill" "$KB_CLIENTS_DIR/$name" "$name"
      ok "$name: skill refreshed in $skill"
    else
      warn "$name: its skill is no longer where kb installed it; ./kb client revoke $name and add it again"
    fi
    refreshed=$(( refreshed + 1 ))
  done < <(kb_client_names)
  (( refreshed )) || say "  no terminal clients to refresh"
}

# The container whose network a terminal's thin client shares to reach a
# localhost brain; none for an https one.
kb_client_brain_container() {
  if ! kb_tunnel_on; then kb_brain_container; fi
}

# The Compose network a container must join to reach the brain by name.
kb_brain_network() { printf '%s_default' "$KB_INSTANCE"; }

# kb client secret <name>: prints an OpenClaw client's secret, to hand to its
# container's own secret store. Terminals never need it: their launcher reads
# the keychain.
kb_client_secret() {
  local name="${1:-}"
  [[ -n "$name" && $# -eq 1 ]] || die "usage: ./kb client secret <name>"
  kb_load_settings
  kb_require_secret_store
  [[ -f "$KB_CLIENTS_DIR/$name/client.env" ]] || die "no client named $name; ./kb client list shows them"
  [[ "$(kb_client_env "$name" KATABRAIN_CLIENT_TARGET || true)" == openclaw ]] ||
    die "$name is a terminal client; its launcher reads the secret itself, so there is nothing to copy"
  store_get "$KB_CLIENT_KEYCHAIN_SERVICE" "$name" || die "the secret for $name is missing"
  printf '\n'
}

# kb_register_client <name> <store service> <store account> <label>: registers
# an OAuth client (client_credentials, read and write on the default source)
# and sets KB_REGISTERED_ID. Gbrain prints the secret once; it is captured
# here, never shown, and goes straight to the secret store.
KB_REGISTERED_ID=""
kb_register_client() {
  local name="$1" service="$2" account="$3" label="$4"
  local default_source output client_id="" client_secret="" line
  default_source="$(jq_from_json default_source <"$KB_SOURCES")"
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
  store_set "$service" "$account" "$label" "$client_secret"
  unset client_secret
  KB_REGISTERED_ID="$client_id"
}

# kb_install_skill <skill dir> <client dir> <client name>: SKILL.md with this
# copy's launcher path written in, the launcher, and the files that tie it to
# its client.
kb_install_skill() {
  local skill_dir="$1" client_dir="$2" name="$3" launcher
  launcher="$skill_dir/scripts/gbrain"
  mkdir -p "$skill_dir/scripts"
  sed "s#{{LAUNCHER}}#$launcher#g" "$KB_ROOT/clients/katabrain-memory/SKILL.md" > "$skill_dir/SKILL.md"
  cp "$KB_ROOT/clients/katabrain-memory/scripts/gbrain" "$launcher"
  chmod 0755 "$launcher"
  printf 'KATABRAIN_CLIENT_DIR=%s\n' "$client_dir" > "$skill_dir/scripts/client.conf"
  printf 'client=%s instance=%s\n' "$name" "$KB_INSTANCE" > "$skill_dir/.katabrain"
}

kb_client_list() {
  [[ $# -eq 0 ]] || die "usage: ./kb client list"
  kb_brain_prepare
  local names
  names="$(kb_client_names)"
  if [[ -z "$names" ]]; then
    say "no clients yet"
    next "./kb client add <claude-code|codex|copilot|openclaw>"
    return 0
  fi

  # What the brain itself knows, so a client revoked elsewhere shows as such.
  local known=""
  if kb_brain_running; then
    known="$(kb_compose exec -T -u bun gbrain sh -c \
      'gbrain auth clients --json | jq -r ".clients[] | \"\(.client_id) \(if .revoked then \"revoked\" else \"active\" end)\""' 2>/dev/null || true)"
  fi

  step "Clients of \"$KB_INSTANCE\""
  local name target id state skill
  while IFS= read -r name; do
    target="$(kb_client_env "$name" KATABRAIN_CLIENT_TARGET || printf 'claude-code')"
    id="$(kb_client_env "$name" KATABRAIN_CLIENT_ID || true)"
    skill="$(kb_client_env "$name" KATABRAIN_SKILL_DIR || true)"
    if [[ -z "$known" ]]; then
      state="brain not running"
    else
      state="$(awk -v id="$id" '$1 == id { print $2 }' <<<"$known")"
      state="${state:-unknown to the brain}"
    fi
    say "  $name  ($(kb_client_title "$target"), $state)"
    if [[ "$target" == openclaw ]]; then
      say "    ${KB_DIM}${id:0:18}…  in its own container (./kb client secret $name)${KB_RESET}"
    else
      say "    ${KB_DIM}${id:0:18}…  skill: ${skill:-?}${KB_RESET}"
    fi
  done <<<"$names"
  next "./kb client revoke <name> cuts one off; ./kb client add <terminal> adds another."
}

kb_client_revoke() {
  local name="${1:-}"
  [[ -n "$name" && $# -eq 1 ]] || die "usage: ./kb client revoke <name>"
  kb_brain_prepare
  kb_require_secret_store
  [[ -f "$KB_CLIENTS_DIR/$name/client.env" ]] || die "no client named $name; ./kb client list shows them"
  kb_brain_running || die "the brain is not running; run ./kb up first, so the credential is revoked where it counts"

  local id skill
  id="$(kb_client_env "$name" KATABRAIN_CLIENT_ID)" || die "$name has no client ID on record"
  [[ "$id" =~ ^gbrain_cl_[0-9a-f]+$ ]] || die "$name has an invalid client ID on record"
  skill="$(kb_client_env "$name" KATABRAIN_SKILL_DIR || true)"

  step "Revoking $name"
  # In the brain first: from here on the credential is useless everywhere,
  # whatever happens to the local copies below.
  local out
  if ! out="$(kb_brain auth revoke-client "$id" 2>&1)"; then
    if [[ "$out" == *"No client found"* ]]; then
      warn "the brain no longer knew $name; cleaning up the local copies"
    else
      die "the brain refused to revoke $name: $(printf '%s' "$out" | tail -2)"
    fi
  fi
  ok "revoked in the brain (its access tokens are gone too)"
  store_delete "$KB_CLIENT_KEYCHAIN_SERVICE" "$name" || true
  ok "secret removed from $(kb_secret_store_name)"
  if [[ -n "$skill" && -f "$skill/.katabrain" ]] && grep -qx "client=$name instance=$KB_INSTANCE" "$skill/.katabrain"; then
    rm -rf "$skill"
    ok "skill removed from $skill"
  elif [[ -n "$skill" && -e "$skill" ]]; then
    warn "left $skill alone: it is not $name's copy"
  fi
  rm -rf "${KB_CLIENTS_DIR:?}/$name"
  next "./kb client list"
}

# jq_from_json <key>: a top-level string from JSON on stdin, without needing jq
# on this machine. Only for files kb wrote itself.
jq_from_json() {
  sed -n "s/^[[:space:]]*\"$1\"[[:space:]]*:[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" | head -n 1
}

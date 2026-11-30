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
readonly KB_CLIENT_TARGETS="claude-code codex copilot claude-desktop openclaw"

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
    *) die "usage: ./kb client add <claude-code|codex|copilot|claude-desktop|openclaw> [--name NAME] [--force] | list | revoke <name> | secret <name> | refresh" ;;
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
    claude-desktop) printf 'Claude Desktop and Cowork' ;;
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
  [[ -n "$target" ]] || die "usage: ./kb client add <claude-code|codex|copilot|claude-desktop> [--name NAME] [--force]"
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
  if [[ "$target" == claude-desktop ]]; then
    kb_client_add_desktop "${name:-claude-desktop}" "$force"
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

# --- Claude Desktop and Cowork ------------------------------------------------
#
# Claude Desktop starts the local MCP servers in its config file when it
# starts, and the Cowork sessions it runs on this Mac use them too. kb's entry
# runs the thin client's stdio bridge: `gbrain serve` relays each tool call to
# the brain with this client's own credential and opens no database. It lists
# Gbrain's starter surface in full (memory, search, pages; no deletes or admin
# operations): Claude Desktop reads the tool list once per session, so a tool
# request_tools adds later never reaches it. kb edits the file with the jq in
# the brain's image, knows its own entry by the launcher's path, and never
# touches a server it did not add.

KB_DESKTOP_SERVE=(serve --surface starter)

kb_client_add_desktop() {
  local name="$1" force="$2" config current owner
  [[ "$name" =~ ^[a-z][a-z0-9-]{0,63}$ ]] || die "client names are lowercase letters, digits and hyphens"
  [[ "$name" != "$KB_AGENT_CLIENT_NAME" ]] || die "$name is the agent's client name; choose another with --name"
  config="$(kb_desktop_config)" || die "kb sets up Claude Desktop on macOS only"
  kb_brain_prepare
  kb_require_secret_store
  kb_brain_running || die "the brain is not running; run: ./kb up"

  local client_dir="$KB_CLIENTS_DIR/$name"
  local launcher_dir="$client_dir/desktop"
  [[ ! -e "$client_dir/client.env" ]] ||
    die "a client named $name already exists; choose another with --name, or ./kb client revoke $name first"
  current="$(kb_desktop_command)" ||
    die "could not read $config as JSON; fix it (Claude → Settings → Developer → Edit Config) and rerun"
  if [[ -n "$current" && "$current" != "$KB_CLIENTS_DIR/"* ]] && (( ! force )); then
    die "Claude Desktop already has a \"$(kb_desktop_server_name)\" server that kb did not add; remove it, or rerun with --force to replace it (the config is backed up first)"
  fi
  if [[ "$current" == "$KB_CLIENTS_DIR/"* ]]; then
    owner="${current#"$KB_CLIENTS_DIR"/}"
    owner="${owner%%/*}"
    [[ ! -f "$KB_CLIENTS_DIR/$owner/client.env" ]] ||
      die "Claude Desktop's \"$(kb_desktop_server_name)\" server belongs to the KataBrain client $owner; revoke that one first"
  fi
  if kb_desktop_running; then
    die "Claude Desktop is running; quit it (Claude → Quit Claude) and rerun: it reads its MCP servers only when it starts"
  fi

  step "Registering $name with the brain"
  kb_register_client "$name" "$KB_CLIENT_KEYCHAIN_SERVICE" "$name" "KataBrain ($KB_INSTANCE) client $name"
  local client_id="$KB_REGISTERED_ID"
  ok "client $client_id registered; its secret is in $(kb_secret_store_name)"

  step "Installing the thin client for $(kb_client_title claude-desktop)"
  mkdir -p "$client_dir/home"
  chmod 0700 "$client_dir" "$client_dir/home"
  {
    printf '# KataBrain client %s (instance %s). Not secret.\n' "$name" "$KB_INSTANCE"
    printf 'KATABRAIN_CLIENT_NAME=%s\n' "$name"
    printf 'KATABRAIN_CLIENT_TARGET=claude-desktop\n'
    printf 'KATABRAIN_CLIENT_ID=%s\n' "$client_id"
    printf 'KATABRAIN_SKILL_DIR=%s\n' "$launcher_dir"
    printf 'KATABRAIN_BRAIN_URL=%s\n' "$(kb_brain_url)"
    printf 'KATABRAIN_BRAIN_CONTAINER=%s\n' "$(kb_client_brain_container)"
    printf 'KATABRAIN_CLIENT_IMAGE=%s\n' "$KB_GBRAIN_IMAGE"
    printf 'KATABRAIN_KEYSTORE=%s\n' "$KB_SECRET_STORE"
    printf 'KATABRAIN_SECRET_SERVICE=%s\n' "$KB_CLIENT_KEYCHAIN_SERVICE"
    printf 'KATABRAIN_SECRET_FILE_DIR=%s\n' "$KB_SECRET_FILE_DIR"
    printf 'KATABRAIN_DOCKER=%s\n' "$KB_DOCKER"
  } > "$client_dir/client.env"
  kb_install_skill "$launcher_dir" "$client_dir" "$name" launcher
  local launcher="$launcher_dir/scripts/gbrain"
  ok "launcher installed in $launcher_dir"

  step "Checking the connection"
  local init
  init="$("$launcher" init --mcp-only --non-interactive --force --json 2>&1)" ||
    die "the thin client could not be configured: $(printf '%s' "$init" | tail -3)"
  grep -Eq '"oauth_secret_in_config"[[:space:]]*:[[:space:]]*false' <<<"$init" ||
    die "the thin client wrote its secret to disk; refusing to continue"
  local check
  check="$("$launcher" search "katabrain" --json 2>&1)" ||
    die "$name could not reach the brain: $(printf '%s' "$check" | tail -3)"
  kb_desktop_check_bridge "$launcher"
  ok "$name reads the brain, and its MCP server answers"

  step "Adding it to Claude Desktop"
  kb_desktop_write "$launcher"
  ok "Claude Desktop runs it as \"$(kb_desktop_server_name)\" (the previous config is kept as ${config##*/}.katabrain-backup)"

  next "open Claude Desktop: chats and Cowork sessions on this Mac now have the \"$(kb_desktop_server_name)\" tools. Ask it to remember something."
}

# The config file Claude Desktop reads. Claude Desktop runs on macOS and
# Windows; kb sets it up on macOS.
kb_desktop_config() {
  if [[ -n "${KATABRAIN_CLAUDE_DESKTOP_CONFIG:-}" ]]; then
    printf '%s' "$KATABRAIN_CLAUDE_DESKTOP_CONFIG"
  elif [[ "$(uname -s)" == Darwin ]]; then
    printf '%s' "$HOME/Library/Application Support/Claude/claude_desktop_config.json"
  else
    return 1
  fi
}

# The server's name in Claude Desktop; Cowork shows the same name.
kb_desktop_server_name() {
  if [[ "$KB_INSTANCE" == katabrain ]]; then printf 'katabrain'; else printf 'katabrain-%s' "$KB_INSTANCE"; fi
}

kb_desktop_running() {
  "${KATABRAIN_PGREP_BIN:-pgrep}" -x Claude >/dev/null 2>&1
}

# kb_jq <args...>: jq from the brain's image, stdin to stdout, without network.
# Compose built the image and labelled it with the project; cleared here, so
# the container is not taken for part of the deployment.
kb_jq() {
  "$KB_DOCKER" run --rm -i --network none \
    --label com.docker.compose.project= --label com.docker.compose.service= --label com.docker.compose.version= \
    --entrypoint jq "$KB_GBRAIN_IMAGE" "$@"
}

# The command Claude Desktop runs under kb's server name, if any. Fails when
# the file cannot be read as JSON.
kb_desktop_command() {
  local config
  config="$(kb_desktop_config)" || return 0
  [[ -f "$config" ]] || return 0
  kb_jq -r --arg k "$(kb_desktop_server_name)" '.mcpServers[$k].command // empty' <"$config" 2>/dev/null
}

# The entry's arguments, as JSON.
kb_desktop_args_json() {
  local args="" arg
  for arg in "${KB_DESKTOP_SERVE[@]}"; do args+="${args:+,}\"$arg\""; done
  printf '[%s]' "$args"
}

# kb_desktop_current <launcher>: kb's entry runs this launcher with this
# release's arguments.
kb_desktop_current() {
  local config
  config="$(kb_desktop_config)" || return 1
  [[ -f "$config" ]] || return 1
  kb_jq -e --arg k "$(kb_desktop_server_name)" --arg cmd "$1" --argjson args "$(kb_desktop_args_json)" \
    '.mcpServers[$k] == {command: $cmd, args: $args}' <"$config" >/dev/null 2>&1
}

# kb_desktop_write <launcher|"">: points kb's server at the launcher, or removes
# it. The file as it was is kept beside it.
kb_desktop_write() {
  local launcher="$1" config tmp filter
  config="$(kb_desktop_config)" || return 1
  if [[ -n "$launcher" ]]; then
    filter='.mcpServers = ((.mcpServers // {}) + {($k): {command: $cmd, args: $args}})'
  else
    filter='if .mcpServers then .mcpServers |= del(.[$k]) else . end'
  fi
  mkdir -p "$(dirname "$config")"
  tmp="$(mktemp "$config.XXXXXX")"
  if ! { if [[ -f "$config" ]]; then cat "$config"; else printf '{}'; fi; } |
      kb_jq --arg k "$(kb_desktop_server_name)" --arg cmd "$launcher" --argjson args "$(kb_desktop_args_json)" "$filter" >"$tmp" ||
      [[ ! -s "$tmp" ]]; then
    rm -f "$tmp"
    die "could not update $config; is it valid JSON?"
  fi
  [[ ! -f "$config" ]] || cp -p "$config" "$config.katabrain-backup"
  mv "$tmp" "$config"
}

# kb_desktop_ensure <name> <launcher>: the entry exists and runs this launcher
# with this release's arguments.
kb_desktop_ensure() {
  local name="$1" launcher="$2" current
  if ! current="$(kb_desktop_command)"; then
    warn "$name: could not read Claude Desktop's config as JSON; fix it, then run ./kb client refresh"
    return 0
  fi
  if [[ "$current" == "$launcher" ]] && kb_desktop_current "$launcher"; then
    ok "$name: launcher refreshed; Claude Desktop runs it as \"$(kb_desktop_server_name)\""
  elif [[ -n "$current" && "$current" != "$KB_CLIENTS_DIR/"* ]]; then
    warn "$name: Claude Desktop's \"$(kb_desktop_server_name)\" server is not kb's; left alone"
  elif kb_desktop_running; then
    warn "$name: its Claude Desktop entry is missing or out of date; quit Claude Desktop, then run ./kb client refresh"
  else
    kb_desktop_write "$launcher"
    ok "$name: launcher refreshed, and its Claude Desktop entry written"
  fi
}

# kb_desktop_remove <launcher>: removes kb's entry when it runs this launcher.
kb_desktop_remove() {
  local launcher="$1" current
  kb_desktop_config >/dev/null || return 0
  if ! current="$(kb_desktop_command)"; then
    warn "could not read Claude Desktop's config as JSON; remove its \"$(kb_desktop_server_name)\" server yourself"
    return 0
  fi
  [[ "$current" == "$launcher" ]] || return 0
  kb_desktop_write ""
  ok "removed \"$(kb_desktop_server_name)\" from Claude Desktop's config"
  if kb_desktop_running; then warn "Claude Desktop is running: quit and reopen it, so it stops the server"; fi
}

# kb_desktop_check_bridge <launcher>: an MCP initialize through the launcher, as
# Claude Desktop sends it. Input stays open until the answer arrives, since the
# bridge stops at the end of its input.
kb_desktop_check_bridge() {
  local launcher="$1" dir pid waited=0 answered=0 err
  dir="$(mktemp -d)"
  mkfifo "$dir/in"
  "$launcher" "${KB_DESKTOP_SERVE[@]}" <"$dir/in" >"$dir/out" 2>"$dir/err" &
  pid=$!
  exec 3>"$dir/in"
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"katabrain-kb","version":"1"}}}' >&3
  while (( waited < 60 )) && ! grep -q '"serverInfo"' "$dir/out" 2>/dev/null && kill -0 "$pid" 2>/dev/null; do
    sleep 1
    waited=$(( waited + 1 ))
  done
  exec 3>&-
  wait "$pid" 2>/dev/null || true
  grep -q '"serverInfo"' "$dir/out" 2>/dev/null && answered=1
  err="$(tail -3 "$dir/err" 2>/dev/null)"
  rm -rf "$dir"
  (( answered )) || die "the MCP server did not answer: ${err:-nothing within 60 seconds}"
}

# kb_client_owns <name> <dir>: the copy in <dir> is that client's.
kb_client_owns() {
  [[ -n "$2" && -f "$2/.katabrain" ]] && grep -qx "client=$1 instance=$KB_INSTANCE" "$2/.katabrain"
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
    if [[ "$target" == claude-desktop ]] && kb_client_owns "$name" "$skill"; then
      kb_install_skill "$skill" "$KB_CLIENTS_DIR/$name" "$name" launcher
      kb_desktop_ensure "$name" "$skill/scripts/gbrain"
    elif [[ -n "$skill" && -f "$skill/.katabrain" ]] && grep -qx "client=$name instance=$KB_INSTANCE" "$skill/.katabrain"; then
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

# kb_install_skill <skill dir> <client dir> <client name> [launcher]: SKILL.md
# with this copy's launcher path written in, the launcher, and the files that
# tie it to its client. With "launcher", no SKILL.md: Claude Desktop runs the
# launcher as an MCP server instead of reading a skill.
kb_install_skill() {
  local skill_dir="$1" client_dir="$2" name="$3" only="${4:-}" launcher
  launcher="$skill_dir/scripts/gbrain"
  mkdir -p "$skill_dir/scripts"
  if [[ "$only" != launcher ]]; then
    sed "s#{{LAUNCHER}}#$launcher#g" "$KB_ROOT/clients/katabrain-memory/SKILL.md" > "$skill_dir/SKILL.md"
  fi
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
    elif [[ "$target" == claude-desktop ]]; then
      say "    ${KB_DIM}${id:0:18}…  Claude Desktop's MCP server \"$(kb_desktop_server_name)\"${KB_RESET}"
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

  local id skill target
  id="$(kb_client_env "$name" KATABRAIN_CLIENT_ID)" || die "$name has no client ID on record"
  target="$(kb_client_env "$name" KATABRAIN_CLIENT_TARGET || true)"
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
  [[ "$target" != claude-desktop || -z "$skill" ]] || kb_desktop_remove "$skill/scripts/gbrain"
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

# shellcheck shell=bash
#
# kb setup: checks the machine, asks for what only you can provide (the
# knowledge repository and three keys), checks each with its provider, and
# stores them. Rerunning it is safe: stored values are offered as defaults,
# and the generated ones (admin token, database password) are never replaced.

kb_cmd_setup() {
  local brain_only=0 arg
  for arg in "$@"; do
    case "$arg" in
      --brain-only) brain_only=1 ;;
      *) die "usage: ./kb setup [--brain-only]" ;;
    esac
  done

  step "Checking this machine"
  case "$(uname -s)" in
    Darwin|Linux) ;;
    *) die "kb runs on macOS and Linux" ;;
  esac
  local tool
  for tool in curl openssl; do
    command -v "$tool" >/dev/null || die "$tool is missing; install it and rerun"
  done
  kb_require_docker
  ok "Docker $("$KB_DOCKER" version --format '{{.Server.Version}}' 2>/dev/null) with Compose $("$KB_DOCKER" compose version --short)"
  kb_guard_foreign_project

  mkdir -p "$KB_CONFIG_DIR"
  chmod 0700 "$KB_CONFIG_DIR"
  # A rerun keeps the recorded choices, the secret store first among them.
  kb_read_env_file "$KB_SETTINGS" "${KB_SETTING_KEYS[@]}" || true
  kb_require_secret_store
  ok "secrets go to $(kb_secret_store_name)"
  if [[ "$KB_SECRET_STORE" == file ]]; then
    warn "no desktop keyring is reachable here, so secrets are kept in files readable only by you"
    warn "(like SSH keys). On a desktop, run setup in a graphical session to use the keyring."
  fi

  step "Knowledge repository"
  say "Your brain keeps its pages as Markdown in a private GitHub repository. Create"
  say "one (tick \"Add a README\" so it has a first commit) and give its name here."
  local repo branch
  while :; do
    repo="$(ask "GitHub repository (owner/name or URL)" "$(kb_repo_slug "${KATABRAIN_KNOWLEDGE_REPO:-}")")" ||
      die "setup cancelled"
    repo="$(kb_normalize_repo "$repo")" && break
    warn "expected owner/name or https://github.com/owner/name"
  done
  branch="$(ask "Branch" "${KATABRAIN_KNOWLEDGE_BRANCH:-main}")" || die "setup cancelled"
  [[ "$branch" =~ ^[A-Za-z0-9._/-]+$ ]] || die "unexpected branch name: $branch"
  KATABRAIN_KNOWLEDGE_REPO="$repo" KATABRAIN_KNOWLEDGE_BRANCH="$branch"

  step "Keys"
  say "Each key is checked with its provider and kept in $(kb_secret_store_name)."
  say "  GitHub token: a fine-grained token for that one repository, with Contents: Read and write."
  say "  OpenAI and Anthropic: API keys from platform.openai.com and console.anthropic.com."
  local name value mode
  for name in github-pat openai-api-key anthropic-api-key; do
    mode=required
    secret_has "$name" && mode=keep
    value="$(kb_prompt_secret "$name" "$mode")" || die "setup cancelled"
    secret_set "$name" "$value"
  done
  unset value
  for name in admin-token postgres-password; do
    if secret_has "$name"; then
      ok "$name already generated (kept)"
    else
      secret_set "$name" "$(secret_generate "$name")"
      ok "generated $name"
    fi
  done

  if (( ! brain_only )); then
    kb_setup_agent
  fi

  step "Settings"
  KATABRAIN_PORT="${KATABRAIN_PORT:-$(kb_free_port 3131)}"
  KATABRAIN_TZ="${KATABRAIN_TZ:-$(kb_host_timezone)}"
  KATABRAIN_GIT_AUTHOR_NAME="${KATABRAIN_GIT_AUTHOR_NAME:-KataBrain}"
  KATABRAIN_GIT_AUTHOR_EMAIL="${KATABRAIN_GIT_AUTHOR_EMAIL:-katabrain@localhost}"
  kb_write_settings
  kb_write_sources
  ok "brain on http://localhost:$KATABRAIN_PORT (this machine only), time zone $KATABRAIN_TZ"
  if [[ "${KATABRAIN_AGENT:-}" == yes ]]; then
    ok "agent dashboard on http://localhost:$KATABRAIN_AGENT_PORT, Telegram bot @$KATABRAIN_TELEGRAM_BOT"
  fi
  ok "settings in $KB_CONFIG_DIR"

  next "./kb up"
}

# The Telegram agent: a bot, an empty repository for the agent's workspace with
# a token of its own, and the model. The agent's token never reaches the
# knowledge repository: the agent writes knowledge only through the brain.
kb_setup_agent() {
  step "Telegram agent"
  say "The agent is AlphaClaw (OpenClaw), reached through your own Telegram bot."
  say "  Bot: in Telegram, message @BotFather, send /newbot, and copy the token it gives you."
  say "  Workspace: an EMPTY private GitHub repository (no README) where the agent keeps"
  say "  its instructions and skills, and a fine-grained token for that repository only,"
  say "  with Contents: Read and write."

  local name value mode repo
  mode=required
  secret_has telegram-bot-token && mode=keep
  value="$(kb_prompt_secret telegram-bot-token "$mode")" || die "setup cancelled"
  secret_set telegram-bot-token "$value"
  check_telegram_token "$value" || true
  KATABRAIN_TELEGRAM_BOT="${KB_TELEGRAM_BOT:-${KATABRAIN_TELEGRAM_BOT:-}}"

  if [[ -z "${KATABRAIN_AGENT_CLIENT_ID:-}" ]]; then
    while :; do
      repo="$(ask "Agent workspace repository (owner/name)" "${KATABRAIN_AGENT_REPO:-}")" || die "setup cancelled"
      repo="$(kb_normalize_repo "$repo")" && break
      warn "expected owner/name or https://github.com/owner/name"
    done
    KATABRAIN_AGENT_REPO="$(kb_repo_slug "$repo")"
    [[ "$KATABRAIN_AGENT_REPO" != "$(kb_repo_slug "${KATABRAIN_KNOWLEDGE_REPO:-}")" ]] ||
      die "the agent's workspace must be a different repository from your knowledge"
    mode=required
    secret_has agent-github-pat && mode=keep
    value="$(kb_prompt_secret agent-github-pat "$mode")" || die "setup cancelled"
    secret_set agent-github-pat "$value"
  else
    ok "the agent is already onboarded with workspace $KATABRAIN_AGENT_REPO (kept)"
  fi
  unset value

  KATABRAIN_AGENT_MODEL="$(ask "Model" "${KATABRAIN_AGENT_MODEL:-anthropic/claude-sonnet-5-5}")" || die "setup cancelled"
  [[ "$KATABRAIN_AGENT_MODEL" =~ ^anthropic/[a-z0-9.-]+$ ]] ||
    die "kb sets the agent up with your Anthropic key, so the model must be anthropic/<model>"

  for name in setup-password gateway-token webhook-token; do
    if secret_has "$name"; then
      ok "$name already generated (kept)"
    else
      secret_set "$name" "$(secret_generate "$name")"
      ok "generated $name"
    fi
  done
  KATABRAIN_AGENT=yes
  KATABRAIN_AGENT_PORT="${KATABRAIN_AGENT_PORT:-$(kb_free_port 3000)}"
}

# owner/name, https://github.com/owner/name(.git), git@github.com:owner/name.git
# -> https://github.com/owner/name.git (the only form the brain accepts).
kb_normalize_repo() {
  local r="$1"
  r="${r#https://github.com/}"
  r="${r#git@github.com:}"
  r="${r%.git}"
  r="${r%/}"
  [[ "$r" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  printf 'https://github.com/%s.git' "$r"
}

# The first port from $1 on that nothing on this machine answers.
kb_free_port() {
  local port="$1"
  while (( port < $1 + 20 )); do
    if ! (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      printf '%s' "$port"
      return 0
    fi
    port=$(( port + 1 ))
  done
  die "no free port between $1 and $(( $1 + 19 )); set KATABRAIN_PORT"
}

kb_host_timezone() {
  local tz
  tz="$(readlink /etc/localtime 2>/dev/null || true)"
  tz="${tz##*/zoneinfo/}"
  [[ "$tz" =~ ^[A-Za-z_]+(/[A-Za-z0-9_+-]+)*$ ]] && printf '%s' "$tz" || printf 'UTC'
}

# One source: the repository given above, cloned to /data/brain-knowledge and
# pushed with the github-pat secret (GBRAIN_GITHUB_PAT in the container).
kb_write_sources() {
  local tmp
  tmp="$(mktemp "$KB_CONFIG_DIR/.sources.XXXXXX")"
  cat > "$tmp" <<EOF
{
  "version": 1,
  "default_source": "default",
  "sources": [
    {
      "id": "default",
      "name": "Main Brain",
      "repository": "$KATABRAIN_KNOWLEDGE_REPO",
      "branch": "$KATABRAIN_KNOWLEDGE_BRANCH",
      "path": "/data/brain-knowledge",
      "credential_env": "GBRAIN_GITHUB_PAT",
      "federated": true
    }
  ]
}
EOF
  chmod 0644 "$tmp"
  mv "$tmp" "$KB_SOURCES"
}

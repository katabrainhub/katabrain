# shellcheck shell=bash
#
# kb agent: the Telegram agent (AlphaClaw / OpenClaw) beside the brain.
#
# `kb up` brings it up in four steps, each skipped once done:
#   1. register the agent's own OAuth client with the brain;
#   2. start the agent container;
#   3. onboard AlphaClaw through its own onboarding API, the one its web
#      wizard calls, with the model key, bot token and workspace repository;
#   4. finish: the thin client, the memory contract, the cautious exec policy
#      (katabrain-agent-finish, inside the container).
# `kb agent pair` then lets your Telegram account talk to it.

readonly KB_AGENT_CLIENT_NAME="telegram-agent"

kb_agent_enabled() { [[ "${KATABRAIN_AGENT:-}" == yes ]]; }

kb_cmd_agent() {
  local sub="${1:-}"
  shift || true
  case "$sub" in
    pair) kb_agent_pair "$@" ;;
    finish) kb_brain_prepare; kb_require_secret_store; kb_agent_require_running; kb_agent_finish ;;
    password) kb_agent_password "$@" ;;
    token) kb_agent_token "$@" ;;
    review) kb_agent_review "$@" ;;
    tools) kb_agent_tools "$@" ;;
    phone) kb_agent_phone "$@" ;;
    talk) kb_agent_talk "$@" ;;
    *) die "usage: ./kb agent pair | finish | review | tools | phone | talk | password | token" ;;
  esac
}

kb_agent_url() { printf 'http://localhost:%s' "$KATABRAIN_AGENT_PORT"; }

kb_agent_require_running() {
  kb_agent_enabled || die "this brain has no agent; run ./kb setup (without --brain-only) to add one"
  [[ "$("$KB_DOCKER" inspect -f '{{.State.Running}}' "$(kb_agent_container)" 2>/dev/null)" == true ]] ||
    die "the agent is not running; run: ./kb up"
}


# Called by kb up once the brain is healthy.
kb_agent_up() {
  kb_agent_register
  mkdir -p "$(kb_agent_tools_dir)" && chmod 0700 "$(kb_agent_tools_dir)" ||
    die "cannot create the agent's tools folder $(kb_agent_tools_dir)"

  step "Starting the agent"
  kb_settle_health "$(kb_agent_container)"
  if ! kb_compose_secrets up --detach --wait --wait-timeout 600 agent; then
    warn "the agent did not become healthy; its last log lines:"
    kb_compose logs --tail 40 agent >&2 || true
    die "see the lines above; ./kb compose logs agent shows everything"
  fi
  ok "agent healthy on $(kb_agent_url)"

  kb_agent_onboard
  kb_agent_finish
  # Docker may have given the agent's network another address since.
  if kb_phone_on && kb_phone_trust_proxy; then kb_agent_settle; fi
}

# 1. The agent's own credential, like a terminal's: revocable on its own, and
# the only thing it holds for the brain.
kb_agent_register() {
  if [[ -n "${KATABRAIN_AGENT_CLIENT_ID:-}" ]] && secret_has agent-client-secret; then
    return 0
  fi
  step "Registering the agent with the brain"
  kb_register_client "$KB_AGENT_CLIENT_NAME" "$KB_KEYCHAIN_SERVICE" agent-client-secret \
    "KataBrain ($KB_INSTANCE) agent-client-secret"
  KATABRAIN_AGENT_CLIENT_ID="$KB_REGISTERED_ID"
  kb_write_settings
  ok "agent client $KATABRAIN_AGENT_CLIENT_ID registered; its secret is in $(kb_secret_store_name)"
}

# kb_agent_api <method> <path> [session]: AlphaClaw's API on localhost. The
# JSON body comes on stdin; headers (the session cookie among them) through a
# pipe, so neither is on a command line. Sets KB_LAST_STATUS and KB_LAST_BODY.
kb_agent_api() {
  local method="$1" path="$2" session="${3:-}" body
  body="$(mktemp)"
  KB_LAST_STATUS="$("$KB_CURL_BIN" -sS -o "$body" -w '%{http_code}' --max-time 600 -X "$method" \
    -H @<(printf 'Content-Type: application/json\n'; [[ -z "$session" ]] || printf 'Cookie: setup_token=%s\n' "$session") \
    --data-binary @- "$(kb_agent_url)$path" 2>/dev/null)" || KB_LAST_STATUS=000
  KB_LAST_BODY="$(cat "$body")"
  rm -f "$body"
}

# Logs in with the setup password and prints the session token.
kb_agent_login() {
  local password headers token
  password="$(secret_get setup-password)" || die "the setup-password secret is missing; run: ./kb setup"
  headers="$(printf '{"password":"%s"}' "$password" |
    "$KB_CURL_BIN" -sS -o /dev/null -D - --max-time 30 -H 'Content-Type: application/json' \
      --data-binary @- "$(kb_agent_url)/api/auth/login" 2>/dev/null)" || return 1
  token="$(sed -n 's/^[Ss]et-[Cc]ookie: setup_token=\([^;[:space:]]*\).*/\1/p' <<<"$headers" | head -n 1)"
  [[ -n "$token" ]] || return 1
  printf '%s' "$token"
}

# 3. Onboarding, exactly as AlphaClaw's wizard submits it.
kb_agent_onboard() {
  local session
  session="$(kb_agent_login)" || die "could not log in to the agent with the stored setup password"
  kb_agent_api GET /api/onboard/status "$session" </dev/null
  if grep -q '"onboarded"[[:space:]]*:[[:space:]]*true' <<<"$KB_LAST_BODY"; then
    ok "the agent is onboarded"
    return 0
  fi

  # AlphaClaw 0.9.37 and its OpenClaw 2026.10.2 disagree on where a fresh
  # agent's credentials go; preparing the store with OpenClaw's own code first
  # lets onboarding through (images/agent/prepare-auth-store.mjs).
  kb_compose exec -T agent katabrain-agent-prepare >/dev/null 2>&1 ||
    warn "could not prepare the agent's credential store; onboarding may fail with AUTH_PROFILE_MIGRATION_REQUIRED"

  step "Onboarding the agent (about two minutes)"
  say "  AlphaClaw sets up its workspace in $KATABRAIN_AGENT_REPO, connects @$KATABRAIN_TELEGRAM_BOT"
  say "  and selects $KATABRAIN_AGENT_MODEL."
  local anthropic github telegram
  anthropic="$(secret_get anthropic-api-key)" || die "the anthropic-api-key secret is missing"
  github="$(secret_get agent-github-pat)" || die "the agent-github-pat secret is missing; run: ./kb setup"
  telegram="$(secret_get telegram-bot-token)" || die "the telegram-bot-token secret is missing; run: ./kb setup"
  # Every value is shape-checked when stored (no quotes or backslashes), so
  # printf builds valid JSON without escaping. Fed by process substitution: a
  # pipe would run kb_agent_api in a subshell and lose its result.
  kb_agent_api POST /api/onboard "$session" < <(
    printf '{"vars":[{"key":"ANTHROPIC_API_KEY","value":"%s"},{"key":"GITHUB_TOKEN","value":"%s"},{"key":"GITHUB_WORKSPACE_REPO","value":"%s"},{"key":"TELEGRAM_BOT_TOKEN","value":"%s"}],"modelKey":"%s"}' \
      "$anthropic" "$github" "$KATABRAIN_AGENT_REPO" "$telegram" "$KATABRAIN_AGENT_MODEL")
  unset anthropic github telegram
  # AlphaClaw logs the `openclaw onboard` command line, which carries the model
  # key and the gateway token, whether onboarding succeeds or not. Recreating
  # the container discards that log; the volume, and the onboarding, stay.
  kb_agent_drop_logs
  if [[ "$KB_LAST_STATUS" != 200 ]] || ! grep -q '"ok"[[:space:]]*:[[:space:]]*true' <<<"$KB_LAST_BODY"; then
    die "onboarding failed ($KB_LAST_STATUS): $(sed -n 's/.*"error"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' <<<"$KB_LAST_BODY")"
  fi
  ok "onboarded: workspace $KATABRAIN_AGENT_REPO, bot @$KATABRAIN_TELEGRAM_BOT, model $KATABRAIN_AGENT_MODEL"
  # The gateway starts in the background after onboarding.
  kb_wait_healthy "$(kb_agent_container)" 300 || warn "the agent is slow to report healthy after onboarding"
}

kb_agent_restart() {
  kb_compose restart agent >/dev/null 2>&1 || die "could not restart the agent"
  kb_wait_healthy "$(kb_agent_container)" 300 || die "the agent did not come back; ./kb compose logs agent"
}

# Commits what AlphaClaw rewrote while booting, and moves the governing-file
# baseline past kb's own changes (never past unreviewed ones).
kb_agent_settle() {
  local out
  out="$(kb_compose exec -T agent katabrain-agent-finish --settle 2>&1)" ||
    { printf '%s\n' "$out" | sed 's/^/  /' >&2; die "could not settle the agent's workspace"; }
  printf '%s\n' "$out" | sed 's/^\[agent-finish\] /  /'
}

kb_agent_drop_logs() {
  kb_compose_secrets up --detach --force-recreate --no-deps agent >/dev/null 2>&1 ||
    warn "could not recreate the agent; its log may hold the model key: ./kb compose up -d --force-recreate agent"
}

# 4. Inside the container; a restart applies a changed session bootstrap.
kb_agent_finish() {
  step "Connecting the agent to the brain"
  local out
  if ! out="$(kb_compose exec -T agent katabrain-agent-finish 2>&1)"; then
    printf '%s\n' "$out" | sed 's/^/  /' >&2
    die "the agent could not be finished; fix the error above and run ./kb agent finish"
  fi
  printf '%s\n' "$out" | sed 's/^\[agent-finish\] /  /'
  if grep -q 'restart needed' <<<"$out"; then
    say "  restarting the agent to apply that"
    kb_agent_restart
  fi
  kb_agent_settle
  local rc=0
  kb_compose exec -T agent agent-selfcheck 2>&1 | sed 's/^/  /' || rc=$?
  (( rc == 0 )) || warn "the agent self-check reported something above; ./kb status shows it again."
  ok "the agent captures to and answers from the brain"
}

kb_agent_pair() {
  [[ $# -eq 0 ]] || die "usage: ./kb agent pair"
  kb_brain_prepare
  kb_agent_require_running

  step "Pairing your Telegram account with @$KATABRAIN_TELEGRAM_BOT"
  say "  In Telegram, open https://t.me/$KATABRAIN_TELEGRAM_BOT and send it any message."
  say "  Waiting for it (three minutes)..."
  local deadline=$(( SECONDS + 180 )) requests=""
  while (( SECONDS < deadline )); do
    requests="$(kb_compose exec -T agent katabrain-agent-pair list 2>/dev/null || true)"
    [[ -n "$requests" ]] && break
    sleep 3
  done
  [[ -n "$requests" ]] || die "no message reached the bot; check the bot name and run ./kb agent pair again"

  local count line code id who choice
  count="$(grep -c . <<<"$requests")"
  if (( count > 1 )); then
    say "  More than one account wrote to the bot:"
    local i=0
    while IFS=$'\t' read -r code id who; do
      i=$(( i + 1 ))
      say "    $i. $who (Telegram id $id)"
    done <<<"$requests"
    choice="$(ask "Which one is you (number)")" || die "pairing cancelled"
    [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= count )) || die "no such entry"
    line="$(sed -n "${choice}p" <<<"$requests")"
  else
    line="$requests"
  fi
  IFS=$'\t' read -r code id who <<<"$line"
  say "  Message from $who (Telegram id $id)."
  confirm "Is that you? Approving lets this account talk to your agent" || die "not approved"
  [[ "$id" =~ ^-?[0-9]+$ ]] || die "OpenClaw reported no Telegram id for that request"
  kb_compose exec -T agent katabrain-agent-finish --checkpoint >/dev/null 2>&1 ||
    die "could not set the agent's own pending changes apart before pairing"
  kb_compose exec -T agent katabrain-agent-pair approve "$code" "$id" >/dev/null ||
    die "OpenClaw refused the pairing code"
  KATABRAIN_TELEGRAM_CHAT_ID="$id"
  kb_write_settings
  ok "paired: $who can talk to @$KATABRAIN_TELEGRAM_BOT, and approves anything outside its allowlist"
  say "  restarting the agent to apply it"
  kb_agent_restart
  kb_agent_settle
  next "in Telegram, ask your bot to remember something, then ask it back."
}

# The dashboard's login. Printed only on request: it is the one secret you
# type yourself.
# ./kb openclaw <args>: the OpenClaw CLI in the agent, against its state on
# /data and with the gateway's token (katabrain-openclaw).
kb_cmd_openclaw() {
  (( $# )) || die "usage: ./kb openclaw <command> (e.g. ./kb openclaw status, ./kb openclaw plugins list)"
  kb_brain_prepare
  kb_agent_require_running
  kb_exec_in agent -- katabrain-openclaw "$@"
}

# ./kb agent token: the gateway's token, for its dashboard's secret field
# (./kb agent token | pbcopy).
# kb agent review [--yes]: the changes to the agent's governing files (its
# instructions, the memory contract and skills, openclaw.json) since the last
# review, which the agent self-check holds until the owner accepts them.
# Accepting records the head reviewed; a change made meanwhile stays for the
# next review.
kb_agent_review() {
  local yes=0
  case "${1:-}" in
    "") ;;
    --yes) yes=1 ;;
    *) die "usage: ./kb agent review [--yes]" ;;
  esac
  kb_brain_prepare
  kb_agent_require_running

  step "Changes to the agent's governing files since your last review"
  local out head
  out="$(kb_compose exec -T agent katabrain-agent-finish --review)" ||
    die "the agent could not list its changes; see the lines above"
  head="$(sed -n 's/^head \([0-9a-f]\{7,40\}\)$/\1/p' <<<"$out" | tail -n 1)"
  [[ -n "$head" ]] || die "the agent reported no head"
  out="$(sed '$d' <<<"$out")"
  if [[ -z "$out" ]]; then
    ok "nothing awaits your review"
    return 0
  fi
  printf '%s\n' "$out"
  say "  These changes are your agent's standing instructions and configuration:"
  say "  accept them only if you, or a kb step you ran, made them."
  if (( ! yes )) && ! confirm "Accept them as reviewed, up to $head"; then
    say "  Left for review; the self-check keeps reporting them."
    return 0
  fi
  kb_compose exec -T agent katabrain-agent-finish --accept "$head" >/dev/null ||
    die "could not record the review"
  ok "reviewed up to $head; the self-check now checks from there"
}

# --- Your own tools -------------------------------------------------------------------
#
# A folder on this machine is mounted read-only at /opt/owner-tools in the
# agent. A program there that you allow runs without an approval: the agent
# can run it but not change it, so the approval you gave stays meaningful.
# Allowing a program in the agent's own volume instead would let it rewrite
# the program and run anything (the self-check reports such an entry).
#
#   ./kb agent tools                 the folder, its programs, which are allowed
#   ./kb agent tools allow <name>    let the agent run /opt/owner-tools/<name>
#   ./kb agent tools deny <name>     take that back

readonly KB_OWNER_TOOLS=/opt/owner-tools

# kb_agent_tools_allowed: the allowlisted patterns under /opt/owner-tools, one a line.
kb_agent_tools_allowed() {
  kb_compose exec -T agent katabrain-openclaw approvals get --json 2>/dev/null |
    grep -oE "\"pattern\": *\"$KB_OWNER_TOOLS/[^\"]+\"" | sed -E 's/.*"([^"]+)"$/\1/' || true
}

kb_agent_tools() {
  local sub="${1:-list}" name="${2:-}" dir
  kb_brain_prepare
  kb_agent_enabled || die "this brain has no agent"
  dir="$(kb_agent_tools_dir)"
  case "$sub" in
    list)
      [[ $# -le 1 ]] || die "usage: ./kb agent tools [list | allow <name> | deny <name>]"
      kb_agent_require_running
      step "The agent's tools, from $dir (read-only at $KB_OWNER_TOOLS)"
      local allowed f any=0
      allowed="$(kb_agent_tools_allowed)"
      for f in "$dir"/*; do
        [[ -f "$f" ]] || continue
        any=1
        if grep -qxF "$KB_OWNER_TOOLS/${f##*/}" <<<"$allowed"; then say "  ${f##*/}  allowed"
        elif [[ -x "$f" ]]; then say "  ${f##*/}  not allowed (./kb agent tools allow ${f##*/})"
        else say "  ${f##*/}  not executable (chmod +x it to allow it)"; fi
      done
      (( any )) || say "  none yet: put a program in $dir, chmod +x it, then ./kb agent tools allow <name>"
      ;;
    allow|deny)
      [[ $# -eq 2 && "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "usage: ./kb agent tools $sub <name>"
      kb_agent_require_running
      if [[ "$sub" == allow ]]; then
        [[ -f "$dir/$name" ]] || die "no program $name in $dir"
        [[ -x "$dir/$name" ]] || die "$dir/$name is not executable: chmod +x it first"
        kb_compose exec -T agent test -x "$KB_OWNER_TOOLS/$name" ||
          die "the agent does not see $KB_OWNER_TOOLS/$name; ./kb up mounts the folder"
        kb_compose exec -T agent katabrain-openclaw approvals allowlist add --agent main "$KB_OWNER_TOOLS/$name" >/dev/null ||
          die "OpenClaw did not add $KB_OWNER_TOOLS/$name to the allowlist"
        ok "the agent may run $KB_OWNER_TOOLS/$name without asking"
        say "  It must call it by that full path, alone: a pipe, redirect or env prefix asks again."
      else
        kb_compose exec -T agent katabrain-openclaw approvals allowlist remove --agent main "$KB_OWNER_TOOLS/$name" >/dev/null ||
          die "OpenClaw did not remove $KB_OWNER_TOOLS/$name from the allowlist"
        ok "$KB_OWNER_TOOLS/$name asks for an approval again"
      fi
      ;;
    *) die "usage: ./kb agent tools [list | allow <name> | deny <name>]" ;;
  esac
}

kb_agent_token() {
  [[ $# -eq 0 ]] || die "usage: ./kb agent token"
  kb_load_settings
  kb_require_secret_store
  kb_agent_enabled || die "this brain has no agent"
  secret_get gateway-token || die "the gateway-token secret is missing"
  printf '\n'
}

kb_agent_password() {
  [[ $# -eq 0 ]] || die "usage: ./kb agent password"
  kb_load_settings
  kb_require_secret_store
  kb_agent_enabled || die "this brain has no agent"
  secret_get setup-password || die "the setup-password secret is missing"
  printf '\n'
}

# kb open agent: the dashboard, with its password on the clipboard when there
# is one.
kb_open_agent() {
  kb_brain_prepare
  kb_require_secret_store
  kb_agent_require_running
  local url copied=0
  url="$(kb_agent_url)"
  if [[ "$(uname -s)" == Darwin ]] && command -v pbcopy >/dev/null; then
    secret_get setup-password | pbcopy && copied=1
  elif [[ -n "${WAYLAND_DISPLAY:-}" ]] && command -v wl-copy >/dev/null; then
    secret_get setup-password | wl-copy && copied=1
  elif [[ -n "${DISPLAY:-}" ]] && command -v xclip >/dev/null; then
    secret_get setup-password | xclip -selection clipboard && copied=1
  fi
  step "The agent's dashboard: $url"
  if (( copied )); then
    say "  Its password is on your clipboard; paste it into the login form."
  else
    say "  Log in with the password ./kb agent password prints."
  fi
  if [[ "$(uname -s)" == Darwin ]]; then
    open "$url"
  elif [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]] && command -v xdg-open >/dev/null; then
    xdg-open "$url" >/dev/null 2>&1
  else
    say "  No browser here: from your own machine, run"
    say "    ssh -L $KATABRAIN_AGENT_PORT:localhost:$KATABRAIN_AGENT_PORT <this host>"
  fi
  next "./kb status"
}

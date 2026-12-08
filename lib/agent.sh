# shellcheck shell=bash
#
# kb agent: the Telegram agent (OpenClaw) beside the brain.
#
# `kb up` brings it up in three steps, each skipped once done:
#   1. register the agent's own OAuth client with the brain;
#   2. start the agent container, which onboards OpenClaw on its first boot
#      (katabrain-agent-onboard: the model key, the bot token, the gateway
#      token, all from Compose secrets) and applies the cautious exec policy
#      on every boot;
#   3. finish: the thin client, the memory contract, the exec allowlist, the
#      first push of its workspace (katabrain-agent-finish, inside the
#      container).
# `kb agent pair` then lets your Telegram account talk to it.

readonly KB_AGENT_CLIENT_NAME="telegram-agent"

kb_agent_enabled() { [[ "${KATABRAIN_AGENT:-}" == yes ]]; }

kb_cmd_agent() {
  local sub="${1:-}"
  shift || true
  case "$sub" in
    pair) kb_agent_pair "$@" ;;
    finish) kb_brain_prepare; kb_require_secret_store; kb_agent_require_running; kb_agent_finish ;;
    token) kb_agent_token "$@" ;;
    review) kb_agent_review "$@" ;;
    tools) kb_agent_tools "$@" ;;
    keys) kb_agent_keys "$@" ;;
    google) kb_agent_google "$@" ;;
    phone) kb_agent_phone "$@" ;;
    talk) kb_agent_talk "$@" ;;
    reset) kb_agent_reset "$@" ;;
    *) die "usage: ./kb agent pair | finish | review | tools | keys | google | phone | talk | token | reset" ;;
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

  kb_agent_replace_legacy

  step "Starting the agent"
  kb_agent_volume_exists || say "  Its first start sets OpenClaw up (about a minute)."
  kb_settle_health "$(kb_agent_container)"
  if ! kb_compose_secrets up --detach --wait --wait-timeout 600 agent; then
    warn "the agent did not become healthy; its last log lines:"
    kb_compose logs --tail 40 agent >&2 || true
    die "see the lines above; ./kb compose logs agent shows everything"
  fi
  ok "agent healthy on $(kb_agent_url)"

  kb_agent_finish
  if kb_phone_on; then
    # Docker may have given the agent's network another address since, and an
    # earlier release served the phone from a port of its own.
    if kb_phone_trust_proxy; then kb_agent_settle; fi
    kb_phone_serve || warn "Tailscale Serve does not reach the agent; ./kb agent phone on"
  fi
}

kb_agent_volume_exists() { "$KB_DOCKER" volume inspect "${KB_INSTANCE}_agent-data" >/dev/null 2>&1; }

# An agent volume from before v0.3.0 holds AlphaClaw's state, which this
# release does not run.
kb_agent_legacy_volume() {
  kb_agent_volume_exists || return 1
  "$KB_DOCKER" run --rm --network none --user 0 --entrypoint sh \
    --label com.docker.compose.project= --label com.docker.compose.service= \
    -v "${KB_INSTANCE}_agent-data:/data:ro" "$KB_GBRAIN_IMAGE" \
    -c 'test -d /data/.alphaclaw || test -f /data/.env' >/dev/null 2>&1
}

# The update to v0.3.0 replaces it (KB_REPLACE_LEGACY_AGENT, set by kb update,
# after the backup it takes first); anywhere else kb stops and says how.
kb_agent_replace_legacy() {
  kb_agent_legacy_volume || return 0
  [[ "${KB_REPLACE_LEGACY_AGENT:-}" == 1 ]] ||
    die "this agent still runs on AlphaClaw, which KataBrain no longer uses; ./kb agent reset starts it afresh on OpenClaw (a backup is taken first; your brain is untouched)"
  step "Replacing the AlphaClaw agent with a fresh OpenClaw one"
  say "  Its conversations, automations, pairings and Google sign-in stay in the backup taken before the update."
  kb_agent_import_legacy_keys
  kb_agent_remove_data
}

# The provider and tool keys AlphaClaw kept in its volume (/data/.env) become
# the agent's own keys, in the secret store; the ones kb provides itself, and
# AlphaClaw's own, are left behind. Values travel through a pipe, never a
# command line, and are never printed.
readonly KB_LEGACY_SKIPPED_KEYS=" GITHUB_TOKEN TELEGRAM_BOT_TOKEN DISCORD_BOT_TOKEN SLACK_BOT_TOKEN SLACK_APP_TOKEN SETUP_PASSWORD WEBHOOK_TOKEN "
kb_agent_import_legacy_keys() {
  local line name value imported=""
  while IFS= read -r line || [[ -n "$line" ]]; do
    name="${line%%=*}" value="${line#*=}"
    value="${value%$'\r'}" value="${value#\"}" value="${value%\"}"
    [[ "$line" == *=* ]] && kb_agent_key_valid "$name" && [[ "$KB_LEGACY_SKIPPED_KEYS" != *" $name "* ]] || continue
    secret_shape "$(kb_agent_key_secret "$name")" "$value" || continue
    secret_set "$(kb_agent_key_secret "$name")" "$value"
    [[ " ${KATABRAIN_AGENT_KEYS:-} " == *" $name "* ]] || KATABRAIN_AGENT_KEYS="${KATABRAIN_AGENT_KEYS:+$KATABRAIN_AGENT_KEYS }$name"
    imported+=" $name"
  done < <("$KB_DOCKER" run --rm --network none --user 0 --entrypoint sh \
    --label com.docker.compose.project= --label com.docker.compose.service= \
    -v "${KB_INSTANCE}_agent-data:/data:ro" "$KB_GBRAIN_IMAGE" -c 'cat /data/.env 2>/dev/null' 2>/dev/null)
  unset value
  kb_write_settings
  for name in setup-password webhook-token; do store_delete "$KB_KEYCHAIN_SERVICE" "$name" || true; done
  if [[ -n "$imported" ]]; then
    ok "kept the agent's keys in $(kb_secret_store_name):$imported (./kb agent keys)"
  fi
}

# Removes the agent's container and volume, and what kb recorded about them.
kb_agent_remove_data() {
  kb_compose rm --stop --force agent >/dev/null 2>&1 || true
  if kb_agent_volume_exists; then
    "$KB_DOCKER" volume rm "${KB_INSTANCE}_agent-data" >/dev/null ||
      die "could not remove the volume ${KB_INSTANCE}_agent-data; stop what uses it (docker ps -a) and rerun"
  fi
  KATABRAIN_TELEGRAM_CHAT_ID="" KATABRAIN_GOOGLE_ACCOUNT=""
  kb_write_settings
  ok "the agent's volume is removed"
}

# kb agent reset [--yes]: the agent afresh, after a backup. The brain, the
# agent's brain credential and its repository's history stay.
kb_agent_reset() {
  local yes=0
  case "${1:-}" in
    "") ;;
    --yes) yes=1 ;;
    *) die "usage: ./kb agent reset [--yes]" ;;
  esac
  kb_brain_prepare
  kb_require_secret_store
  kb_agent_enabled || die "this brain has no agent"
  step "Starting the agent afresh"
  say "  This removes the agent's volume: its conversations, automations, plugins, Telegram and"
  say "  phone pairings, and its Google sign-in. Your brain stays, and so does the agent's history"
  say "  in $KATABRAIN_AGENT_REPO: its first sync builds on it."
  if (( ! yes )) && ! confirm "Take a backup, then start the agent afresh"; then
    die "nothing changed"
  fi
  kb_self backup || die "the backup failed, so nothing was removed"
  if kb_agent_legacy_volume; then kb_agent_import_legacy_keys; fi
  kb_agent_remove_data
  kb_self up || die "the fresh agent did not start; ./kb compose logs agent"
  next "./kb agent pair"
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

kb_agent_restart() {
  kb_compose restart agent >/dev/null 2>&1 || die "could not restart the agent"
  kb_wait_healthy "$(kb_agent_container)" 300 || die "the agent did not come back; ./kb compose logs agent"
}

# Commits what OpenClaw rewrote while booting, and moves the governing-file
# baseline past kb's own changes (never past unreviewed ones).
kb_agent_settle() {
  local out
  out="$(kb_compose exec -T agent katabrain-agent-finish --settle 2>&1)" ||
    { printf '%s\n' "$out" | sed 's/^/  /' >&2; die "could not settle the agent's workspace"; }
  printf '%s\n' "$out" | sed 's/^\[agent-finish\] /  /'
}

# 3. Inside the container; a restart applies a changed session bootstrap.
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
    # </dev/null: exec forwards stdin, and would take the answers meant for
    # the questions below.
    requests="$(kb_compose exec -T agent katabrain-agent-pair list </dev/null 2>/dev/null || true)"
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

# ./kb openclaw <args>: the OpenClaw CLI in the agent, against its state on
# /data and with the gateway's token (katabrain-openclaw).
kb_cmd_openclaw() {
  (( $# )) || die "usage: ./kb openclaw <command> (e.g. ./kb openclaw status, ./kb openclaw plugins list)"
  kb_brain_prepare
  kb_agent_require_running
  kb_exec_in agent -- katabrain-openclaw "$@"
}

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

# ./kb agent token: the gateway's token, the dashboard's "Gateway secret" when
# its one-time link has expired (./kb agent token | pbcopy).

# kb open agent: the dashboard (OpenClaw's Control UI), through the one-time
# link `openclaw dashboard` makes: it signs this browser in without the token
# leaving the agent, and pairs it, since it connects from this machine.
kb_open_agent() {
  kb_brain_prepare
  kb_require_secret_store
  kb_agent_require_running
  local base url
  base="$(kb_agent_url)"
  url="$(kb_compose exec -T agent katabrain-openclaw dashboard --no-open --json 2>/dev/null |
    sed -n 's/.*"browserUrl"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
  if [[ "$url" =~ ^http://(127\.0\.0\.1|localhost):$KB_GATEWAY_CONTAINER_PORT(/.*)?$ ]]; then
    # The gateway names its own address inside the container; this machine
    # reaches it on the published port.
    url="$base${BASH_REMATCH[2]}"
    url="${url//127.0.0.1:$KB_GATEWAY_CONTAINER_PORT/localhost:$KATABRAIN_AGENT_PORT}"
    url="${url//127.0.0.1%3A$KB_GATEWAY_CONTAINER_PORT/localhost%3A$KATABRAIN_AGENT_PORT}"
    url="${url//localhost:$KB_GATEWAY_CONTAINER_PORT/localhost:$KATABRAIN_AGENT_PORT}"
    url="${url//localhost%3A$KB_GATEWAY_CONTAINER_PORT/localhost%3A$KATABRAIN_AGENT_PORT}"
    step "The agent's dashboard: $base"
    say "  A one-time sign-in link opens it (valid ten minutes); if it has expired, paste"
    say "  the token ./kb agent token prints as the Gateway secret."
  else
    url="$base"
    step "The agent's dashboard: $base"
    say "  Sign in with the token ./kb agent token prints, as the Gateway secret."
  fi
  if ! kb_open_url "$url"; then
    say "  No browser here: from your own machine, run"
    say "    ssh -L $KATABRAIN_AGENT_PORT:localhost:$KATABRAIN_AGENT_PORT <this host>"
    say "  then open http://localhost:$KATABRAIN_AGENT_PORT and sign in with the token."
  fi
  next "./kb status"
}

# --- The agent's own keys ----------------------------------------------------------
#
# Keys the agent uses beyond its model key: OPENAI_API_KEY (voice notes, its
# own memory search, Talk), a search or market-data API key a skill or plugin
# names. Each is kept in the secret store (OPENAI_API_KEY as
# agent-key-openai-api-key); the agent gets
# them together as one Compose secret, exported into the gateway's
# environment, never written to its volume.
#
#   ./kb agent keys                 the names set (never the values)
#   ./kb agent keys set <NAME>      add or replace one (asked for, hidden)
#   ./kb agent keys remove <NAME>

# Names kb already provides, or that would change how the agent runs.
readonly KB_AGENT_KEY_RESERVED=" ANTHROPIC_API_KEY OPENCLAW_GATEWAY_TOKEN GOG_KEYRING_PASSWORD GBRAIN_REMOTE_CLIENT_SECRET "

kb_agent_key_valid() {
  [[ "$1" =~ ^[A-Z][A-Z0-9_]*(_KEY|_TOKEN|_SECRET|_PASSWORD)$ && "$KB_AGENT_KEY_RESERVED" != *" $1 "* ]]
}

kb_agent_keys() {
  local sub="${1:-list}" name="${2:-}" value k list
  kb_load_settings
  kb_require_secret_store
  kb_agent_enabled || die "this brain has no agent"
  case "$sub" in
    list)
      [[ $# -le 1 ]] || die "usage: ./kb agent keys [list | set <NAME> | remove <NAME>]"
      step "The agent's own keys, in $(kb_secret_store_name)"
      if [[ -z "${KATABRAIN_AGENT_KEYS:-}" ]]; then
        say "  none yet; for voice notes, memory search and Talk: ./kb agent keys set OPENAI_API_KEY"
      fi
      for k in ${KATABRAIN_AGENT_KEYS:-}; do
        if secret_has "$(kb_agent_key_secret "$k")"; then ok "$k"; else warn "$k is listed but missing from the store: ./kb agent keys set $k"; fi
      done
      ;;
    set)
      [[ $# -eq 2 ]] && kb_agent_key_valid "$name" ||
        die "usage: ./kb agent keys set <NAME>, a name ending in _KEY, _TOKEN, _SECRET or _PASSWORD (not $(echo $KB_AGENT_KEY_RESERVED | sed 's/ /, /g'))"
      while :; do
        value="$(ask_secret "$name")" || die "nothing changed"
        secret_shape "$(kb_agent_key_secret "$name")" "$value" && break
        warn "expected one line of 8 to 4096 printable characters, without spaces"
      done
      secret_set "$(kb_agent_key_secret "$name")" "$value"
      unset value
      [[ " ${KATABRAIN_AGENT_KEYS:-} " == *" $name "* ]] || KATABRAIN_AGENT_KEYS="${KATABRAIN_AGENT_KEYS:+$KATABRAIN_AGENT_KEYS }$name"
      kb_write_settings
      ok "$name stored in $(kb_secret_store_name)"
      kb_agent_keys_apply
      ;;
    remove)
      [[ $# -eq 2 && "$name" =~ ^[A-Z][A-Z0-9_]*$ ]] || die "usage: ./kb agent keys remove <NAME>"
      [[ " ${KATABRAIN_AGENT_KEYS:-} " == *" $name "* ]] || die "the agent has no key $name"
      list=""
      for k in $KATABRAIN_AGENT_KEYS; do [[ "$k" == "$name" ]] || list="${list:+$list }$k"; done
      KATABRAIN_AGENT_KEYS="$list"
      kb_write_settings
      store_delete "$KB_KEYCHAIN_SERVICE" "$(kb_agent_key_secret "$name")" || true
      ok "$name removed"
      kb_agent_keys_apply
      ;;
    *) die "usage: ./kb agent keys [list | set <NAME> | remove <NAME>]" ;;
  esac
}

# A running agent is recreated with the new set; the finish step then follows
# an OpenAI key (voice notes, memory search).
kb_agent_keys_apply() {
  kb_brain_prepare
  [[ "$("$KB_DOCKER" inspect -f '{{.State.Running}}' "$(kb_agent_container)" 2>/dev/null)" == true ]] || {
    next "./kb up  gives the agent its keys"
    return 0
  }
  say "  restarting the agent with its keys"
  kb_compose_secrets up --detach --wait --wait-timeout 600 --no-deps agent >/dev/null 2>&1 ||
    die "the agent did not come back; ./kb compose logs agent"
  kb_agent_finish
}

# --- Google Workspace ---------------------------------------------------------------
#
# OpenClaw's gog skill drives Gmail, Calendar and Drive through gog, in the
# image. Its sign-in is stored on the agent's volume (/data/.config/gogcli),
# encrypted with the gog-keyring-password secret.
#
#   ./kb agent google                         status
#   ./kb agent google client <client.json>    your Google Cloud OAuth client
#                                              (a Desktop app client's JSON)
#   ./kb agent google add <you@example.com> [--services gmail,calendar,drive]
#                                              sign an account in; the redirect
#                                              is pasted here, never in a chat
#   ./kb agent google remove <you@example.com>

readonly KB_GOOGLE_SERVICES_DEFAULT="gmail,calendar,drive"
# Reading mail and calendars without an approval; anything else asks.
readonly KB_GOG_READONLY_ARGS='^(?:(?:-j|-p|--json|--plain|--results-only|--no-input|--color=\S+|--account=\S+|--client=\S+|--select=\S+|-a \S+|--account \S+) )*(?:(?:gmail|mail|email) (?:search|find|query|ls|list|get|info|show|url)|calendar (?:calendars|events|list|ls|event|get|info|show|freebusy|colors|conflicts|search|find|query|time))(?: |$)'

kb_agent_gog() { kb_compose exec -T agent katabrain-gog "$@"; }

# kb_agent_allow_args <program> <argPattern>: an exec allowlist entry for that
# program with those arguments only (a regex on the argument string), once.
# OpenClaw's CLI adds path-only entries; this one goes through the approvals
# file, which the gateway takes back whole.
kb_agent_allow_args() {
  local current updated
  current="$(kb_agent_oc_json approvals get --json)"
  [[ -n "$current" ]] || return 1
  updated="$(printf '%s' "$current" | kb_jq -c --arg p "$1" --arg a "$2" '
    (.file // .) as $f
    | if any(($f.agents.main.allowlist // [])[]; .pattern == $p and .argPattern == $a) then empty
      else $f | .agents.main.allowlist = ((.agents.main.allowlist // []) + [{pattern: $p, argPattern: $a}]) end')" ||
    return 1
  [[ -n "$updated" ]] || return 0
  printf '%s' "$updated" | kb_compose exec -T agent katabrain-openclaw approvals set --stdin >/dev/null 2>&1
}

kb_agent_google() {
  local sub="${1:-status}" arg="${2:-}" services="$KB_GOOGLE_SERVICES_DEFAULT"
  kb_brain_prepare
  kb_require_secret_store
  kb_agent_require_running
  case "$sub" in
    status)
      [[ $# -le 1 ]] || die "usage: ./kb agent google [status | client <file> | add <email> | remove <email>]"
      step "The agent's Google sign-in"
      kb_agent_gog auth list --check 2>&1 | sed 's/^/  /' || true
      [[ -z "${KATABRAIN_GOOGLE_ACCOUNT:-}" ]] || say "  default account: $KATABRAIN_GOOGLE_ACCOUNT"
      ;;
    client)
      [[ $# -eq 2 && -f "$arg" ]] || die "usage: ./kb agent google client <client_secret.json> (Google Cloud → APIs & Services → Credentials → OAuth client, Desktop app)"
      grep -q '"client_id"' "$arg" || die "$arg is not an OAuth client file (no client_id)"
      kb_compose exec -T agent katabrain-gog --client < "$arg" >/dev/null ||
        die "gog did not take the OAuth client"
      ok "gog uses your OAuth client"
      next "./kb agent google add <you@example.com>"
      ;;
    add)
      [[ "$arg" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[a-z]{2,}$ ]] || die "usage: ./kb agent google add <email> [--services gmail,calendar,drive]"
      if [[ "${3:-}" == --services ]]; then
        [[ "${4:-}" =~ ^[a-z]+(,[a-z]+)*$ ]] || die "--services takes a comma-separated list, e.g. gmail,calendar"
        services="$4"
      fi
      kb_agent_google_add "$arg" "$services"
      ;;
    remove)
      [[ $# -eq 2 ]] || die "usage: ./kb agent google remove <email>"
      kb_agent_gog auth remove "$arg" --force >/dev/null || die "gog could not remove $arg"
      if [[ "${KATABRAIN_GOOGLE_ACCOUNT:-}" == "$arg" ]]; then
        KATABRAIN_GOOGLE_ACCOUNT=""
        kb_write_settings
        kb_compose_secrets up --detach --wait --wait-timeout 600 --no-deps agent >/dev/null 2>&1 || true
      fi
      ok "$arg is signed out of the agent"
      ;;
    *) die "usage: ./kb agent google [status | client <file> | add <email> | remove <email>]" ;;
  esac
}

kb_agent_google_add() {
  local email="$1" services="$2" out auth_url redirect
  step "Signing $email in for the agent ($services)"
  out="$(kb_agent_gog auth add "$email" --services "$services" --remote --step 1 2>&1)" ||
    die "gog could not start the sign-in: $(tail -3 <<<"$out")"
  auth_url="$(grep -oE 'https://accounts\.google\.com/[^[:space:]"]+' <<<"$out" | head -n 1)"
  [[ -n "$auth_url" ]] || die "gog printed no sign-in link: $(tail -3 <<<"$out")"
  say "  1. Open this link in a browser signed in to $email, and allow access:"
  say ""
  say "     $auth_url"
  say ""
  say "  2. Google then sends the browser to a localhost address that does not load. That is"
  say "     expected: copy the whole address from the browser's address bar."
  redirect="$(ask_secret "  The address the browser ended on (http://localhost...)")" || die "sign-in cancelled"
  [[ "$redirect" =~ ^http://(localhost|127\.0\.0\.1)(:[0-9]+)?/ ]] || die "that is not the localhost address Google redirected to"
  out="$(printf '%s' "$redirect" | kb_compose exec -T agent katabrain-gog --finish "$email" "$services" 2>&1)" ||
    die "gog could not finish the sign-in: $(tail -3 <<<"$out")"
  unset redirect
  ok "$email signed in"
  if [[ -z "${KATABRAIN_GOOGLE_ACCOUNT:-}" ]]; then
    KATABRAIN_GOOGLE_ACCOUNT="$email"
    kb_write_settings
  fi
  # Reading mail and calendars needs no approval; sending, deleting or changing
  # anything still asks in Telegram.
  kb_agent_allow_args /usr/local/bin/gog "$KB_GOG_READONLY_ARGS" ||
    warn "could not allow read-only gog commands; each will ask for an approval"
  say "  restarting the agent so it uses $KATABRAIN_GOOGLE_ACCOUNT by default"
  kb_compose_secrets up --detach --wait --wait-timeout 600 --no-deps agent >/dev/null 2>&1 ||
    die "the agent did not come back; ./kb compose logs agent"
  kb_agent_settle
  next "in Telegram, ask your agent what is in your inbox today."
}

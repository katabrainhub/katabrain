# shellcheck shell=bash
#
# Secrets: where they are kept (the OS keychain), which ones a brain needs, how
# each is checked, and how they reach Compose.
#
# A secret never goes on a command line, where any process could read it: it
# is handed to the store on stdin, to curl as a header file on stdin, and to
# Compose in the environment of that one `docker compose` process.

# --- Store ----------------------------------------------------------------------
#
# Three stores, chosen once by `kb setup` and recorded in the settings
# (KATABRAIN_KEYSTORE):
#
#   keychain   macOS: the login keychain, through /usr/bin/security.
#   libsecret  Linux with a desktop keyring (GNOME Keyring, KWallet), through
#              secret-tool.
#   file       Linux without one (a server, a VM over SSH): one file per
#              secret, readable only by you, like an SSH key.
#
# KATABRAIN_SECURITY_BIN and KATABRAIN_SECRET_TOOL_BIN point the tests at stubs.

KB_SECURITY_BIN="${KATABRAIN_SECURITY_BIN:-/usr/bin/security}"
KB_SECRET_TOOL_BIN="${KATABRAIN_SECRET_TOOL_BIN:-secret-tool}"
KB_SECRET_FILE_DIR="$KB_CONFIG_DIR/secrets"
KB_KEYCHAIN_SERVICE="com.katabrain.$KB_INSTANCE"
KB_CLIENT_KEYCHAIN_SERVICE="com.katabrain.$KB_INSTANCE.clients"
KB_SECRET_STORE=""

# A keyring is usable only if a probe item survives a round trip: secret-tool
# is often installed where no keyring daemon runs (SSH sessions, servers).
kb_libsecret_works() {
  command -v "$KB_SECRET_TOOL_BIN" >/dev/null 2>&1 || return 1
  local probe="probe-$$-$RANDOM" ok=1
  printf '%s' "$probe" | "$KB_SECRET_TOOL_BIN" store --label="KataBrain probe" \
    service com.katabrain.probe account probe >/dev/null 2>&1 || return 1
  [[ "$("$KB_SECRET_TOOL_BIN" lookup service com.katabrain.probe account probe 2>/dev/null)" == "$probe" ]] && ok=0
  "$KB_SECRET_TOOL_BIN" clear service com.katabrain.probe account probe >/dev/null 2>&1 || true
  return "$ok"
}

kb_detect_secret_store() {
  if [[ "$(uname -s)" == Darwin ]]; then
    printf 'keychain'
  elif kb_libsecret_works; then
    printf 'libsecret'
  else
    printf 'file'
  fi
}

kb_secret_store_name() {
  case "$KB_SECRET_STORE" in
    keychain) printf 'your login keychain' ;;
    libsecret) printf 'your desktop keyring' ;;
    file) printf 'files only you can read, in %s' "$KB_SECRET_FILE_DIR" ;;
  esac
}

kb_require_secret_store() {
  KB_SECRET_STORE="${KATABRAIN_KEYSTORE:-}"
  [[ -n "$KB_SECRET_STORE" ]] || KB_SECRET_STORE="$(kb_detect_secret_store)"
  case "$KB_SECRET_STORE" in
    keychain) [[ -x "$KB_SECURITY_BIN" ]] || die "cannot run $KB_SECURITY_BIN" ;;
    libsecret)
      command -v "$KB_SECRET_TOOL_BIN" >/dev/null 2>&1 ||
        die "secret-tool is missing; install libsecret-tools (Debian, Ubuntu) or libsecret (Fedora)"
      ;;
    file) ;;
    *) die "KATABRAIN_KEYSTORE must be keychain, libsecret or file" ;;
  esac
  export KATABRAIN_KEYSTORE="$KB_SECRET_STORE"
}

kb_secret_file() { printf '%s/%s/%s' "$KB_SECRET_FILE_DIR" "$1" "$2"; }

# The service and account name reach `security -i` inside a command line, and
# the file store's paths, so they may only be the names kb itself makes: the
# instance's services, and the catalog's and the clients' lowercase names.
kb_store_names() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9.-]{0,95}$ && "$2" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] ||
    die "refusing a secret store name that kb would not make: ${2:0:40}"
}

# store_get <service> <account>: prints the value; fails if there is none.
store_get() {
  kb_store_names "$1" "$2"
  case "$KB_SECRET_STORE" in
    keychain) "$KB_SECURITY_BIN" find-generic-password -s "$1" -a "$2" -w 2>/dev/null ;;
    libsecret) "$KB_SECRET_TOOL_BIN" lookup service "$1" account "$2" 2>/dev/null ;;
    file) local f; f="$(kb_secret_file "$1" "$2")"; [[ -f "$f" ]] && cat "$f" ;;
  esac
}

store_has() {
  kb_store_names "$1" "$2"
  case "$KB_SECRET_STORE" in
    keychain) "$KB_SECURITY_BIN" find-generic-password -s "$1" -a "$2" >/dev/null 2>&1 ;;
    *) [[ -n "$(store_get "$1" "$2")" ]] ;;
  esac
}

# store_set <service> <account> <label> <value>
#
# printf is a shell builtin, so in every store the value is in no process's
# arguments: `security -i` and secret-tool read it from stdin. Values are
# restricted to characters that need no quoting inside `security -i`; every
# secret kb stores fits.
store_set() {
  local service="$1" account="$2" label="$3" value="$4"
  kb_store_names "$service" "$account"
  [[ "$label" =~ ^[A-Za-z0-9\ ().-]+$ ]] || die "refusing a secret label with unexpected characters"
  [[ "$value" =~ ^[A-Za-z0-9._~+/=:-]+$ ]] || die "refusing to store a $account with unexpected characters"
  case "$KB_SECRET_STORE" in
    keychain)
      printf 'add-generic-password -U -s "%s" -a "%s" -l "%s" -w "%s"\n' \
        "$service" "$account" "$label" "$value" | "$KB_SECURITY_BIN" -i >/dev/null 2>&1 || true
      ;;
    libsecret)
      printf '%s' "$value" | "$KB_SECRET_TOOL_BIN" store --label="$label" \
        service "$service" account "$account" >/dev/null 2>&1 || true
      ;;
    file)
      local f tmp
      f="$(kb_secret_file "$service" "$account")"
      (
        umask 077
        mkdir -p "$(dirname "$f")"
        chmod 0700 "$KB_SECRET_FILE_DIR" "$(dirname "$f")"
        tmp="$(mktemp "$(dirname "$f")/.tmp.XXXXXX")"
        printf '%s' "$value" > "$tmp"
        mv "$tmp" "$f"
      )
      ;;
  esac
  # `security -i` exits 0 even when the command inside it fails, so every
  # store is verified by reading the value back.
  [[ "$(store_get "$service" "$account")" == "$value" ]] ||
    die "could not store $account in $(kb_secret_store_name); unlock it and try again"
}

store_delete() {
  kb_store_names "$1" "$2"
  case "$KB_SECRET_STORE" in
    keychain) "$KB_SECURITY_BIN" delete-generic-password -s "$1" -a "$2" >/dev/null 2>&1 ;;
    libsecret) "$KB_SECRET_TOOL_BIN" clear service "$1" account "$2" >/dev/null 2>&1 ;;
    file) rm -f "$(kb_secret_file "$1" "$2")" ;;
  esac
}

# --- Catalog ----------------------------------------------------------------------
#
# name | how it is obtained | the Compose variable it fills (- for none) |
# what it is | the part that needs it (brain, agent)
#
# The database URL is not stored: it is built from the Postgres password, so
# the two can never disagree. The agent reads every credential it has from a
# Compose secret, so none of them is written to its volume: the model key
# (the brain's Anthropic key), the bot token and workspace token (files
# OpenClaw and the sync read), gog's keyring password, and its own keys
# (./kb agent keys: agent-key-<NAME> entries, sent together as one secret).

readonly KB_SECRETS=(
  "openai-api-key|ask|KATABRAIN_SECRET_OPENAI_API_KEY|OpenAI API key (embeddings)|brain"
  "anthropic-api-key|ask|KATABRAIN_SECRET_ANTHROPIC_API_KEY|Anthropic API key (the dream cycle, query expansion and the agent)|brain"
  "github-pat|ask|KATABRAIN_SECRET_GITHUB_PAT|GitHub token for the knowledge repository|brain"
  "admin-token|generate|KATABRAIN_SECRET_ADMIN_TOKEN|the brain's admin token (/admin and client registration)|brain"
  "postgres-password|generate|KATABRAIN_SECRET_POSTGRES_PASSWORD|the database password|brain"
  "telegram-bot-token|ask|KATABRAIN_SECRET_TELEGRAM_BOT_TOKEN|Telegram bot token (from @BotFather)|agent"
  "agent-github-pat|ask|KATABRAIN_SECRET_AGENT_GITHUB_PAT|GitHub token for the agent's workspace repository|agent"
  "gateway-token|generate|KATABRAIN_SECRET_GATEWAY_TOKEN|the agent gateway's token (its dashboard's secret)|agent"
  "gog-keyring-password|generate|KATABRAIN_SECRET_GOG_KEYRING_PASSWORD|the password of the agent's Google sign-in store|agent"
  "agent-client-secret|register|KATABRAIN_SECRET_AGENT_CLIENT_SECRET|the agent's own brain credential|agent"
  "backup-passphrase|backup|-|the recovery passphrase of your backups|brain"
  "tunnel-token|ask|KATABRAIN_SECRET_TUNNEL_TOKEN|Cloudflare Tunnel token (Zero Trust → Networks → Tunnels → your tunnel)|tunnel"
)

# The secrets this instance uses: the brain's, plus the agent's when it has
# one, plus the tunnel's while remote access is set up.
kb_secret_in_use() {
  case "$(secret_field "$1" 5)" in
    brain) return 0 ;;
    agent) [[ "${KATABRAIN_AGENT:-}" == yes ]] ;;
    tunnel) [[ -n "${KATABRAIN_TUNNEL_HOSTNAME:-}" ]] ;;
    *) return 1 ;;
  esac
}

secret_field() { # secret_field <name> <1-5>
  local entry
  for entry in "${KB_SECRETS[@]}"; do
    if [[ "${entry%%|*}" == "$1" ]]; then
      printf '%s' "$entry" | cut -d'|' -f"$2"
      return 0
    fi
  done
  return 1
}

secret_names() {
  local entry
  for entry in "${KB_SECRETS[@]}"; do printf '%s\n' "${entry%%|*}"; done
}

secret_get() { store_get "$KB_KEYCHAIN_SERVICE" "$1"; }
# The store's name for the agent key NAME (./kb agent keys): store names are
# lower case, so OPENAI_API_KEY is agent-key-openai-api-key.
kb_agent_key_secret() { printf 'agent-key-%s' "$(printf '%s' "$1" | tr 'A-Z_' 'a-z-')"; }
secret_has() { store_has "$KB_KEYCHAIN_SERVICE" "$1"; }
secret_set() { store_set "$KB_KEYCHAIN_SERVICE" "$1" "KataBrain ($KB_INSTANCE) $1" "$2"; }

secret_generate() {
  case "$1" in
    # Gbrain wants 32+ of [A-Za-z0-9_-]; hex also needs no escaping inside
    # the database URL.
    admin-token|gateway-token) openssl rand -hex 32 ;;
    postgres-password|gog-keyring-password|backup-passphrase) openssl rand -hex 24 ;;
    *) return 1 ;;
  esac
}

# secret_shape <name> <value>: a format check that needs no network.
secret_shape() {
  case "$1" in
    openai-api-key) [[ "$2" =~ ^sk-[A-Za-z0-9_-]{20,}$ ]] ;;
    anthropic-api-key) [[ "$2" =~ ^sk-ant-[A-Za-z0-9_-]{20,}$ ]] ;;
    github-pat|agent-github-pat) [[ "$2" =~ ^(github_pat_[A-Za-z0-9_]{20,}|ghp_[A-Za-z0-9]{20,})$ ]] ;;
    telegram-bot-token) [[ "$2" =~ ^[0-9]{5,}:[A-Za-z0-9_-]{30,}$ ]] ;;
    admin-token|gateway-token) [[ "$2" =~ ^[A-Za-z0-9_-]{32,}$ ]] ;;
    postgres-password|gog-keyring-password|backup-passphrase) [[ "$2" =~ ^[0-9a-f]{32,}$ ]] ;;
    agent-client-secret) [[ "$2" =~ ^[A-Za-z0-9_.~-]{16,}$ ]] ;;
    # The agent's own keys (./kb agent keys): any printable value on one line.
    # (The length apart: a bound over 255 is beyond some regex engines, macOS's.)
    agent-key-*) [[ "$1" =~ ^agent-key-[a-z][a-z0-9-]*$ && "$2" =~ ^[[:graph:]]+$ ]] && (( ${#2} >= 8 && ${#2} <= 4096 )) ;;
    tunnel-token) [[ "$2" =~ ^eyJ[A-Za-z0-9+/=_-]{40,}$ ]] ;;
    *) return 1 ;;
  esac
}

# --- Online checks ----------------------------------------------------------------
#
# Each returns 0 when the provider accepts the key, 1 when it rejects it, and 2
# when it could not tell (offline, rate limited); the caller decides. Headers go
# to curl through a pipe (-H @-): never on its command line, never in a file.

KB_CURL_BIN="${KATABRAIN_CURL_BIN:-curl}"
KB_LAST_STATUS="" KB_LAST_BODY="" KB_CHECK_PROBLEM=""

# http_get <url>, header lines on stdin: sets KB_LAST_STATUS and KB_LAST_BODY.
# Feed it with `< <(printf ...)`; a pipe into it would run it in a subshell.
http_get() {
  local body
  body="$(mktemp)"
  KB_LAST_STATUS="$("$KB_CURL_BIN" -sS -o "$body" -w '%{http_code}' --max-time 20 -H @- "$1" 2>/dev/null)" ||
    KB_LAST_STATUS=000
  KB_LAST_BODY="$(cat "$body")"
  rm -f "$body"
}

classify_status() {
  case "$1" in
    200) return 0 ;;
    401|403) KB_CHECK_PROBLEM="the provider rejected it"; return 1 ;;
    000) KB_CHECK_PROBLEM="no answer; are you offline?"; return 2 ;;
    *) KB_CHECK_PROBLEM="the provider answered $1"; return 2 ;;
  esac
}

# The model the brain embeds with, as images/gbrain/entrypoint.sh sets it up.
readonly KB_EMBEDDING_MODEL=text-embedding-3-large KB_EMBEDDING_DIMENSIONS=1536

# http_post <url> <json file>, the headers on stdin: sets KB_LAST_STATUS and
# KB_LAST_BODY like http_get.
http_post() {
  local body
  body="$(mktemp)"
  KB_LAST_STATUS="$("$KB_CURL_BIN" -sS -o "$body" -w '%{http_code}' --max-time 30 -H @- \
    -H 'Content-Type: application/json' --data-binary @"$2" "$1" 2>/dev/null)" || KB_LAST_STATUS=000
  KB_LAST_BODY="$(cat "$body")"
  rm -f "$body"
}

# A key can be valid and still unable to embed: an OpenAI project limits which
# models its keys may use, and the brain would then fail on every page. So the
# check embeds one word with the brain's model (a fraction of a cent).
check_openai_key() {
  http_get https://api.openai.com/v1/models < <(printf 'Authorization: Bearer %s\n' "$1")
  classify_status "$KB_LAST_STATUS" || return
  local request
  request="$(mktemp)"
  printf '{"model":"%s","input":"katabrain","dimensions":%s}' "$KB_EMBEDDING_MODEL" "$KB_EMBEDDING_DIMENSIONS" > "$request"
  http_post https://api.openai.com/v1/embeddings "$request" < <(printf 'Authorization: Bearer %s\n' "$1")
  rm -f "$request"
  case "$KB_LAST_STATUS" in
    200) return 0 ;;
    401|403|404)
      KB_CHECK_PROBLEM="this key cannot use $KB_EMBEDDING_MODEL, the model the brain embeds with; in OpenAI, allow it for the key's project (Settings → Project → Limits)"
      return 1
      ;;
    429)
      if [[ "$KB_LAST_BODY" == *insufficient_quota* ]]; then
        KB_CHECK_PROBLEM="the key's OpenAI account has no credit left (Settings → Billing)"
        return 1
      fi
      KB_CHECK_PROBLEM="OpenAI is rate-limiting this key right now"
      return 2
      ;;
    *) classify_status "$KB_LAST_STATUS" ;;
  esac
}

# A key can list models and still be refused: an organization with no credit
# left gets a billing error on every request, and the agent and the dream
# cycle stop. So the check also sends a one-token request to the smallest
# model (a fraction of a cent).
readonly KB_ANTHROPIC_PROBE_MODEL=claude-haiku-5-5
check_anthropic_key() {
  http_get https://api.anthropic.com/v1/models \
    < <(printf 'x-api-key: %s\nanthropic-version: 2023-06-01\n' "$1")
  classify_status "$KB_LAST_STATUS" || return
  local request
  request="$(mktemp)"
  printf '{"model":"%s","max_tokens":1,"messages":[{"role":"user","content":"ok"}]}' "$KB_ANTHROPIC_PROBE_MODEL" > "$request"
  http_post https://api.anthropic.com/v1/messages "$request" \
    < <(printf 'x-api-key: %s\nanthropic-version: 2023-06-01\n' "$1")
  rm -f "$request"
  case "$KB_LAST_STATUS" in
    200) return 0 ;;
    400)
      if [[ "$KB_LAST_BODY" == *"credit balance"* ]]; then
        KB_CHECK_PROBLEM="the key's Anthropic organization has no credit left (Console → Plans & Billing)"
        return 1
      fi
      KB_CHECK_PROBLEM="Anthropic refused a one-token test request (400)"
      return 2
      ;;
    401|403) KB_CHECK_PROBLEM="the provider rejected it"; return 1 ;;
    429) KB_CHECK_PROBLEM="Anthropic is rate-limiting this key right now"; return 2 ;;
    *) classify_status "$KB_LAST_STATUS" ;;
  esac
}

github_headers() {
  printf 'Authorization: Bearer %s\nAccept: application/vnd.github+json\nX-GitHub-Api-Version: 2022-11-28\n' "$1"
}

# check_github_pat <token> <owner/repo> <branch>: the repository and branch must
# be visible to the token, and the token's owner must be able to push. Whether
# a fine-grained token itself may push is proven later, by Gbrain's own push
# probe when ./kb up enables Git durability.
check_github_pat() {
  local token="$1" repo="$2" branch="$3"
  http_get "https://api.github.com/repos/$repo" < <(github_headers "$token")
  case "$KB_LAST_STATUS" in
    200) ;;
    401) KB_CHECK_PROBLEM="GitHub rejected the token"; return 1 ;;
    403|404) KB_CHECK_PROBLEM="the token cannot see $repo (check the name, and that the token is granted this repository)"; return 1 ;;
    *) classify_status "$KB_LAST_STATUS"; return $? ;;
  esac
  if ! grep -Eq '"push"[[:space:]]*:[[:space:]]*true' <<<"$KB_LAST_BODY"; then
    KB_CHECK_PROBLEM="your GitHub account cannot push to $repo"
    return 1
  fi
  http_get "https://api.github.com/repos/$repo/branches/$branch" < <(github_headers "$token")
  case "$KB_LAST_STATUS" in
    200) return 0 ;;
    404) KB_CHECK_PROBLEM="$repo has no branch $branch; an empty repository needs a first commit (create it with a README)"; return 1 ;;
    *) classify_status "$KB_LAST_STATUS"; return $? ;;
  esac
}

# check_telegram_token <token>: getMe answers with the bot's username, kept in
# KB_TELEGRAM_BOT. The token is part of the URL, so the URL reaches curl as
# its config on stdin (-K -), never on its command line.
KB_TELEGRAM_BOT=""
# A Cloudflare Tunnel token is base64 JSON naming the account (a), the tunnel
# (t) and its secret (s). Decoded locally; nothing is sent anywhere.
check_tunnel_token() {
  local json
  json="$(printf '%s' "$1" | openssl base64 -d -A 2>/dev/null)" || json=""
  if [[ "$json" == *'"a"'* && "$json" =~ \"t\"[[:space:]]*:[[:space:]]*\"[0-9a-f-]{36}\" && "$json" == *'"s"'* ]]; then
    return 0
  fi
  KB_CHECK_PROBLEM="not a tunnel token; copy it from the tunnel's install command (the long string after --token)"
  return 1
}

check_telegram_token() {
  local body code
  body="$(mktemp)"
  code="$(printf 'url = "https://api.telegram.org/bot%s/getMe"\n' "$1" |
    "$KB_CURL_BIN" -sS -o "$body" -w '%{http_code}' --max-time 20 -K - 2>/dev/null)" || code=000
  KB_LAST_BODY="$(cat "$body")"
  rm -f "$body"
  case "$code" in
    200) ;;
    401|404) KB_CHECK_PROBLEM="Telegram does not know this token"; return 1 ;;
    *) classify_status "$code"; return $? ;;
  esac
  KB_TELEGRAM_BOT="$(sed -n 's/.*"username"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9_]*\)".*/\1/p' <<<"$KB_LAST_BODY")"
  [[ -n "$KB_TELEGRAM_BOT" ]] || { KB_CHECK_PROBLEM="Telegram answered without a bot username"; return 2; }
}

# check_agent_repo <token> <owner/repo>: the token must see the agent's
# workspace repository and push to it. A new agent starts in an EMPTY one (so
# it cannot be the wrong one by mistake); once the agent is set up (its brain
# client registered), the repository holds its history, and a new token for
# it (./kb secrets rotate agent-github-pat) is checked for access only.
check_agent_repo() {
  local token="$1" repo="$2"
  http_get "https://api.github.com/repos/$repo" < <(github_headers "$token")
  case "$KB_LAST_STATUS" in
    200) ;;
    401) KB_CHECK_PROBLEM="GitHub rejected the token"; return 1 ;;
    403|404) KB_CHECK_PROBLEM="the token cannot see $repo (create it first, empty, and grant the token access to it)"; return 1 ;;
    *) classify_status "$KB_LAST_STATUS"; return $? ;;
  esac
  if ! grep -Eq '"push"[[:space:]]*:[[:space:]]*true' <<<"$KB_LAST_BODY"; then
    KB_CHECK_PROBLEM="your GitHub account cannot push to $repo"
    return 1
  fi
  [[ -z "${KATABRAIN_AGENT_CLIENT_ID:-}" ]] || return 0
  http_get "https://api.github.com/repos/$repo/commits?per_page=1" < <(github_headers "$token")
  case "$KB_LAST_STATUS" in
    409) return 0 ;;
    200) KB_CHECK_PROBLEM="$repo already has commits; the agent's workspace needs an empty repository (no README)"; return 1 ;;
    *) classify_status "$KB_LAST_STATUS"; return $? ;;
  esac
}

# --- Compose ------------------------------------------------------------------------

# Exports every Compose secret variable. Call it only in the subshell that runs
# `docker compose`, so the values leave with that process.
kb_export_compose_secrets() {
  local name var value
  while IFS= read -r name; do
    var="$(secret_field "$name" 3)"
    [[ "$var" != - ]] && kb_secret_in_use "$name" || continue
    if ! value="$(secret_get "$name")"; then
      # kb up registers these itself, after the brain is up, before the
      # agent starts; until then no container needs them.
      [[ "$(secret_field "$name" 2)" == register ]] && continue
      die "the $name secret is missing; run: ./kb setup"
    fi
    export "$var=$value"
  done < <(secret_names)
  export KATABRAIN_SECRET_DATABASE_URL="postgresql://gbrain:${KATABRAIN_SECRET_POSTGRES_PASSWORD}@postgres:5432/gbrain?sslmode=disable"
  # The agent's own keys, one NAME=value line each, as one secret (possibly
  # empty: Compose wants the variable either way).
  local keys="" key
  if [[ "${KATABRAIN_AGENT:-}" == yes ]]; then
    for key in ${KATABRAIN_AGENT_KEYS:-}; do
      value="$(secret_get "$(kb_agent_key_secret "$key")")" || die "the agent key $key is missing; set it with ./kb agent keys set $key"
      keys+="$key=$value"$'\n'
    done
  fi
  export KATABRAIN_SECRET_AGENT_KEYS="$keys"
  # The digests in each service's io.katabrain.secrets label (compose.yaml), so
  # a rotated secret recreates the services that mount it. 48 bits of SHA-256
  # tell values apart and say nothing about them.
  for var in $(compgen -e | grep '^KATABRAIN_SECRET_'); do
    export "KATABRAIN_REV_${var#KATABRAIN_SECRET_}=$(printf '%s' "${!var}" | kb_sha256 | cut -c1-12)"
  done
}

# kb up makes the generated secrets a release adds, since an update never runs
# kb setup. Only those whose value nothing holds yet: the database password
# and the brain's admin token are bound to data, and are never made here.
readonly KB_SECRETS_MADE_ON_UP=(gateway-token gog-keyring-password)
kb_make_missing_secrets() {
  local name
  for name in "${KB_SECRETS_MADE_ON_UP[@]}"; do
    kb_secret_in_use "$name" && ! secret_has "$name" || continue
    secret_set "$name" "$(secret_generate "$name")"
    ok "generated $name, which this release adds"
  done
}

# --- kb secrets -----------------------------------------------------------------------

kb_cmd_secrets() {
  local sub="${1:-list}"
  kb_load_settings
  kb_require_secret_store
  case "$sub" in
    list)
      step "Secrets for instance $KB_INSTANCE, in $(kb_secret_store_name)"
      local name
      while IFS= read -r name; do
        kb_secret_in_use "$name" || continue
        if secret_has "$name"; then
          ok "$name  ${KB_DIM}$(secret_field "$name" 4)${KB_RESET}"
        elif [[ "$(secret_field "$name" 2)" == register ]]; then
          say "  - $name  ${KB_DIM}$(secret_field "$name" 4); ./kb up registers it${KB_RESET}"
        elif [[ "$(secret_field "$name" 2)" == backup ]]; then
          say "  - $name  ${KB_DIM}$(secret_field "$name" 4); the first ./kb backup creates it${KB_RESET}"
        else
          warn "$name is missing  ($(secret_field "$name" 4))"
        fi
      done < <(secret_names)
      next "./kb secrets rotate <name> replaces one; ./kb up applies the change."
      ;;
    rotate)
      local name="${2:-}"
      [[ -n "$name" ]] && secret_field "$name" 1 >/dev/null || die "usage: ./kb secrets rotate <$(secret_names | paste -sd'|' -)>"
      kb_rotate_secret "$name"
      ;;
    *) die "usage: ./kb secrets [list | rotate <name>]" ;;
  esac
}

kb_rotate_secret() {
  local name="$1" value
  case "$name" in
    postgres-password)
      die "the database password cannot be rotated: Postgres keeps the old one in its data volume"
      ;;
    admin-token|gateway-token)
      value="$(secret_generate "$name")"
      ;;
    gog-keyring-password)
      die "the agent's Google sign-in is stored with this password; it cannot be rotated from kb (./kb agent reset starts the agent afresh)"
      ;;
    agent-client-secret)
      die "the agent's brain credential cannot be rotated from kb: it is registered once, when the agent is first set up"
      ;;
    backup-passphrase)
      die "backups already written need the current passphrase, so it is not rotated; ./kb backup key prints it"
      ;;
    *)
      value="$(kb_prompt_secret "$name" required)"
      ;;
  esac
  secret_set "$name" "$value"
  ok "stored a new $name"
  next "./kb up  (recreates the services that use it)"
}

# kb_prompt_secret <name> <required|keep>: asks until the value passes its
# checks and prints it. With `keep`, an empty answer keeps the stored value.
kb_prompt_secret() {
  local name="$1" mode="$2" what value rc
  what="$(secret_field "$name" 4)"
  while :; do
    if [[ "$mode" == keep ]]; then
      value="$(ask_secret "$what (stored; press Enter to keep it, or paste a new one)")" || return 1
      if [[ -z "$value" ]]; then
        secret_get "$name"
        return 0
      fi
    else
      value="$(ask_secret "$what")" || return 1
    fi
    [[ -n "$value" ]] || { warn "a value is required"; continue; }
    secret_shape "$name" "$value" || { warn "that does not look like a valid $what"; continue; }
    rc=0
    case "$name" in
      openai-api-key) check_openai_key "$value" || rc=$? ;;
      anthropic-api-key) check_anthropic_key "$value" || rc=$? ;;
      github-pat)
        check_github_pat "$value" "$(kb_repo_slug "$KATABRAIN_KNOWLEDGE_REPO")" "$KATABRAIN_KNOWLEDGE_BRANCH" || rc=$?
        ;;
      agent-github-pat) check_agent_repo "$value" "$KATABRAIN_AGENT_REPO" || rc=$? ;;
      telegram-bot-token) check_telegram_token "$value" || rc=$? ;;
      tunnel-token) check_tunnel_token "$value" || rc=$? ;;
    esac
    case "$rc" in
      0) ok "$what accepted" >&2 ;;
      1) warn "not accepted: $KB_CHECK_PROBLEM"; continue ;;
      *) warn "could not verify it right now ($KB_CHECK_PROBLEM); keeping it unverified" ;;
    esac
    printf '%s' "$value"
    return 0
  done
}

# https://github.com/owner/repo.git -> owner/repo
kb_repo_slug() {
  local slug="${1#https://github.com/}"
  printf '%s' "${slug%.git}"
}

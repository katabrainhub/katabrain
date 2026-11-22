# shellcheck shell=bash
#
# Secrets: where they are kept (the OS keychain), which ones a brain needs, how
# each is checked, and how they reach Compose.
#
# A secret never goes on a command line, where any process could read it: it
# is handed to the keychain on stdin, to curl as a header file on stdin, and to
# Compose in the environment of that one `docker compose` process.

# --- Store ----------------------------------------------------------------------
#
# macOS: the login keychain, through /usr/bin/security. Linux (libsecret)
# arrives in milestone 3. KATABRAIN_SECURITY_BIN points the tests at a stub.

KB_SECURITY_BIN="${KATABRAIN_SECURITY_BIN:-/usr/bin/security}"
KB_KEYCHAIN_SERVICE="com.katabrain.$KB_INSTANCE"
KB_CLIENT_KEYCHAIN_SERVICE="com.katabrain.$KB_INSTANCE.clients"

kb_require_secret_store() {
  if [[ -z "${KATABRAIN_SECURITY_BIN:-}" && "$(uname -s)" != Darwin ]]; then
    die "kb keeps secrets in the macOS keychain; the Linux secret store arrives in milestone 3"
  fi
  [[ -x "$KB_SECURITY_BIN" ]] || die "cannot run $KB_SECURITY_BIN"
}

# store_get <service> <account>: prints the value; fails if there is none.
store_get() {
  "$KB_SECURITY_BIN" find-generic-password -s "$1" -a "$2" -w 2>/dev/null
}

store_has() {
  "$KB_SECURITY_BIN" find-generic-password -s "$1" -a "$2" >/dev/null 2>&1
}

# store_set <service> <account> <label> <value>
#
# `security -i` reads its command from stdin, and printf is a shell builtin, so
# the value is in no process's arguments. Values are restricted to characters
# that need no quoting there; every secret kb stores fits.
store_set() {
  local service="$1" account="$2" label="$3" value="$4"
  [[ "$value" =~ ^[A-Za-z0-9._~+/=-]+$ ]] || die "refusing to store a $account with unexpected characters"
  printf 'add-generic-password -U -s "%s" -a "%s" -l "%s" -w "%s"\n' \
    "$service" "$account" "$label" "$value" | "$KB_SECURITY_BIN" -i >/dev/null 2>&1 || true
  # `security -i` exits 0 even when the command inside it fails.
  [[ "$(store_get "$service" "$account")" == "$value" ]] ||
    die "the keychain did not store $account; unlock the login keychain and try again"
}

store_delete() {
  "$KB_SECURITY_BIN" delete-generic-password -s "$1" -a "$2" >/dev/null 2>&1
}

# --- Catalog ----------------------------------------------------------------------
#
# name | how it is obtained | the Compose variable it fills | what it is
# The database URL is not stored: it is built from the Postgres password, so
# the two can never disagree.

readonly KB_SECRETS=(
  "openai-api-key|ask|KATABRAIN_SECRET_OPENAI_API_KEY|OpenAI API key (embeddings)"
  "anthropic-api-key|ask|KATABRAIN_SECRET_ANTHROPIC_API_KEY|Anthropic API key (the dream cycle and query expansion)"
  "github-pat|ask|KATABRAIN_SECRET_GITHUB_PAT|GitHub token for the knowledge repository"
  "admin-token|generate|KATABRAIN_SECRET_ADMIN_TOKEN|the brain's admin token (/admin and client registration)"
  "postgres-password|generate|KATABRAIN_SECRET_POSTGRES_PASSWORD|the database password"
)

secret_field() { # secret_field <name> <1-4>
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
secret_has() { store_has "$KB_KEYCHAIN_SERVICE" "$1"; }
secret_set() { store_set "$KB_KEYCHAIN_SERVICE" "$1" "KataBrain ($KB_INSTANCE) $1" "$2"; }

secret_generate() {
  case "$1" in
    # Gbrain wants 32+ of [A-Za-z0-9_-]; hex also needs no escaping inside
    # the database URL.
    admin-token) openssl rand -hex 32 ;;
    postgres-password) openssl rand -hex 24 ;;
    *) return 1 ;;
  esac
}

# secret_shape <name> <value>: a format check that needs no network.
secret_shape() {
  case "$1" in
    openai-api-key) [[ "$2" =~ ^sk-[A-Za-z0-9_-]{20,}$ ]] ;;
    anthropic-api-key) [[ "$2" =~ ^sk-ant-[A-Za-z0-9_-]{20,}$ ]] ;;
    github-pat) [[ "$2" =~ ^(github_pat_[A-Za-z0-9_]{20,}|ghp_[A-Za-z0-9]{20,})$ ]] ;;
    admin-token) [[ "$2" =~ ^[A-Za-z0-9_-]{32,}$ ]] ;;
    postgres-password) [[ "$2" =~ ^[0-9a-f]{32,}$ ]] ;;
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

check_openai_key() {
  http_get https://api.openai.com/v1/models < <(printf 'Authorization: Bearer %s\n' "$1")
  classify_status "$KB_LAST_STATUS"
}

check_anthropic_key() {
  http_get https://api.anthropic.com/v1/models \
    < <(printf 'x-api-key: %s\nanthropic-version: 2023-06-01\n' "$1")
  classify_status "$KB_LAST_STATUS"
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

# --- Compose ------------------------------------------------------------------------

# Exports every Compose secret variable. Call it only in the subshell that runs
# `docker compose`, so the values leave with that process.
kb_export_compose_secrets() {
  local name var value
  while IFS= read -r name; do
    var="$(secret_field "$name" 3)"
    value="$(secret_get "$name")" || die "the $name secret is missing; run: ./kb setup --brain-only"
    export "$var=$value"
  done < <(secret_names)
  export KATABRAIN_SECRET_DATABASE_URL="postgresql://gbrain:${KATABRAIN_SECRET_POSTGRES_PASSWORD}@postgres:5432/gbrain?sslmode=disable"
}

# --- kb secrets -----------------------------------------------------------------------

kb_cmd_secrets() {
  local sub="${1:-list}"
  kb_require_secret_store
  case "$sub" in
    list)
      step "Secrets for instance $KB_INSTANCE (keychain service $KB_KEYCHAIN_SERVICE)"
      local name
      while IFS= read -r name; do
        if secret_has "$name"; then
          ok "$name  ${KB_DIM}$(secret_field "$name" 4)${KB_RESET}"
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
      die "the database password cannot be rotated yet: Postgres keeps the old one in its data volume (milestone 6)"
      ;;
    admin-token)
      value="$(secret_generate admin-token)"
      ;;
    *)
      kb_load_settings
      value="$(kb_prompt_secret "$name" required)"
      ;;
  esac
  secret_set "$name" "$value"
  ok "stored a new $name"
  next "./kb up  (recreates the brain with the new value)"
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

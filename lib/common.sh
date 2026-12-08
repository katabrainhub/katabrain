# shellcheck shell=bash
#
# Shared by every kb command: output, the instance and its paths, settings, and
# the pins. Written for the bash macOS ships (3.2): no associative arrays, no
# mapfile, and empty arrays expanded with ${a[@]+"${a[@]}"}.

# --- Output -------------------------------------------------------------------

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
  KB_BOLD=$'\033[1m' KB_DIM=$'\033[2m' KB_RED=$'\033[31m' KB_GREEN=$'\033[32m'
  KB_YELLOW=$'\033[33m' KB_RESET=$'\033[0m'
else
  KB_BOLD='' KB_DIM='' KB_RED='' KB_GREEN='' KB_YELLOW='' KB_RESET=''
fi

say() { printf '%s\n' "$*"; }
step() { printf '%s==>%s %s\n' "$KB_BOLD" "$KB_RESET" "$*"; }
ok() { printf '  %s✓%s %s\n' "$KB_GREEN" "$KB_RESET" "$*"; }
warn() { printf '  %s!%s %s\n' "$KB_YELLOW" "$KB_RESET" "$*" >&2; }
die() { printf '%serror:%s %s\n' "$KB_RED" "$KB_RESET" "$*" >&2; exit 1; }
# Every command ends by saying what to do next.
next() { [[ -n "${KB_NESTED:-}" ]] || printf '\n%sNext:%s %s\n' "$KB_BOLD" "$KB_RESET" "$*"; }

# kb_self <command...>: another kb command, run as its own process. A shell
# function called inside a condition runs with errexit off, so a step that
# must stop at its first failure (an update's backup, a restore) runs this
# way; its "Next:" line is left to the command that called it.
kb_self() { KB_NESTED=1 "$KB_ROOT/kb" "$@"; }

# kb_open_url <url>: opens it in this machine's browser; fails where there is
# none (a server, an SSH session). KATABRAIN_OPEN_BIN stands in for the opener
# (the tests').
kb_open_url() {
  if [[ -n "${KATABRAIN_OPEN_BIN:-}" ]]; then
    "$KATABRAIN_OPEN_BIN" "$1"
  elif [[ "$(uname -s)" == Darwin ]]; then
    open "$1"
  elif [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]] && command -v xdg-open >/dev/null; then
    xdg-open "$1" >/dev/null 2>&1
  else
    return 1
  fi
}

# Prompts read from stdin, so the same code serves a terminal and a test. At
# the end of input they fail rather than loop on an empty answer.
ask() {
  local prompt="$1" default="${2:-}" answer
  if [[ -n "$default" ]]; then
    printf '%s [%s]: ' "$prompt" "$default" >&2
  else
    printf '%s: ' "$prompt" >&2
  fi
  if ! IFS= read -r answer; then
    [[ -n "$answer" || -n "$default" ]] || { printf '\n' >&2; return 1; }
  fi
  printf '%s' "${answer:-$default}"
}

# Hidden input; nothing is echoed and nothing is printed back.
ask_secret() {
  local prompt="$1" answer
  printf '%s: ' "$prompt" >&2
  if ! IFS= read -r -s answer && [[ -z "$answer" ]]; then
    printf '\n' >&2
    return 1
  fi
  printf '\n' >&2
  printf '%s' "$answer"
}

confirm() {
  local answer
  answer="$(ask "$1 (y/N)")"
  [[ "$answer" == y || "$answer" == Y || "$answer" == yes ]]
}

# --- Instance and paths -------------------------------------------------------
#
# One instance is one brain: a Compose project, a config directory and a set of
# keychain items, all named after it. KATABRAIN_INSTANCE lets a second brain
# (a test one, say) run beside the first without touching it.

KB_INSTANCE="${KATABRAIN_INSTANCE:-katabrain}"
[[ "$KB_INSTANCE" =~ ^[a-z][a-z0-9-]{0,30}$ ]] ||
  die "KATABRAIN_INSTANCE must be lowercase letters, digits and hyphens, starting with a letter"

kb_default_config_dir() {
  if [[ "$(uname -s)" == Darwin ]]; then
    printf '%s' "$HOME/Library/Application Support/KataBrain/$KB_INSTANCE"
  else
    printf '%s' "${XDG_CONFIG_HOME:-$HOME/.config}/katabrain/$KB_INSTANCE"
  fi
}
KB_CONFIG_DIR="${KATABRAIN_CONFIG_DIR:-$(kb_default_config_dir)}"
KB_SETTINGS="$KB_CONFIG_DIR/settings.env"
KB_SOURCES="$KB_CONFIG_DIR/sources.json"

# --- Key=value files ----------------------------------------------------------
#
# Settings and pins are read as data, never sourced: only the named keys are
# accepted and nothing in a value is evaluated.

# kb_read_env_file <file> <key>...
kb_read_env_file() {
  local file="$1" line key value allowed k
  shift
  [[ -f "$file" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || die "$file: not a KEY=value line: $line"
    key="${line%%=*}" value="${line#*=}"
    allowed=0
    for k in "$@"; do [[ "$k" == "$key" ]] && allowed=1; done
    if (( ! allowed )); then
      # A setting an earlier release wrote and this one no longer uses.
      [[ " ${KB_RETIRED_SETTING_KEYS[*]} " == *" $key "* ]] && continue
      die "$file: unexpected key $key"
    fi
    printf -v "$key" '%s' "$value"
    export "${key?}"
  done < "$file"
}

readonly KB_SETTING_KEYS=(
  KATABRAIN_KEYSTORE KATABRAIN_PORT KATABRAIN_TZ
  KATABRAIN_GIT_AUTHOR_NAME KATABRAIN_GIT_AUTHOR_EMAIL
  KATABRAIN_KNOWLEDGE_REPO KATABRAIN_KNOWLEDGE_BRANCH
  KATABRAIN_AGENT KATABRAIN_AGENT_PORT KATABRAIN_AGENT_REPO KATABRAIN_AGENT_MODEL
  KATABRAIN_AGENT_CLIENT_ID KATABRAIN_TELEGRAM_BOT KATABRAIN_TELEGRAM_CHAT_ID
  KATABRAIN_BACKUP_DIR KATABRAIN_BACKUP_KEEP KATABRAIN_TUNNEL_HOSTNAME KATABRAIN_TUNNEL_VERIFIED
  KATABRAIN_AGENT_SPEND_ALERT KATABRAIN_AGENT_TOOLS_DIR KATABRAIN_PHONE_HOST
  KATABRAIN_AGENT_KEYS KATABRAIN_GOOGLE_ACCOUNT
)
# Read and dropped: the phone used a port of its own before the agent's
# gateway was published directly (v0.3.0).
readonly KB_RETIRED_SETTING_KEYS=(KATABRAIN_PHONE_PORT)

kb_load_settings() {
  kb_read_env_file "$KB_SETTINGS" "${KB_SETTING_KEYS[@]}" ||
    die "this brain is not set up yet; run: ./kb setup --brain-only"
  [[ "${KATABRAIN_PORT:-}" =~ ^[0-9]+$ ]] || die "$KB_SETTINGS: KATABRAIN_PORT must be a number"
  [[ -f "$KB_SOURCES" ]] || die "$KB_SOURCES is missing; run: ./kb setup --brain-only"
}

# The first setup takes KATABRAIN_PORT and the other settings from the
# environment when they are set there; afterwards the file is the authority.
kb_write_settings() {
  local tmp key
  tmp="$(mktemp "$KB_CONFIG_DIR/.settings.XXXXXX")"
  {
    printf '# KataBrain settings for instance %s. Not secret; secrets live in the OS keychain.\n' "$KB_INSTANCE"
    for key in "${KB_SETTING_KEYS[@]}"; do
      printf '%s=%s\n' "$key" "${!key:-}"
    done
  } > "$tmp"
  chmod 0600 "$tmp"
  mv "$tmp" "$KB_SETTINGS"
}

readonly KB_PIN_KEYS=(
  GBRAIN_VERSION GBRAIN_COMMIT BUN_VERSION BUN_DIGEST NODE_VERSION NODE_DIGEST
  OPENCLAW_VERSION GOG_VERSION GOG_SHA256_AMD64 GOG_SHA256_ARM64
  PGVECTOR_IMAGE CLOUDFLARED_IMAGE
)

kb_load_pins() {
  kb_read_env_file "$KB_ROOT/versions.env" "${KB_PIN_KEYS[@]}" || die "versions.env is missing"
  KB_GBRAIN_IMAGE="katabrain-local/gbrain:$GBRAIN_VERSION"
  KB_AGENT_IMAGE="katabrain-local/agent:openclaw$OPENCLAW_VERSION-gbrain$GBRAIN_VERSION"
}

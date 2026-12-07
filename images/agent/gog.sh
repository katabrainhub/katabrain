#!/usr/bin/env bash
#
# katabrain-gog: gog, the Google Workspace CLI, with the agent's sign-in store
# (/data/.config/gogcli, encrypted with the gog-keyring-password secret). kb
# signs an account in through it (./kb agent google); the agent runs gog
# itself, with the same store and password from the gateway's environment.
#
#   katabrain-gog <gog arguments...>
#   katabrain-gog --client                    the OAuth client's JSON on stdin
#   katabrain-gog --finish <email> <services> the browser's redirect on stdin
#
# What arrives on stdin never appears on a command line kb runs.

set -Eeuo pipefail

# Started as root (a docker compose exec), this runs as the agent user instead.
if [[ -r /usr/local/lib/katabrain/as-agent.sh ]]; then
  # shellcheck source=as-agent.sh
  source /usr/local/lib/katabrain/as-agent.sh
  katabrain_as_agent "$0" "$@"
fi

# shellcheck source=../shared/secrets.sh
source "${KATABRAIN_LIB_DIR:-/usr/local/lib/katabrain}/secrets.sh"
katabrain_load_secrets || exit 64

export HOME=/data GOG_CONFIG_DIR="${GOG_CONFIG_DIR:-/data/.config/gogcli}"
[[ -n "${GOG_KEYRING_PASSWORD:-}" ]] || { echo "[katabrain-gog] no GOG_KEYRING_PASSWORD secret" >&2; exit 64; }
mkdir -p "$GOG_CONFIG_DIR" && chmod 0700 "$GOG_CONFIG_DIR"

# No desktop keyring in a container: tokens go to gog's encrypted file store.
gog_file_keyring() { gog auth keyring file >/dev/null 2>&1 || true; }

case "${1:-}" in
  --client)
    tmp="$(mktemp)"
    trap 'rm -f "$tmp"' EXIT
    cat > "$tmp"
    gog_file_keyring
    gog auth credentials "$tmp"
    ;;
  --finish)
    email="${2:-}" services="${3:-}"
    [[ -n "$email" && -n "$services" ]] || { echo "usage: katabrain-gog --finish <email> <services>" >&2; exit 64; }
    IFS= read -r redirect || [[ -n "${redirect:-}" ]]
    gog_file_keyring
    gog auth add "$email" --services "$services" --remote --step 2 --auth-url "$redirect"
    ;;
  *)
    gog_file_keyring
    exec gog "$@"
    ;;
esac

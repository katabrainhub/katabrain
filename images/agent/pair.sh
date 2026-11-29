#!/usr/bin/env bash
#
# katabrain-agent-pair: the Telegram side of `kb agent pair`.
#
#     katabrain-agent-pair list              one pending request per line:
#                                            <code> TAB <sender id> TAB <who>
#     katabrain-agent-pair approve <code> <sender id>
#                                            allow that sender to talk to the agent,
#                                            and name them the channel's exec approver
#
# OpenClaw's Telegram channel answers an unknown sender with a pairing code and
# ignores them until the code is approved; kb shows who asked before approving.

set -Eeuo pipefail

# Started as root (a docker compose exec), this runs as the agent user instead.
if [[ -r /usr/local/lib/katabrain/as-agent.sh ]]; then
  # shellcheck source=as-agent.sh
  source /usr/local/lib/katabrain/as-agent.sh
  katabrain_as_agent "$0" "$@"
fi

readonly OPENCLAW_DIR="/data/.openclaw"

# Pairing goes through the running gateway, which wants its token: a Compose
# secret, absent from a `docker compose exec` shell until loaded.
# shellcheck source=../shared/secrets.sh
source "${KATABRAIN_LIB_DIR:-/usr/local/lib/katabrain}/secrets.sh"
katabrain_load_secrets || exit 64

openclaw_live() {
  env ALPHACLAW_ROOT_DIR=/data HOME=/data OPENCLAW_HOME=/data \
    OPENCLAW_CONFIG_PATH="$OPENCLAW_DIR/openclaw.json" OPENCLAW_STATE_DIR="$OPENCLAW_DIR" \
    XDG_CONFIG_HOME="$OPENCLAW_DIR" NODE_COMPILE_CACHE=/data/cache/openclaw-compile-cache \
    OPENCLAW_NO_RESPAWN=1 openclaw "$@"
}

case "${1:-}" in
  list)
    openclaw_live pairing list telegram --json 2>/dev/null | node -e '
      let raw = "";
      process.stdin.on("data", (d) => (raw += d));
      process.stdin.on("end", () => {
        let data;
        try { data = JSON.parse(raw || "[]"); } catch { process.exit(1); }
        const list = Array.isArray(data) ? data : data.requests || data.pending || [];
        for (const r of list) {
          const meta = r.meta || r.sender || {};
          const id = r.id ?? r.senderId ?? r.userId ?? r.from ?? meta.id ?? "";
          const name = [meta.firstName || meta.first_name, meta.lastName || meta.last_name]
            .filter(Boolean).join(" ") || meta.name || r.name || "";
          const user = meta.username || r.username;
          const who = [name, user ? "@" + user : ""].filter(Boolean).join(" ") || "unknown sender";
          const clean = (s) => String(s).replace(/[\t\n\r]/g, " ");
          if (r.code) console.log([clean(r.code), clean(id), clean(who)].join("\t"));
        }
      });'
    ;;
  approve)
    code="${2:-}" sender="${3:-}"
    [[ "$code" =~ ^[A-Za-z0-9_-]{3,64}$ && "$sender" =~ ^-?[0-9]{1,20}$ ]] ||
      { echo "usage: katabrain-agent-pair approve <code> <sender id>" >&2; exit 64; }
    openclaw_live pairing approve telegram "$code"
    # The paired owner is the one who may approve, from Telegram, a command
    # outside the allowlist; without a named approver such requests just fail.
    openclaw_live config set channels.telegram.execApprovals \
      "{\"enabled\":true,\"approvers\":[\"$sender\"]}" --strict-json >/dev/null
    ;;
  *)
    echo "usage: katabrain-agent-pair list | approve <code> <sender id>" >&2
    exit 64
    ;;
esac

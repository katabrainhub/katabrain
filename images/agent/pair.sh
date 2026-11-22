#!/usr/bin/env bash
#
# katabrain-agent-pair: the Telegram side of `kb agent pair`.
#
#     katabrain-agent-pair list              one pending request per line:
#                                            <code> TAB <sender id> TAB <who>
#     katabrain-agent-pair approve <code>    allow that sender to talk to the agent
#
# OpenClaw's Telegram channel answers an unknown sender with a pairing code and
# ignores them until the code is approved; kb shows who asked before approving.

set -Eeuo pipefail

readonly OPENCLAW_DIR="/data/.openclaw"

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
    code="${2:-}"
    [[ "$code" =~ ^[A-Za-z0-9_-]{3,64}$ ]] || { echo "usage: katabrain-agent-pair approve <code>" >&2; exit 64; }
    openclaw_live pairing approve telegram "$code"
    ;;
  *)
    echo "usage: katabrain-agent-pair list | approve <code>" >&2
    exit 64
    ;;
esac

#!/usr/bin/env bash
#
# katabrain-agent-spend: what the agent's model calls cost, from the usage
# OpenClaw records with every reply (the transcript events in each agent's
# SQLite database, OpenClaw 2026.10). One line, in US dollars, days in the
# container's time zone:
#
#   today <usd> yesterday <usd>
#
# Nothing is printed when no database or table is there (another OpenClaw
# release keeps them elsewhere); kb then shows no spend. Exit 0 either way.

set -Eeuo pipefail

# Started as root (a docker compose exec), this runs as the agent user instead.
if [[ -r /usr/local/lib/katabrain/as-agent.sh ]]; then
  # shellcheck source=as-agent.sh
  source /usr/local/lib/katabrain/as-agent.sh
  katabrain_as_agent "$0" "$@"
fi

node -e '
  const fs = require("fs");
  let DatabaseSync;
  try { ({ DatabaseSync } = require("node:sqlite")); } catch { process.exit(0); }
  const root = "/data/.openclaw/agents";
  const dbs = (fs.existsSync(root) ? fs.readdirSync(root) : [])
    .map((a) => `${root}/${a}/agent/openclaw-agent.sqlite`).filter((p) => fs.existsSync(p));
  if (dbs.length === 0) process.exit(0);
  const today = new Date(); today.setHours(0, 0, 0, 0);
  const yesterday = new Date(today); yesterday.setDate(today.getDate() - 1);
  const sum = { today: 0, yesterday: 0 };
  let read = false;
  for (const path of dbs) {
    let db;
    try {
      db = new DatabaseSync(path, { readOnly: true });
      const rows = db.prepare("select created_at, event_json from transcript_events where created_at >= ? and event_json like ?")
        .iterate(yesterday.getTime(), "%\"cost\"%");
      read = true;
      for (const r of rows) {
        let m;
        try { m = JSON.parse(r.event_json).message; } catch { continue; }
        const usd = m && m.role === "assistant" && m.usage && m.usage.cost && Number(m.usage.cost.total);
        if (!usd) continue;
        sum[Number(r.created_at) >= today.getTime() ? "today" : "yesterday"] += usd;
      }
    } catch { /* not this release'"'"'s schema */ } finally { if (db) db.close(); }
  }
  if (read) console.log(`today ${sum.today.toFixed(2)} yesterday ${sum.yesterday.toFixed(2)}`);
' 2>/dev/null || true

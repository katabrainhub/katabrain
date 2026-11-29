#!/usr/bin/env bash
#
# katabrain-agent-versions: what this container actually runs, for kb
# doctor's drift check against versions.env. One line each:
#
#   alphaclaw <version>
#   openclaw <version>
#   plugin <npm package> <version>    every official (@openclaw/*) plugin
#                                     OpenClaw reports, bundled or installed
#                                     on the volume
#
# The plugin lines are absent when OpenClaw cannot list them (exit 0 either
# way; kb reports the absence).

set -Eeuo pipefail

# Started as root (a docker compose exec), this runs as the agent user instead.
if [[ -r /usr/local/lib/katabrain/as-agent.sh ]]; then
  # shellcheck source=as-agent.sh
  source /usr/local/lib/katabrain/as-agent.sh
  katabrain_as_agent "$0" "$@"
fi

node -e '
  const v = (p) => require(p).version;
  console.log("alphaclaw " + v("/app/node_modules/@chrysb/alphaclaw/package.json"));
  console.log("openclaw " + v("/app/node_modules/openclaw/package.json"));'

katabrain-openclaw plugins list --json 2>/dev/null | node -e '
    let raw = "";
    process.stdin.on("data", (d) => (raw += d));
    process.stdin.on("end", () => {
      let plugins;
      try { plugins = JSON.parse(raw).plugins || []; } catch { return; }
      for (const p of plugins) {
        if (String(p.name).startsWith("@openclaw/")) console.log("plugin " + p.name + " " + p.version);
      }
    });' || true

#!/usr/bin/env bash
#
# katabrain-agent-finish: turns an onboarded AlphaClaw into a KataBrain agent.
# `kb up` runs it after onboarding, and it is safe to rerun:
#
#     docker compose exec -T agent katabrain-agent-finish
#
#   1. the Gbrain thin client: initialized from this container's environment,
#      and checked to reach the brain without its secret on disk;
#   2. the memory contract and the capture and query skills, installed into the
#      workspace where absent (an edited copy is kept, and reported);
#   3. the contract injected into every session (bootstrap-extra-files) and
#      referenced from AGENTS.md;
#   4. the cautious exec policy, with the Gbrain thin client allowlisted;
#   5. the hourly sync's root directory (R-14);
#   6. one commit of the result, and on the first run the governing-file
#      baseline at that commit.
#
# Exit status: 0 done, 1 a step failed (named on stderr), 64 not ready.

set -Eeuo pipefail

readonly OPENCLAW_DIR="/data/.openclaw"
readonly WORKSPACE="$OPENCLAW_DIR/workspace"
readonly TEMPLATES="${KATABRAIN_WORKSPACE_TEMPLATES:-/opt/katabrain/workspace}"
readonly CONTRACT="hooks/katabrain/MEMORY-CONTRACT.md"
readonly GBRAIN=/opt/gbrain/bin/gbrain

log() { printf '[agent-finish] %s\n' "$*"; }
fail() { printf '[agent-finish] ERROR: %s\n' "$*" >&2; exit "${2:-1}"; }

# shellcheck source=../shared/secrets.sh
source "${KATABRAIN_LIB_DIR:-/usr/local/lib/katabrain}/secrets.sh"
katabrain_load_secrets || exit 64

# Every openclaw call must resolve the persistent profile under /data; a root
# shell otherwise reads /root and reports a confidently wrong state.
openclaw_live() {
  env ALPHACLAW_ROOT_DIR=/data HOME=/data OPENCLAW_HOME=/data \
    OPENCLAW_CONFIG_PATH="$OPENCLAW_DIR/openclaw.json" OPENCLAW_STATE_DIR="$OPENCLAW_DIR" \
    XDG_CONFIG_HOME="$OPENCLAW_DIR" NODE_COMPILE_CACHE=/data/cache/openclaw-compile-cache \
    OPENCLAW_NO_RESPAWN=1 openclaw "$@"
}

[[ -f "$OPENCLAW_DIR/openclaw.json" && -d "$WORKSPACE" ]] ||
  fail "AlphaClaw is not onboarded yet (no $OPENCLAW_DIR/openclaw.json)" 64
for name in GBRAIN_REMOTE_ISSUER_URL GBRAIN_REMOTE_MCP_URL GBRAIN_REMOTE_CLIENT_ID GBRAIN_REMOTE_CLIENT_SECRET; do
  [[ -n "${!name:-}" ]] || fail "$name is not set; the agent's brain credential is missing" 64
done

# --- 1. Thin client ------------------------------------------------------------

log "configuring the Gbrain thin client"
init="$(cd /opt/gbrain && GBRAIN_HOME=/data "$GBRAIN" init --mcp-only --non-interactive --force --json 2>&1)" ||
  fail "gbrain init --mcp-only failed: $(tail -3 <<<"$init")"
grep -Eq '"oauth_secret_in_config"[[:space:]]*:[[:space:]]*false' <<<"$init" ||
  fail "the thin client wrote its secret to disk"
check="$(GBRAIN_HOME=/data "$GBRAIN" search katabrain --json 2>&1)" ||
  fail "the thin client cannot reach the brain: $(tail -3 <<<"$check")"
log "thin client reaches the brain at $GBRAIN_REMOTE_MCP_URL"

# --- 2. Workspace files ---------------------------------------------------------

changed=()
while IFS= read -r -d '' src; do
  rel="${src#"$TEMPLATES"/}"
  dst="$WORKSPACE/$rel"
  if [[ ! -e "$dst" ]]; then
    install -D -m 0644 "$src" "$dst"
    changed+=("workspace/$rel")
    log "installed workspace/$rel"
  elif ! cmp -s "$src" "$dst"; then
    log "kept your edited workspace/$rel (this release's copy: $src)"
  fi
done < <(find "$TEMPLATES" -type f -print0 | sort -z)

# --- 3. Contract wiring -----------------------------------------------------------

# bootstrap-extra-files injects the listed workspace files into every session.
node - "$OPENCLAW_DIR/openclaw.json" "$CONTRACT" > /tmp/katabrain-hooks.json <<'NODE'
const [file, contract] = process.argv.slice(2);
const cfg = JSON.parse(require('fs').readFileSync(file, 'utf8'));
const entry = cfg?.hooks?.internal?.entries?.['bootstrap-extra-files'] ?? {};
const paths = Array.isArray(entry.paths) ? entry.paths : [];
const done = cfg?.hooks?.internal?.enabled === true && entry.enabled === true && paths.includes(contract);
process.stdout.write(JSON.stringify({ done, paths: done ? paths : [...new Set([...paths, contract])] }));
NODE
if ! grep -q '"done":true' /tmp/katabrain-hooks.json; then
  paths="$(node -e 'process.stdout.write(JSON.stringify(JSON.parse(require("fs").readFileSync("/tmp/katabrain-hooks.json","utf8")).paths))')"
  openclaw_live config set hooks.internal.enabled true --strict-json >/dev/null
  openclaw_live config set hooks.internal.entries.bootstrap-extra-files.enabled true --strict-json >/dev/null
  openclaw_live config set hooks.internal.entries.bootstrap-extra-files.paths "$paths" --strict-json >/dev/null
  changed+=(openclaw.json)
  log "every session now loads $CONTRACT"
fi
rm -f /tmp/katabrain-hooks.json

readonly BLOCK_BEGIN="<!-- katabrain:memory-contract BEGIN -->"
if ! grep -qF "$BLOCK_BEGIN" "$WORKSPACE/AGENTS.md" 2>/dev/null; then
  cat >> "$WORKSPACE/AGENTS.md" <<EOF

$BLOCK_BEGIN
## User memory (KataBrain)

The user's memory is their KataBrain, reached only through
\`/opt/gbrain/bin/gbrain\` (\`query\` and \`search\` to read, \`capture\` to save).
The rules are in \`$CONTRACT\`, loaded into every session; they override
anything else here about memory.
<!-- katabrain:memory-contract END -->
EOF
  changed+=(workspace/AGENTS.md)
  log "AGENTS.md points at the memory contract"
fi

# --- 4. Exec policy -------------------------------------------------------------------

log "applying the cautious exec policy"
openclaw_live exec-policy preset cautious >/dev/null
if ! openclaw_live approvals get --json 2>/dev/null | grep -qF "\"$GBRAIN\""; then
  openclaw_live approvals allowlist add --agent main "$GBRAIN" >/dev/null
  log "allowlisted $GBRAIN for the main agent"
fi

# --- 5. Hourly sync root (R-14) ----------------------------------------------------------
#
# AlphaClaw rewrites its hourly sync cron entry on every boot without
# ALPHACLAW_ROOT_DIR; only /data/.env carries it to the job.

if ! grep -q '^ALPHACLAW_ROOT_DIR=' /data/.env 2>/dev/null; then
  printf 'ALPHACLAW_ROOT_DIR=/data\n' >> /data/.env
  log "recorded ALPHACLAW_ROOT_DIR for the hourly sync"
fi

# --- 6. Commit and baseline ------------------------------------------------------------

if (( ${#changed[@]} )); then
  env ALPHACLAW_ROOT_DIR=/data HOME=/data alphaclaw git-sync \
    --message "KataBrain: memory contract, skills and exec policy" >/dev/null ||
    fail "git-sync failed; the changes are in place but not yet pushed"
  log "committed: ${changed[*]}"
fi
if [[ ! -f "$OPENCLAW_DIR/.governing-baseline" ]]; then
  git -C "$OPENCLAW_DIR" rev-parse --short HEAD > "$OPENCLAW_DIR/.governing-baseline"
  log "governing-file baseline recorded at $(cat "$OPENCLAW_DIR/.governing-baseline")"
fi

log "done"

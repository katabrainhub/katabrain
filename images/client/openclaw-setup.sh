#!/usr/bin/env bash
#
# katabrain-openclaw-setup [workspace]: connects an existing OpenClaw to a
# KataBrain brain, from inside its container, once the GBRAIN_* environment
# is set (integrations/openclaw/README.md). Safe to rerun:
#
#   1. the thin-client profile in $GBRAIN_HOME (the secret stays in the
#      environment, never on disk);
#   2. the memory contract and the capture and query skills, copied into the
#      workspace where absent (an edited copy is kept, and reported);
#   3. the contract loaded into every session (bootstrap-extra-files), and a
#      pointer to it in AGENTS.md;
#   4. /opt/katabrain/bin/gbrain on the main agent's exec allowlist.
#
# It runs the `openclaw` on PATH with this shell's environment: run it the way
# you run openclaw in this container (for AlphaClaw, with HOME=/data and the
# OPENCLAW_* variables pointing at /data/.openclaw). The workspace is the
# argument, else $OPENCLAW_WORKSPACE, else ~/.openclaw/workspace.

set -Eeuo pipefail

readonly KATABRAIN_DIR="${KATABRAIN_DIR:-/opt/katabrain}"
readonly GBRAIN="$KATABRAIN_DIR/bin/gbrain"

# The client secret may come as a Compose secret file instead of the
# environment, so an existing entrypoint needs no change.
secret_file="${KATABRAIN_SECRETS_DIR:-/run/secrets}/GBRAIN_REMOTE_CLIENT_SECRET"
if [[ -z "${GBRAIN_REMOTE_CLIENT_SECRET:-}" && -r "$secret_file" ]]; then
  GBRAIN_REMOTE_CLIENT_SECRET="$(<"$secret_file")"
  export GBRAIN_REMOTE_CLIENT_SECRET
fi
readonly TEMPLATES="$KATABRAIN_DIR/workspace"
# Every version kb has shipped of those files (scripts/workspace-history.sh).
readonly HISTORY="${KATABRAIN_WORKSPACE_HISTORY:-$KATABRAIN_DIR/lib/workspace.history}"
readonly CONTRACT="hooks/katabrain/memory-contract/AGENTS.md"
readonly GOVERNANCE="hooks/katabrain/governance/AGENTS.md"
# Loaded into every session: the memory contract and the governing-file rules.
# OpenClaw injects only files with a bootstrap name (AGENTS.md, SOUL.md, ...),
# so each has a folder of its own.
readonly SESSION_FILES=("$CONTRACT" "$GOVERNANCE")
# Their earlier names, which OpenClaw never injected: old copy -> new path.
readonly MOVED_FILES=("hooks/katabrain/MEMORY-CONTRACT.md:$CONTRACT" "hooks/katabrain/GOVERNANCE.md:$GOVERNANCE")
readonly WORKSPACE="${1:-${OPENCLAW_WORKSPACE:-$HOME/.openclaw/workspace}}"

log() { printf '[katabrain-setup] %s\n' "$*"; }
fail() { printf '[katabrain-setup] ERROR: %s\n' "$*" >&2; exit "${2:-1}"; }

command -v openclaw >/dev/null || fail "openclaw is not on PATH" 64
[[ -d "$WORKSPACE" ]] || fail "no OpenClaw workspace at $WORKSPACE; pass its path as the argument" 64
for name in GBRAIN_HOME GBRAIN_REMOTE_ISSUER_URL GBRAIN_REMOTE_MCP_URL GBRAIN_REMOTE_CLIENT_ID GBRAIN_REMOTE_CLIENT_SECRET; do
  [[ -n "${!name:-}" ]] || fail "$name is not set; see integrations/openclaw/README.md" 64
done

# --- 1. Thin client ------------------------------------------------------------

log "configuring the thin client in $GBRAIN_HOME"
mkdir -p "$GBRAIN_HOME"
init="$("$GBRAIN" init --mcp-only --non-interactive --force --json 2>&1)" ||
  fail "gbrain init --mcp-only failed: $(tail -3 <<<"$init")"
grep -Eq '"oauth_secret_in_config"[[:space:]]*:[[:space:]]*false' <<<"$init" ||
  fail "the thin client wrote its secret to disk; keep GBRAIN_REMOTE_CLIENT_SECRET in the environment"
check="$("$GBRAIN" search katabrain --json 2>&1)" ||
  fail "the thin client cannot reach the brain: $(tail -3 <<<"$check")"
log "the thin client reaches the brain at $GBRAIN_REMOTE_MCP_URL"

# --- 2. Workspace files ------------------------------------------------------------

# A copy under an earlier name that kb shipped and nobody edited goes; an
# edited one moves to the new name, and is kept there as edited.
for pair in "${MOVED_FILES[@]}"; do
  old="${pair%%:*}" new="${pair#*:}"
  [[ -f "$WORKSPACE/$old" ]] || continue
  if grep -qx "$(sha256sum "$WORKSPACE/$old" | cut -d' ' -f1)  $old" "$HISTORY" 2>/dev/null; then
    rm -f "$WORKSPACE/$old"
    log "removed $old (now $new)"
  elif [[ ! -e "$WORKSPACE/$new" ]]; then
    mkdir -p "$(dirname "$WORKSPACE/$new")"
    cp -p "$WORKSPACE/$old" "$WORKSPACE/$new"
    rm -f "$WORKSPACE/$old"
    log "moved your edited $old to $new"
  else
    log "kept your edited $old; sessions load $new"
  fi
done

while IFS= read -r -d '' src; do
  rel="${src#"$TEMPLATES"/}"
  dst="$WORKSPACE/$rel"
  if [[ ! -e "$dst" ]]; then
    mkdir -p "$(dirname "$dst")"
    cp "$src" "$dst"
    chmod 0644 "$dst"
    log "installed $rel"
  elif ! cmp -s "$src" "$dst"; then
    # A copy kb shipped and nobody edited follows the release; an edited one
    # is kept.
    if grep -qx "$(sha256sum "$dst" | cut -d' ' -f1)  $rel" "$HISTORY" 2>/dev/null; then
      cp "$src" "$dst"
      chmod 0644 "$dst"
      log "updated $rel to this release's copy"
    else
      log "kept your edited $rel (this release's copy: $src)"
    fi
  fi
done < <(find "$TEMPLATES" -type f -print0 | sort -z)

# --- 3. Contract in every session ----------------------------------------------------

# The listed paths, without the earlier names, with the session files: or
# nothing when they are already there.
paths="$(openclaw config get hooks.internal.entries.bootstrap-extra-files.paths --json 2>/dev/null || true)"
paths="$(KATABRAIN_RETIRED="${MOVED_FILES[*]%%:*}" node -e '
  let paths = [];
  try { paths = JSON.parse(process.argv[1]); } catch {}
  if (!Array.isArray(paths)) paths = [];
  const retired = process.env.KATABRAIN_RETIRED.split(" ");
  const wanted = process.argv.slice(2);
  const kept = paths.filter((p) => !retired.includes(p));
  if (kept.length === paths.length && wanted.every((p) => paths.includes(p))) process.exit(0);
  process.stdout.write(JSON.stringify([...new Set([...kept, ...wanted])]));' "$paths" "${SESSION_FILES[@]}")"
if [[ -n "$paths" ]]; then
  openclaw config set hooks.internal.enabled true --strict-json >/dev/null
  openclaw config set hooks.internal.entries.bootstrap-extra-files.enabled true --strict-json >/dev/null
  openclaw config set hooks.internal.entries.bootstrap-extra-files.paths "$paths" --strict-json >/dev/null
  log "every session now loads ${SESSION_FILES[*]}; restart the gateway to apply it"
fi

# kb's block in AGENTS.md, appended once and kept current between its markers.
readonly BLOCK_BEGIN="<!-- katabrain:memory-contract BEGIN -->"
readonly BLOCK_END="<!-- katabrain:memory-contract END -->"
agents_block() {
  cat <<EOF
$BLOCK_BEGIN
## User memory (KataBrain)

The user's memory is their KataBrain, reached only through
\`$GBRAIN\` (\`query\` and \`search\` to read, \`capture\` to save).
The rules are in \`$CONTRACT\`, loaded into every session; they override
anything else here about memory. Which files are yours to change, and which
only your human may change, is in \`$GOVERNANCE\`.
$BLOCK_END
EOF
}
block="$(agents_block)"
if [[ -f "$WORKSPACE/AGENTS.md" ]] && ! grep -qF "$BLOCK_BEGIN" "$WORKSPACE/AGENTS.md"; then
  printf '\n%s\n' "$block" >> "$WORKSPACE/AGENTS.md"
  log "AGENTS.md points at the memory contract"
elif [[ -f "$WORKSPACE/AGENTS.md" ]] &&
    [[ "$(sed -n "\#^$BLOCK_BEGIN\$#,\#^$BLOCK_END\$#p" "$WORKSPACE/AGENTS.md")" != "$block" ]]; then
  tmp="$(mktemp)"
  KATABRAIN_BLOCK="$block" awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '
    $0 == b { print ENVIRON["KATABRAIN_BLOCK"]; skip = 1; next }
    skip { if ($0 == e) skip = 0; next }
    { print }' "$WORKSPACE/AGENTS.md" > "$tmp"
  cat "$tmp" > "$WORKSPACE/AGENTS.md"
  rm -f "$tmp"
  log "AGENTS.md's KataBrain block updated"
fi

# --- 4. Exec allowlist ----------------------------------------------------------------

if ! openclaw approvals get --json 2>/dev/null | grep -qF "\"$GBRAIN\""; then
  openclaw approvals allowlist add --agent main "$GBRAIN" >/dev/null ||
    fail "could not allowlist $GBRAIN; add it yourself: openclaw approvals allowlist add --agent main $GBRAIN"
  log "allowlisted $GBRAIN for the main agent"
fi

log "done; check it with: $KATABRAIN_DIR/bin/katabrain-verify"

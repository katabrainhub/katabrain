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
#      referenced from AGENTS.md, and a leaner standing prompt (once);
#   4. the cautious exec policy, with the Gbrain thin client allowlisted;
#   5. the hourly sync's root directory (R-14);
#   6. generated files (charts, reports) kept out of the synced workspace;
#   7. one commit of the result.
#
#     docker compose exec -T agent katabrain-agent-finish --settle
#     docker compose exec -T agent katabrain-agent-finish --checkpoint
#     docker compose exec -T agent katabrain-agent-finish --review
#     docker compose exec -T agent katabrain-agent-finish --accept <commit>
#
# after a restart commits what AlphaClaw rewrote while booting, then records
# the governing-file baseline: the first time, or when nothing unreviewed
# touched a governing file since the last one (kb runs it after its own
# changes only; anything else stays for the owner to review). --checkpoint
# commits the agent's own pending changes apart, without moving the baseline;
# finish does that first, and kb before pairing. --review prints every change
# to a governing file since the baseline, values of secret-looking keys
# redacted, then "head <commit>"; --accept <commit> records that reviewed
# commit as the baseline (./kb agent review runs both, with the owner's yes).
#
# Exit status: 0 done, 1 a step failed (named on stderr), 64 not ready.

set -Eeuo pipefail

# Started as root (a docker compose exec), this runs as the agent user instead.
if [[ -r /usr/local/lib/katabrain/as-agent.sh ]]; then
  # shellcheck source=as-agent.sh
  source /usr/local/lib/katabrain/as-agent.sh
  katabrain_as_agent "$0" "$@"
fi

readonly OPENCLAW_DIR="/data/.openclaw"
readonly WORKSPACE="$OPENCLAW_DIR/workspace"
readonly TEMPLATES="${KATABRAIN_WORKSPACE_TEMPLATES:-/opt/katabrain/workspace}"
# Every version kb has shipped of those files (scripts/workspace-history.sh).
readonly HISTORY="${KATABRAIN_WORKSPACE_HISTORY:-/usr/local/lib/katabrain/workspace.history}"
readonly CONTRACT="hooks/katabrain/memory-contract/AGENTS.md"
readonly GOVERNANCE="hooks/katabrain/governance/AGENTS.md"
# Loaded into every session: the memory contract and the governing-file rules.
# OpenClaw injects only files with a bootstrap name (AGENTS.md, SOUL.md, ...),
# so each has a folder of its own.
readonly SESSION_FILES=("$CONTRACT" "$GOVERNANCE")
# Their earlier names, which OpenClaw never injected: old copy -> new path.
readonly MOVED_FILES=("hooks/katabrain/MEMORY-CONTRACT.md:$CONTRACT" "hooks/katabrain/GOVERNANCE.md:$GOVERNANCE")
readonly GBRAIN=/opt/gbrain/bin/gbrain

log() { printf '[agent-finish] %s\n' "$*"; }
fail() { printf '[agent-finish] ERROR: %s\n' "$1" >&2; exit "${2:-1}"; }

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

# AlphaClaw runs `openclaw doctor --fix` while it boots, and OpenClaw refuses
# config reads and writes ("undergoing offline maintenance") until it ends.
wait_for_openclaw_state() {
  local deadline=$(( SECONDS + 180 )) out
  while :; do
    out="$(openclaw_live config get hooks --json 2>&1 || true)"
    [[ "$out" != *"offline maintenance"* ]] && return 0
    (( SECONDS < deadline )) || fail "OpenClaw's state stayed under maintenance for three minutes; retry ./kb agent finish"
    sleep 3
  done
}

# The files whose changes the agent self-check holds for review.
read -r -a GOVERNING <<<"${KATABRAIN_GOVERNING_PATHS:-workspace/AGENTS.md workspace/USER.md workspace/IDENTITY.md workspace/SOUL.md workspace/hooks/katabrain workspace/skills/capture workspace/skills/query openclaw.json}"

# governed_changed_since <commit>: the governing files differ from their
# content at <commit> beyond whitespace (OpenClaw rewrites openclaw.json
# without its final newline on every start; that is nothing to review).
governed_changed_since() {
  ! git -C "$OPENCLAW_DIR" diff --quiet --ignore-all-space --ignore-blank-lines "$1" HEAD -- "${GOVERNING[@]}" 2>/dev/null
}

# commit_changes <message>: commits and pushes the working tree, then moves the
# governing-file baseline past that commit, which is kb's own change, made at
# the owner's request. Only when no earlier, unreviewed commit touched a
# governing file: those stay flagged by the self-check until the owner reviews
# them.
readonly BASELINE_FILE="$OPENCLAW_DIR/.governing-baseline"
commit_changes() {
  local unreviewed=0 baseline
  if [[ -f "$BASELINE_FILE" ]]; then
    baseline="$(tr -d '[:space:]' < "$BASELINE_FILE")"
    governed_changed_since "$baseline" &&
      unreviewed="$(git -C "$OPENCLAW_DIR" log --oneline "$baseline..HEAD" -- "${GOVERNING[@]}" 2>/dev/null | wc -l | tr -d ' ')"
  fi
  if [[ -n "$(git -C "$OPENCLAW_DIR" status --porcelain)" ]]; then
    env ALPHACLAW_ROOT_DIR=/data HOME=/data alphaclaw git-sync --message "$1" >/dev/null ||
      fail "git-sync failed; the changes are in place but not yet pushed"
  fi
  if [[ ! -f "$BASELINE_FILE" || "$unreviewed" == 0 ]]; then
    git -C "$OPENCLAW_DIR" rev-parse --short HEAD > "$BASELINE_FILE"
    log "governing-file baseline at $(cat "$BASELINE_FILE")"
  else
    log "governing-file baseline kept: $unreviewed earlier change(s) to governing files await your review (agent-selfcheck)"
  fi
}

wait_for_openclaw_state

# Whatever the agent changed on its own before kb acts is committed apart and
# leaves the baseline where it is, so the self-check still holds it for review
# instead of kb's next commit carrying it past.
checkpoint_agent_changes() {
  [[ -n "$(git -C "$OPENCLAW_DIR" status --porcelain)" ]] || return 0
  env ALPHACLAW_ROOT_DIR=/data HOME=/data alphaclaw git-sync \
    --message "Agent changes pending before a KataBrain step" >/dev/null ||
    fail "git-sync failed while setting the agent's own changes apart"
  log "the agent's own pending changes are committed apart, for your review"
}

# review: what --review prints on stdout. Pending changes are committed apart
# first, so the review covers them; that step logs to stderr.
review() {
  checkpoint_agent_changes >&2
  local head baseline count
  head="$(git -C "$OPENCLAW_DIR" rev-parse --short HEAD)"
  baseline="$(tr -d '[:space:]' < "$BASELINE_FILE" 2>/dev/null || true)"
  [[ -n "$baseline" ]] || fail "no governing-file baseline is recorded; run ./kb agent finish" 64
  git -C "$OPENCLAW_DIR" merge-base --is-ancestor "$baseline" HEAD ||
    fail "the baseline $baseline is not in the history; investigate before accepting anything" 64
  count=0
  governed_changed_since "$baseline" &&
    count="$(git -C "$OPENCLAW_DIR" log --oneline "$baseline..HEAD" -- "${GOVERNING[@]}" | wc -l | tr -d ' ')"
  if (( count > 0 )); then
    printf '%s commit(s) since %s change governing files:\n\n' "$count" "$baseline"
    git -C "$OPENCLAW_DIR" -c color.ui=never log --stat -p --format='commit %h %ad  %an%n    %s' --date=short \
      "$baseline..HEAD" -- "${GOVERNING[@]}" |
      sed -E 's/("[^"]*([Kk][Ee][Yy]|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd])[^"]*"[[:space:]]*:[[:space:]]*)"[^"]*"/\1"<redacted>"/g'
    printf '\n'
  fi
  printf 'head %s\n' "$head"
}

# accept <commit>: the owner reviewed everything up to <commit>. A governing
# change committed after it stays for the next review.
accept() {
  local reviewed="$1" full
  [[ "$reviewed" =~ ^[0-9a-f]{7,40}$ ]] || fail "usage: katabrain-agent-finish --accept <commit>" 64
  full="$(git -C "$OPENCLAW_DIR" rev-parse --verify --quiet "$reviewed^{commit}")" ||
    fail "$reviewed is not a commit of the agent's workspace" 64
  git -C "$OPENCLAW_DIR" merge-base --is-ancestor "$full" HEAD ||
    fail "$reviewed is not in the agent's current history" 64
  git -C "$OPENCLAW_DIR" rev-parse --short "$full" > "$BASELINE_FILE"
  log "governing-file baseline at $(cat "$BASELINE_FILE"), as reviewed"
}

case "${1:-}" in
  --review)
    review
    exit 0
    ;;
  --accept)
    accept "${2:-}"
    exit 0
    ;;
  --settle)
    commit_changes "KataBrain: settle after restart"
    exit 0
    ;;
  --checkpoint)
    checkpoint_agent_changes
    exit 0
    ;;
esac
checkpoint_agent_changes

for name in GBRAIN_REMOTE_ISSUER_URL GBRAIN_REMOTE_MCP_URL GBRAIN_REMOTE_CLIENT_ID GBRAIN_REMOTE_CLIENT_SECRET; do
  [[ -n "${!name:-}" ]] || fail "$name is not set; the agent's brain credential is missing" 64
done

# --- 1. Thin client ------------------------------------------------------------

log "configuring the Gbrain thin client"
init="$(GBRAIN_HOME=/data "$GBRAIN" init --mcp-only --non-interactive --force --json 2>&1)" ||
  fail "gbrain init --mcp-only failed: $(tail -3 <<<"$init")"
grep -Eq '"oauth_secret_in_config"[[:space:]]*:[[:space:]]*false' <<<"$init" ||
  fail "the thin client wrote its secret to disk"
check="$(GBRAIN_HOME=/data "$GBRAIN" search katabrain --json 2>&1)" ||
  fail "the thin client cannot reach the brain: $(tail -3 <<<"$check")"
log "thin client reaches the brain at $GBRAIN_REMOTE_MCP_URL"

# --- 2. Workspace files ---------------------------------------------------------

changed=()
# A copy under an earlier name that kb shipped and nobody edited goes; an
# edited one moves to the new name, and is kept there as edited.
for pair in "${MOVED_FILES[@]}"; do
  old="${pair%%:*}" new="${pair#*:}"
  [[ -f "$WORKSPACE/$old" ]] || continue
  if grep -qx "$(sha256sum "$WORKSPACE/$old" | cut -d' ' -f1)  $old" "$HISTORY" 2>/dev/null; then
    rm -f "$WORKSPACE/$old"
    log "removed workspace/$old (now workspace/$new)"
  elif [[ ! -e "$WORKSPACE/$new" ]]; then
    mkdir -p "$(dirname "$WORKSPACE/$new")"
    cp -p "$WORKSPACE/$old" "$WORKSPACE/$new"
    rm -f "$WORKSPACE/$old"
    log "moved your edited workspace/$old to workspace/$new"
  else
    log "kept your edited workspace/$old; sessions load workspace/$new"
    continue
  fi
  changed+=("workspace/$old")
done
while IFS= read -r -d '' src; do
  rel="${src#"$TEMPLATES"/}"
  dst="$WORKSPACE/$rel"
  if [[ ! -e "$dst" ]]; then
    install -D -m 0644 "$src" "$dst"
    changed+=("workspace/$rel")
    log "installed workspace/$rel"
  elif ! cmp -s "$src" "$dst"; then
    # A copy kb shipped and nobody edited follows the release; an edited one
    # is kept.
    if grep -qx "$(sha256sum "$dst" | cut -d' ' -f1)  $rel" "$HISTORY" 2>/dev/null; then
      install -m 0644 "$src" "$dst"
      changed+=("workspace/$rel")
      log "updated workspace/$rel to this release's copy"
    else
      log "kept your edited workspace/$rel (this release's copy: $src)"
    fi
  fi
done < <(find "$TEMPLATES" -type f -print0 | sort -z)

# --- 3. Contract wiring -----------------------------------------------------------

# bootstrap-extra-files injects the listed workspace files into every session.
KATABRAIN_RETIRED="${MOVED_FILES[*]%%:*}" \
node - "$OPENCLAW_DIR/openclaw.json" "${SESSION_FILES[@]}" > /tmp/katabrain-hooks.json <<'NODE'
const [file, ...wanted] = process.argv.slice(2);
const retired = process.env.KATABRAIN_RETIRED.split(' ');
const cfg = JSON.parse(require('fs').readFileSync(file, 'utf8'));
const entry = cfg?.hooks?.internal?.entries?.['bootstrap-extra-files'] ?? {};
const paths = Array.isArray(entry.paths) ? entry.paths : [];
const kept = paths.filter((p) => !retired.includes(p));
const done = cfg?.hooks?.internal?.enabled === true && entry.enabled === true &&
  kept.length === paths.length && wanted.every((p) => paths.includes(p));
process.stdout.write(JSON.stringify({ done, paths: done ? paths : [...new Set([...kept, ...wanted])] }));
NODE
if ! grep -q '"done":true' /tmp/katabrain-hooks.json; then
  paths="$(node -e 'process.stdout.write(JSON.stringify(JSON.parse(require("fs").readFileSync("/tmp/katabrain-hooks.json","utf8")).paths))')"
  openclaw_live config set hooks.internal.enabled true --strict-json >/dev/null
  openclaw_live config set hooks.internal.entries.bootstrap-extra-files.enabled true --strict-json >/dev/null
  openclaw_live config set hooks.internal.entries.bootstrap-extra-files.paths "$paths" --strict-json >/dev/null
  changed+=(openclaw.json)
  log "every session now loads ${SESSION_FILES[*]}; restart needed"
fi
rm -f /tmp/katabrain-hooks.json

# kb's block in AGENTS.md, appended once and kept current between its markers.
readonly BLOCK_BEGIN="<!-- katabrain:memory-contract BEGIN -->"
readonly BLOCK_END="<!-- katabrain:memory-contract END -->"
agents_block() {
  cat <<EOF
$BLOCK_BEGIN
## User memory (KataBrain)

The user's memory is their KataBrain, reached only through
\`/opt/gbrain/bin/gbrain\` (\`query\` and \`search\` to read, \`capture\` to save).
The rules are in \`$CONTRACT\`, loaded into every session; they override
anything else here about memory. Which files are yours to change, and which
only your human may change, is in \`$GOVERNANCE\`.
$BLOCK_END
EOF
}
block="$(agents_block)"
if ! grep -qF "$BLOCK_BEGIN" "$WORKSPACE/AGENTS.md" 2>/dev/null; then
  printf '\n%s\n' "$block" >> "$WORKSPACE/AGENTS.md"
  changed+=(workspace/AGENTS.md)
  log "AGENTS.md points at the memory contract"
elif [[ "$(sed -n "\#^$BLOCK_BEGIN\$#,\#^$BLOCK_END\$#p" "$WORKSPACE/AGENTS.md")" != "$block" ]]; then
  KATABRAIN_BLOCK="$block" awk -v b="$BLOCK_BEGIN" -v e="$BLOCK_END" '
    $0 == b { print ENVIRON["KATABRAIN_BLOCK"]; skip = 1; next }
    skip { if ($0 == e) skip = 0; next }
    { print }' "$WORKSPACE/AGENTS.md" > /tmp/katabrain-agents.md
  cat /tmp/katabrain-agents.md > "$WORKSPACE/AGENTS.md" && rm -f /tmp/katabrain-agents.md
  changed+=(workspace/AGENTS.md)
  log "AGENTS.md's KataBrain block updated"
fi

# The model's provider plugin must be allowed, or the agent cannot call its
# model. AlphaClaw 0.9.37's fresh onboarding configures the Anthropic plugin
# but leaves it out of plugins.allow ("plugin disabled (not in allowlist)").
provider_allow="$(node -e '
  const c = require(process.argv[1]);
  const provider = String(c.agents?.defaults?.model?.primary || "").split("/")[0];
  const allow = Array.isArray(c.plugins?.allow) ? c.plugins.allow : null;
  if (!provider || !allow || !c.plugins?.entries?.[provider] || allow.includes(provider)) process.exit(0);
  process.stdout.write(JSON.stringify([...allow, provider]));' "$OPENCLAW_DIR/openclaw.json")"
if [[ -n "$provider_allow" ]]; then
  openclaw_live config set plugins.allow "$provider_allow" --strict-json >/dev/null
  changed+=(openclaw.json)
  log "allowed the model provider's plugin; restart needed"
fi

# The agent's own memory search (its notes and conversations, not the user's
# memory, which is the brain) and its voice notes follow the keys it holds.
# With an OpenAI key among AlphaClaw's provider keys, OpenClaw embeds those
# notes with OpenAI (its default) and voice notes are transcribed with
# gpt-4o-mini-transcribe, a model a key restricted to embedding and
# transcription can be allowed (docs/telegram-agent.md). Without one, memory
# search is keyword-only: OpenClaw would otherwise try OpenAI, find no key and
# report the feature disabled. Whatever the owner configured is left alone;
# keyword-only, which kb chose for want of a key, ends when a key arrives.
readonly KEYWORD_MEMORY_MARK="$OPENCLAW_DIR/.katabrain-keyword-memory"
openai_key=0
grep -Eq '^OPENAI_API_KEY=.+' "${ALPHACLAW_ROOT_DIR:-/data}/.env" 2>/dev/null && openai_key=1
read -r memory_set audio_set < <(node -e '
  const c = require(process.argv[1]);
  const memory = c.memory?.search?.provider || c.agents?.defaults?.memorySearch?.provider ? 1 : 0;
  const media = c.tools?.media || {};
  const audio = media.audio !== undefined ||
    (Array.isArray(media.models) && media.models.some((m) => (m.capabilities || []).includes("audio"))) ? 1 : 0;
  console.log(memory, audio);' "$OPENCLAW_DIR/openclaw.json")
if (( ! memory_set && ! openai_key )); then
  openclaw_live config set memory.search.provider '"none"' --strict-json >/dev/null
  : > "$KEYWORD_MEMORY_MARK"
  changed+=(openclaw.json)
  log "the agent's own memory search is keyword-only (no OpenAI key); restart needed"
fi
if (( openai_key )) && [[ -f "$KEYWORD_MEMORY_MARK" ]]; then
  if node -e 'process.exit(require(process.argv[1]).memory?.search?.provider === "none" ? 0 : 1)' \
      "$OPENCLAW_DIR/openclaw.json"; then
    openclaw_live config unset memory.search.provider >/dev/null
    changed+=(openclaw.json)
    log "the agent's own memory search now uses the OpenAI key; restart needed, then: ./kb openclaw memory index --force"
  fi
  rm -f "$KEYWORD_MEMORY_MARK"
fi
# OpenClaw's OpenAI plugin serves both, and plugins.allow is a hard gate: with
# the key but not the plugin, embeddings and transcription stay off.
if (( openai_key )); then
  openai_allow="$(node -e '
    const allow = require(process.argv[1]).plugins?.allow;
    if (Array.isArray(allow) && !allow.includes("openai")) process.stdout.write(JSON.stringify([...allow, "openai"]));' \
    "$OPENCLAW_DIR/openclaw.json")"
  if [[ -n "$openai_allow" ]]; then
    openclaw_live config set plugins.allow "$openai_allow" --strict-json >/dev/null
    changed+=(openclaw.json)
    log "allowed OpenClaw's OpenAI plugin, for memory search and voice notes; restart needed"
  fi
fi
if (( ! audio_set && openai_key )); then
  openclaw_live config set tools.media.models \
    '[{"provider":"openai","model":"gpt-4o-mini-transcribe","capabilities":["audio"]}]' --strict-json >/dev/null
  openclaw_live config set tools.media.audio '{"enabled":true}' --strict-json >/dev/null
  changed+=(openclaw.json)
  log "voice notes are transcribed with OpenAI's gpt-4o-mini-transcribe"
fi

# Defaults for what OpenClaw leaves unset, each applied only while unset:
# - The heartbeat: a turn every 30 minutes in the main conversation, which
#   resends all of it. With the prompt cache expired between turns, that cost
#   about $14 a day on Sonnet, with nothing to do (no HEARTBEAT.md). Off;
#   docs/telegram-agent.md shows a cheap way back on.
# - The conversation: OpenClaw never starts a new one on its own, and every
#   message resends it whole. After 4 hours of silence the next message
#   starts afresh; the brain and the agent's notes carry what matters.
# - Safe bins: stream filters that run without an approval, stdin only.
#   OpenClaw's six, plus grep and sort, which it ships profiles for.
read -r heartbeat_set reset_set bins_set < <(node -e '
  const c = require(process.argv[1]);
  const s = c.session || {};
  console.log(c.agents?.defaults?.heartbeat ? 1 : 0,
    s.reset || s.resetByType || s.resetByChannel || s.idleMinutes ? 1 : 0,
    Array.isArray(c.tools?.exec?.safeBins) ? 1 : 0);' "$OPENCLAW_DIR/openclaw.json")
if (( ! heartbeat_set )); then
  openclaw_live config set agents.defaults.heartbeat '{"every":"0m"}' --strict-json >/dev/null
  changed+=(openclaw.json)
  log "the heartbeat is off (it resent the whole conversation every 30 minutes)"
fi
if (( ! reset_set )); then
  openclaw_live config set session.reset '{"mode":"idle","idleMinutes":240}' --strict-json >/dev/null
  changed+=(openclaw.json)
  log "a conversation starts afresh after 4 hours of silence"
fi
if (( ! bins_set )); then
  openclaw_live config set tools.exec.safeBins '["cut","uniq","head","tail","tr","wc","grep","sort"]' --strict-json >/dev/null
  changed+=(openclaw.json)
  log "grep and sort filter command output without an approval, like head and tail"
fi

# A leaner standing prompt, applied once; the owner may turn any of it back
# on. Every model call carries each tool's schema and each skill's entry.
# - The computer tool drives a desktop on the gateway or a paired device; this
#   container has neither, and its schema is the largest in the prompt.
# - Skills that change OpenClaw's configuration, channels or host, or pair
#   devices: in KataBrain the owner does those with kb, and openclaw.json is a
#   governing file the agent proposes changes to and never writes.
readonly LEAN_MARK="$OPENCLAW_DIR/.katabrain-lean-prompt"
readonly LEAN_SKILLS=(add-model-provider cloud-image-bake configure-channel healthcheck node-connect)
if [[ ! -f "$LEAN_MARK" ]]; then
  read -r lean_deny lean_skills < <(node -e '
    const c = require(process.argv[1]);
    const deny = Array.isArray(c.tools?.deny) ? c.tools.deny : [];
    const named = [deny, c.tools?.allow, c.tools?.alsoAllow].flat().filter((t) => typeof t === "string")
      .some((t) => t.toLowerCase() === "computer");
    const skills = process.argv.slice(2).filter((s) => c.skills?.entries?.[s]?.enabled === undefined);
    console.log(named ? "-" : JSON.stringify([...deny, "computer"]), skills.join(",") || "-");' \
    "$OPENCLAW_DIR/openclaw.json" "${LEAN_SKILLS[@]}")
  if [[ "$lean_deny" != "-" ]]; then
    openclaw_live config set tools.deny "$lean_deny" --strict-json >/dev/null
    changed+=(openclaw.json)
    log "the computer tool is off (no desktop here); restart needed"
  fi
  if [[ "$lean_skills" != "-" ]]; then
    for skill in ${lean_skills//,/ }; do
      openclaw_live config set "skills.entries.$skill.enabled" false --strict-json >/dev/null
    done
    changed+=(openclaw.json)
    log "skills for changing OpenClaw's setup are off (${lean_skills//,/, }); restart needed"
  fi
  : > "$LEAN_MARK"
fi

# A chat channel must not rewrite the agent's configuration on its own
# authority.
if grep -q '"telegram"' "$OPENCLAW_DIR/openclaw.json" &&
    ! node -e 'process.exit(require(process.argv[1]).channels?.telegram?.configWrites === false ? 0 : 1)' \
      "$OPENCLAW_DIR/openclaw.json"; then
  openclaw_live config set channels.telegram.configWrites false --strict-json >/dev/null
  changed+=(openclaw.json)
  log "Telegram may no longer change the agent's configuration"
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
  # AlphaClaw writes .env without a final newline; an unguarded append would
  # glue this line onto the previous value.
  if [[ -s /data/.env && "$(tail -c 1 /data/.env)" != "" ]]; then
    printf '\n' >> /data/.env
  fi
  printf 'ALPHACLAW_ROOT_DIR=/data\n' >> /data/.env
  log "recorded ALPHACLAW_ROOT_DIR for the hourly sync"
fi

# --- 6. Generated files stay on this machine ---------------------------------------------
#
# The hourly sync pushes the workspace to GitHub. Charts, reports and other
# generated files (images, PDFs, web pages, data exports) can hold health or
# other personal data, and an agent may save one there even when told not to:
# git ignores them, and any already tracked stop being synced. They stay on
# this machine and in backups; earlier commits keep the versions they had.
# Skills and hooks keep every file.

readonly IGNORE_MARK="# KataBrain: generated files stay on this machine"
readonly IGNORE_PATTERNS=(
  'workspace/**/*.png' 'workspace/**/*.jpg' 'workspace/**/*.jpeg' 'workspace/**/*.gif' 'workspace/**/*.webp'
  'workspace/**/*.svg' 'workspace/**/*.pdf' 'workspace/**/*.html' 'workspace/**/*.htm' 'workspace/**/*.csv'
  'workspace/**/*.vl.json' 'workspace/media/' '!workspace/skills/**' '!workspace/hooks/**'
)
gitignore="$OPENCLAW_DIR/.gitignore"
if ! grep -qxF "$IGNORE_MARK" "$gitignore" 2>/dev/null; then
  # AlphaClaw's .gitignore may lack a final newline, like its .env.
  if [[ -s "$gitignore" && "$(tail -c 1 "$gitignore")" != "" ]]; then
    printf '\n' >> "$gitignore"
  fi
  printf '\n%s\n' "$IGNORE_MARK" >> "$gitignore"
  printf '%s\n' "${IGNORE_PATTERNS[@]}" >> "$gitignore"
  changed+=(.gitignore)
  log "charts, reports and other generated files in the workspace stay on this machine"
fi
untracked=0
while IFS= read -r path; do
  git -C "$OPENCLAW_DIR" rm -q --cached -- "$path"
  untracked=$((untracked + 1))
done < <(git -C "$OPENCLAW_DIR" ls-files -ci --exclude-standard)
if (( untracked )); then
  changed+=("$untracked generated file(s) no longer synced")
  log "$untracked generated file(s) no longer synced; they stay here, and in earlier commits"
fi

# --- 7. Commit ----------------------------------------------------------------------------

if (( ${#changed[@]} )); then
  commit_changes "KataBrain: memory contract, skills and exec policy"
  log "committed: ${changed[*]}"
fi

log "done"

#!/usr/bin/env bash
#
# agent-selfcheck: workspace sync, governing files, thin-client and exec-policy
# digest for the AlphaClaw agent.
#
# Wired by entrypoint.sh: run once at boot and hourly at :30 from
# /etc/cron.d/katabrain-selfcheck, appending to /data/agent-selfcheck.log on the
# persistent volume, so the history survives restarts. Also runnable by hand:
#
#         agent-selfcheck            # no network
#         agent-selfcheck --fetch    # refresh origin/main first
#
# Scope, stated honestly: it runs inside the container, so it reports nothing
# when the container is not running, and it alerts only if
# KATABRAIN_SELFCHECK_WEBHOOK is set in /data/.env; otherwise it is log-only.
#
# What one deployment expects (channels, plugins, allowlist entries, the audio
# pin, governed files) comes from KATABRAIN_* variables, read in the section
# that uses them. Defaults are KataBrain's reviewed posture: Telegram as the
# channel, Gbrain on the exec allowlist.
#
# Exit status: 0 = all checks clear, 1 = at least one degraded condition, 64 =
# the check itself could not run.

set -uo pipefail

# Started as root (a docker compose exec), this runs as the agent user instead.
if [[ -r /usr/local/lib/katabrain/as-agent.sh ]]; then
  # shellcheck source=as-agent.sh
  source /usr/local/lib/katabrain/as-agent.sh
  katabrain_as_agent "$0" "$@"
fi

readonly OPENCLAW_DIR="${OPENCLAW_DIR_OVERRIDE:-/data/.openclaw}"
readonly ENV_FILE="${AGENT_ENV_FILE:-/data/.env}"

# The hourly sync runs at :00. Two hours allows one missed tick before reporting:
# a monitor that alerts on a single blip gets muted.
readonly FETCH_MAX_AGE_SECONDS="${FETCH_MAX_AGE_SECONDS:-7200}"

# Files only the owner may change; the agent must not. Paths are relative to the
# workspace repository root.
read -r -a GOVERNING_PATHS <<<"${KATABRAIN_GOVERNING_PATHS:-workspace/AGENTS.md workspace/USER.md workspace/IDENTITY.md workspace/SOUL.md workspace/hooks/katabrain workspace/skills/capture workspace/skills/query openclaw.json}"

# AlphaClaw's git-sync commits everything under this author, so it identifies
# the committer (the container), never the editor: the agent, AlphaClaw itself
# rewriting openclaw.json after a UI toggle, or the owner through the UI all
# look the same. The check therefore asks for review rather than declaring a
# violation.
readonly AGENT_AUTHOR="AlphaClaw Agent"

# Commits before the baseline were reviewed. Accepting a reviewed change is
# one line on the persistent volume, no rebuild:
#
#   git -C /data/.openclaw rev-parse --short HEAD > /data/.openclaw/.governing-baseline
#
# `.dd037-baseline` is the name earlier deployments used, read as a fallback.
GOVERNING_BASELINE="${KATABRAIN_GOVERNING_BASELINE:-}"
for candidate in "$OPENCLAW_DIR/.governing-baseline" "$OPENCLAW_DIR/.dd037-baseline"; do
  [[ -z "$GOVERNING_BASELINE" && -f "$candidate" ]] && \
    GOVERNING_BASELINE="$(tr -d '[:space:]' < "$candidate" 2>/dev/null)"
done
readonly GOVERNING_BASELINE

do_fetch=0
boot_mode=0
for arg in "$@"; do
  case "$arg" in
    --fetch) do_fetch=1 ;;
    # The entrypoint runs this before `alphaclaw start`, which installs its own
    # cron entry and starts the cron daemon; at boot those are legitimately
    # absent, and an always-red check is a muted check.
    --boot)  boot_mode=1 ;;
    *) printf '[agent-selfcheck] unknown argument: %s\n' "$arg" >&2; exit 64 ;;
  esac
done

log() {
  printf '[agent-selfcheck] %s\n' "$*"
}

degraded=()
note_degraded() {
  degraded+=("$1")
  printf '[agent-selfcheck] DEGRADED: %s\n' "$1" >&2
}

[[ -d "$OPENCLAW_DIR/.git" ]] || {
  printf '[agent-selfcheck] ERROR: no git checkout at %s\n' "$OPENCLAW_DIR" >&2
  exit 64
}

log "checking $OPENCLAW_DIR"

# FETCH_HEAD's mtime is read BEFORE any fetch of ours: --fetch rewrites it, and
# reading it afterwards would always report an age of zero, so the freshness
# check could never fail.
fetch_head="$OPENCLAW_DIR/.git/FETCH_HEAD"
fetched_at=0
if [[ -f "$fetch_head" ]]; then
  fetched_at="$(stat -c %Y "$fetch_head" 2>/dev/null || stat -f %m "$fetch_head" 2>/dev/null || echo 0)"
  had_fetch_head=1
else
  had_fetch_head=0
fi

if (( do_fetch )); then
  if git -C "$OPENCLAW_DIR" fetch --quiet origin main 2>/dev/null; then
    log "fetched origin/main"
  else
    note_degraded "could not fetch origin/main; counts below are against the last known ref"
  fi
fi

# --- Sync freshness ---------------------------------------------------------
#
# `git pull` writes FETCH_HEAD, so its mtime is exactly "when the hourly sync
# last got past its pull", and it lives on the persistent volume. The sync's own
# log is in the container filesystem and is lost on every restart.

if (( had_fetch_head )); then
  now="$(date +%s)"
  age=$(( now - fetched_at ))
  log "sync: last pull $(date -u -d "@$fetched_at" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown) (${age}s ago)"
  if (( age > FETCH_MAX_AGE_SECONDS )); then
    note_degraded "no successful pull in ${age}s (limit ${FETCH_MAX_AGE_SECONDS}s); the hourly workspace sync is not completing. Reproduce cron's environment to diagnose: env -i HOME=/root SHELL=/bin/bash PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash $OPENCLAW_DIR/.alphaclaw/hourly-git-sync.sh"
  fi
else
  note_degraded "no FETCH_HEAD at $fetch_head; this checkout has never completed a pull, so the hourly sync has never worked"
fi

# --- The cron environment ------------------------------------------------------
#
# cron does not inherit ALPHACLAW_ROOT_DIR from the image, and AlphaClaw's
# boot-time cron writer omits it. Without it, git-sync resolves its root to
# $HOME/.alphaclaw and aborts before pulling. /data/.env is what holds the fix;
# a cron entry that sets it is accepted too, in case upstream fixes the writer.

root_dir_ok=0
if [[ -f "$ENV_FILE" ]] && grep -q '^ALPHACLAW_ROOT_DIR=' "$ENV_FILE"; then
  root_dir_ok=1
  log "cron env: ALPHACLAW_ROOT_DIR present in $ENV_FILE"
elif grep -rq '^ALPHACLAW_ROOT_DIR=' /etc/cron.d/ 2>/dev/null; then
  root_dir_ok=1
  log "cron env: ALPHACLAW_ROOT_DIR present in /etc/cron.d"
fi
(( root_dir_ok )) || note_degraded "ALPHACLAW_ROOT_DIR is set in neither $ENV_FILE nor /etc/cron.d; under cron, git-sync aborts before pulling with the misleading 'No git repository at /data/.openclaw'. Add ALPHACLAW_ROOT_DIR=/data to $ENV_FILE."

if (( boot_mode )); then
  log "cron: plumbing checks skipped (--boot); AlphaClaw installs its cron entry and starts the daemon after this runs"
else
  if [[ -f /etc/cron.d/openclaw-hourly-sync ]]; then
    log "cron: /etc/cron.d/openclaw-hourly-sync present"
  else
    note_degraded "/etc/cron.d/openclaw-hourly-sync is missing; nothing will run the workspace sync"
  fi

  if pgrep -x cron >/dev/null 2>&1; then
    log "cron: daemon running"
  else
    note_degraded "no cron daemon; the hourly sync cannot fire"
  fi
fi

# --- Durability -------------------------------------------------------------

dirty="$(git -C "$OPENCLAW_DIR" status --porcelain --untracked-files=all 2>/dev/null)"
dirty_count=0
[[ -n "$dirty" ]] && dirty_count="$(printf '%s\n' "$dirty" | wc -l | tr -d ' ')"

ahead="$(git -C "$OPENCLAW_DIR" rev-list --count origin/main..HEAD 2>/dev/null || echo unknown)"
behind="$(git -C "$OPENCLAW_DIR" rev-list --count HEAD..origin/main 2>/dev/null || echo unknown)"
head_sha="$(git -C "$OPENCLAW_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
branch="$(git -C "$OPENCLAW_DIR" branch --show-current 2>/dev/null || echo unknown)"

log "git: branch=$branch head=$head_sha ahead=$ahead behind=$behind dirty=$dirty_count"

# The sync commits whatever is there at its tick, so a change made since its
# last pull just waits for the next one (OpenClaw writes its memory notes
# overnight, between ticks): logged, not a finding. A change older than that
# pull is one the sync passed over, and nothing else will commit or push it.
# A deletion has no time to read, so it counts as waiting.
passed_over=0
tree_state="tree clean"
if [[ "$dirty_count" != "0" ]]; then
  while IFS= read -r entry; do
    [[ -n "$entry" ]] || continue
    path="${entry:3}"
    path="${path##* -> }"
    changed_at="$(stat -c %Y "$OPENCLAW_DIR/$path" 2>/dev/null || stat -f %m "$OPENCLAW_DIR/$path" 2>/dev/null || true)"
    if (( ! had_fetch_head )) || { [[ "$changed_at" =~ ^[0-9]+$ ]] && (( changed_at < fetched_at )); }; then
      passed_over=$(( passed_over + 1 ))
      log "  dirty, older than the last pull: $entry"
    else
      log "  dirty, for the next tick: $entry"
    fi
  done <<<"$dirty"
  tree_state="$dirty_count change(s) waiting for the next sync"
fi
if (( passed_over > 0 )); then
  note_degraded "$passed_over uncommitted change(s) are older than the sync's last pull, so the sync passed over them and they are on this volume only"
  tree_state="tree dirty"
fi

if [[ "$ahead" != "0" && "$ahead" != "unknown" ]]; then
  note_degraded "$ahead commit(s) have not reached origin/main; the sync is pulling but not pushing, so this state exists only on this volume"
fi

if [[ "$behind" != "0" && "$behind" != "unknown" ]]; then
  note_degraded "$behind commit(s) on origin/main are not in this checkout; a pushed workspace change is not live"
fi

# --- Governing files ------------------------------------------------------------
#
# Uncommitted edits are caught by the dirty check above. This catches the case
# where a governing file was changed AND the sync already committed it, which
# leaves a clean tree and no other trace.

log "governing files: checking ${#GOVERNING_PATHS[@]} paths"

missing=()
for path in "${GOVERNING_PATHS[@]}"; do
  [[ -e "$OPENCLAW_DIR/$path" ]] || missing+=("$path")
done
if (( ${#missing[@]} > 0 )); then
  note_degraded "${#missing[@]} governing file(s) absent: ${missing[*]}"
fi

if [[ -z "$GOVERNING_BASELINE" ]]; then
  note_degraded "no governing-file baseline is recorded, so changes to governing files are not checked. Review the history, then record the reviewed head: git -C $OPENCLAW_DIR rev-parse --short HEAD > $OPENCLAW_DIR/.governing-baseline"
elif git -C "$OPENCLAW_DIR" merge-base --is-ancestor "$GOVERNING_BASELINE" HEAD 2>/dev/null; then
  range="$GOVERNING_BASELINE..HEAD"
  agent_commits="$(git -C "$OPENCLAW_DIR" log --author="$AGENT_AUTHOR" --oneline "$range" -- "${GOVERNING_PATHS[@]}" 2>/dev/null | wc -l | tr -d ' ')"
  # What was reviewed is the content at the baseline. Commits that leave it
  # as it was, give or take whitespace, need no review: OpenClaw rewrites
  # openclaw.json without its final newline on every start.
  if [[ "$agent_commits" != 0 ]] &&
      git -C "$OPENCLAW_DIR" diff --quiet --ignore-all-space --ignore-blank-lines "$GOVERNING_BASELINE" HEAD -- "${GOVERNING_PATHS[@]}" 2>/dev/null; then
    log "governing files: $agent_commits commit(s) since $GOVERNING_BASELINE change only whitespace; the content is as reviewed"
    agent_commits=0
  fi
  if [[ "$agent_commits" =~ ^[0-9]+$ ]] && (( agent_commits > 0 )); then
    note_degraded "$agent_commits container-authored commit(s) since $GOVERNING_BASELINE touch governing files and NEED REVIEW. git-sync commits everything as '$AGENT_AUTHOR', so this names the committer, not the editor: AlphaClaw rewriting openclaw.json after a UI toggle looks identical. Review: git -C $OPENCLAW_DIR log -p $range -- ${GOVERNING_PATHS[*]} ; if accepted, record the reviewed head in $OPENCLAW_DIR/.governing-baseline"
  else
    log "governing files: nothing to review since $GOVERNING_BASELINE"
  fi
else
  # A check that quietly stops checking is the failure this file exists to
  # prevent, so a baseline that is not in the history is reported.
  note_degraded "governing-file baseline $GOVERNING_BASELINE is not an ancestor of HEAD, so the check did not run. Record a reviewed head or investigate the divergence."
fi

# --- Thin client ------------------------------------------------------------------
#
# The agent reaches the brain only as an OAuth client. These are negative
# assertions, the kind that rot silently: nothing fails when a credential is
# added, so nothing notices.

if [[ -x /opt/gbrain/bin/gbrain ]]; then
  log "thin client: /opt/gbrain/bin/gbrain present at the allowlisted path"

  # Compared against the image's own build pin. The entrypoint copies
  # GBRAIN_VERSION into the cron file, so the hourly run checks it too.
  if [[ -n "${GBRAIN_VERSION:-}" ]]; then
    actual_version="$(/opt/gbrain/bin/gbrain --version 2>/dev/null | head -1)"
    if [[ "$actual_version" == *"$GBRAIN_VERSION"* ]]; then
      log "thin client: version $actual_version matches the image pin"
    else
      note_degraded "gbrain reports '$actual_version' but the image pins '$GBRAIN_VERSION'; the brain and its clients must run the same release"
    fi
  fi
else
  note_degraded "/opt/gbrain/bin/gbrain is missing; it is the exact path the exec allowlist names, so capture and query cannot work"
fi

gbrain_config="${GBRAIN_HOME:-/data}/.gbrain/config.json"
if [[ -f "$gbrain_config" ]]; then
  if grep -q '"oauth_client_secret"' "$gbrain_config" 2>/dev/null; then
    note_degraded "$gbrain_config persists an oauth_client_secret; the secret must come from the environment only"
  else
    log "thin client: no client secret persisted in $gbrain_config"
  fi
  if grep -qiE '"(database_url|supabase[^"]*)"[[:space:]]*:[[:space:]]*"[^"]+"' "$gbrain_config" 2>/dev/null; then
    note_degraded "$gbrain_config contains a database URL; the agent is a thin client and must reach the brain only over OAuth MCP"
  else
    log "thin client: no database URL in $gbrain_config"
  fi
else
  log "thin client: no $gbrain_config yet (expected before the client is configured)"
fi

# The process environment is where a credential would most plausibly be added
# by hand during an incident and then forgotten.
env_leak="$(env | grep -icE '^(DATABASE_URL|GBRAIN_DATABASE_URL|SUPABASE_[A-Z_]*|GBRAIN_GITHUB_PAT)=' || true)"
if [[ "$env_leak" != "0" ]]; then
  note_degraded "the agent environment defines $env_leak database or knowledge-repository credential variable(s); the agent must hold none"
else
  log "thin client: no database or knowledge credential in the environment"
fi

# --- Exec approval posture ----------------------------------------------------
#
# The exec approval policy is security-relevant state that exists only on this
# volume: since OpenClaw 2026.10.2 it is one row of `state/openclaw.sqlite`,
# table `exec_approvals_config`, key `current`. It cannot be committed (it
# carries the approvals socket token), so it has no history and no review path,
# and is asserted instead. Two failures matter:
#
#   1. The cautious posture is loosened: `security: full` or `ask: off` grants
#      unprompted execution of anything.
#   2. An allowlist entry disappears: losing /opt/gbrain/bin/gbrain makes every
#      capture and query prompt for approval, which reads as "the agent got
#      worse", not "a policy row changed".

EXEC_APPROVALS_DB="$OPENCLAW_DIR/state/openclaw.sqlite"
EXEC_APPROVALS_LEGACY="$OPENCLAW_DIR/exec-approvals.json"

# Entries that must be present: "<pattern>" or "<pattern>|needs-arg".
#
# `needs-arg` matters. OpenClaw's matcher discards a path-only entry when the
# invocation is shell-wrapped (an env prefix, a pipe, a redirect, quoting), so
# for such a command a pattern alone is present but inert. Gbrain needs no
# argPattern because the agent's rules require a bare absolute-path call, which
# is a direct argv exec.
read -r -a EXPECTED_ALLOWLIST <<<"${KATABRAIN_EXPECT_EXEC_ALLOWLIST:-/opt/gbrain/bin/gbrain}"

# A legacy file beside the database means the boot import did not complete, and
# OpenClaw blocks exec approvals until it does.
if [[ -f "$EXEC_APPROVALS_LEGACY" ]]; then
  note_degraded "$EXEC_APPROVALS_LEGACY is still present; OpenClaw blocks exec approvals until 'openclaw doctor --fix' imports it. AlphaClaw runs that at boot, so a file left behind means the import failed; check the boot log."
fi

if [[ -f "$EXEC_APPROVALS_DB" ]]; then
  posture="$(python3 - "$EXEC_APPROVALS_DB" <<'PY' 2>/dev/null || echo "UNREADABLE"
import json, sqlite3, sys
try:
    db = sqlite3.connect("file:%s?mode=ro" % sys.argv[1], uri=True)
    row = db.execute("SELECT raw_json FROM exec_approvals_config WHERE config_key = 'current'").fetchone()
    d = json.loads(row[0]) if row else None
except Exception:
    print("UNREADABLE"); raise SystemExit(0)
if not isinstance(d, dict):
    print("ABSENT"); raise SystemExit(0)
df = d.get("defaults") or {}
entries = d.get("agents", {}).get("main", {}).get("allowlist") or []
toks = []
for e in entries:
    pat = e.get("pattern")
    if not pat:
        continue
    ap = e.get("argPattern")
    has_arg = 1 if isinstance(ap, str) and ap.strip() else 0
    toks.append("%s=%d" % (pat, has_arg))
print("%s|%s|%s|%s" % (df.get("security"), df.get("ask"), df.get("askFallback"), ",".join(toks)))
PY
)"

  if [[ "$posture" == "UNREADABLE" ]]; then
    note_degraded "$EXEC_APPROVALS_DB could not be read, or its exec approvals row is not valid JSON; the gateway may fall back to a default posture that is not the cautious one"
  elif [[ "$posture" == "ABSENT" ]]; then
    note_degraded "$EXEC_APPROVALS_DB has no exec approvals row; the exec posture is whatever the gateway defaults to, not necessarily the cautious one"
  else
    IFS='|' read -r ea_security ea_ask ea_fallback ea_patterns <<<"$posture"
    log "exec: security=$ea_security ask=$ea_ask askFallback=$ea_fallback"

    [[ "$ea_security" == "allowlist" ]] || note_degraded "exec security is '$ea_security', not 'allowlist'; the cautious exec policy has been loosened"
    [[ "$ea_ask" == "on-miss" ]] || note_degraded "exec ask is '$ea_ask', not 'on-miss'; commands outside the allowlist may now run without approval"
    [[ "$ea_fallback" == "deny" ]] || note_degraded "exec askFallback is '$ea_fallback', not 'deny'; an unanswered approval should fail closed"

    # An allowed program in the agent's own volume is one it can rewrite, and
    # then run anything through without an approval. The owner's tools come
    # from a read-only folder instead (/opt/owner-tools, ./kb agent tools).
    IFS=',' read -r -a ea_entries <<<"$ea_patterns"
    for entry in ${ea_entries[@]+"${ea_entries[@]}"}; do
      entry="${entry%=*}"
      if [[ "$entry" == /data/* ]]; then
        note_degraded "exec allowlist entry '$entry' is in the agent's own volume, so the agent can rewrite it and run anything through it without an approval. Remove it (./kb openclaw approvals allowlist remove --agent main '$entry'), or move the program to ./kb agent tools"
      fi
    done

    for want in ${EXPECTED_ALLOWLIST[@]+"${EXPECTED_ALLOWLIST[@]}"}; do
      want_pattern="${want%%|*}"
      want_flag=""
      [[ "$want" == *"|"* ]] && want_flag="${want##*|}"

      if [[ ",$ea_patterns," == *",${want_pattern}=1,"* ]]; then
        log "exec: allowlist entry $want_pattern present (argPattern bound)"
      elif [[ ",$ea_patterns," == *",${want_pattern}=0,"* ]]; then
        if [[ "$want_flag" == "needs-arg" ]]; then
          note_degraded "exec allowlist entry '$want_pattern' exists but has NO argPattern, so it is inert: OpenClaw's matcher discards a path-only entry for shell-wrapped invocations, and this command is always shell-wrapped. Approval prompts will continue despite the entry being present."
        else
          log "exec: allowlist entry $want_pattern present"
        fi
      else
        note_degraded "exec allowlist is missing '$want_pattern'; every call to it will prompt for approval"
      fi
    done
  fi
else
  note_degraded "$EXEC_APPROVALS_DB is absent; the exec posture is whatever the gateway defaults to, not necessarily the cautious one"
fi

# --- The agent's own user --------------------------------------------------------
#
# AlphaClaw and the gateway run as the agent user, and what it may run but must
# not change is not writable by it (docs/adr/0001-agent-privileges.md). Skipped
# at boot, before AlphaClaw starts, and outside the image.

AGENT_USER="${KATABRAIN_AGENT_USER:-agent}"
if (( ! ${boot_mode:-0} )) && id -u "$AGENT_USER" >/dev/null 2>&1; then
  # The processes themselves: tini (pid 1) carries "alphaclaw start" as its
  # argument, so a looser pattern finds it.
  as_root="$(pgrep -u 0 -f '^(node [^ ]*alphaclaw start|openclaw-gateway|node [^ ]*openclaw gateway run)' 2>/dev/null | head -3 | tr '\n' ' ')"
  if [[ -n "$as_root" ]]; then
    note_degraded "AlphaClaw or the gateway runs as root (pid $as_root); it should run as $AGENT_USER, so it cannot change its own tools"
  else
    log "user: AlphaClaw and the gateway run as $AGENT_USER"
  fi
  if [[ "$(id -u)" == "$(id -u "$AGENT_USER")" ]]; then
    for tool in /opt/gbrain/bin/gbrain /usr/local/bin/git /usr/local/bin/systemctl; do
      [[ -e "$tool" && -w "$tool" ]] && note_degraded "$tool is writable by $AGENT_USER, so the agent could change a program it runs"
    done
  fi
fi

# --- Owner tools ------------------------------------------------------------------
#
# The owner's programs are mounted read-only, which is what makes allowing one
# safe: the agent runs it, and cannot change it.

OWNER_TOOLS="${KATABRAIN_OWNER_TOOLS_DIR:-/opt/owner-tools}"
if [[ -d "$OWNER_TOOLS" ]]; then
  probe="$OWNER_TOOLS/.katabrain-write-probe"
  if ( : > "$probe" ) 2>/dev/null; then
    rm -f "$probe"
    note_degraded "$OWNER_TOOLS is writable from the agent, so a program allowed there can be changed and then run without an approval; mount it read-only (compose.yaml)"
  else
    log "owner tools: $OWNER_TOOLS is read-only"
  fi
fi

# --- Google Workspace ------------------------------------------------------------
#
# AlphaClaw's Gmail, Calendar and Drive run gog, which the image carries; without
# it they fail while Google still shows as connected.

if [[ -f "$OPENCLAW_DIR/gogcli/credentials.json" ]]; then
  if [[ -x /usr/local/bin/gog ]]; then
    log "google: gog is installed"
  else
    note_degraded "Google is connected but gog is missing, so Gmail, Calendar and Drive fail; rebuild the agent: ./kb up"
  fi
fi

# --- openclaw.json reviewed invariants ------------------------------------------
#
# A reviewed value in openclaw.json has no defender. The file is co-owned: the
# owner edits it, AlphaClaw rewrites parts of it, and `channels remove --delete`
# followed by a re-add rebuilds a whole channel block from defaults, silently
# dropping reviewed keys. So this asserts a small table of DECIDED values and
# deliberately does not validate the rest: most of the file is legitimately
# AlphaClaw's, and a check that objects to normal platform behavior gets muted.

CONFIG_FILE="$OPENCLAW_DIR/openclaw.json"

# Channels that must carry the cautious posture: `configWrites: false` (the
# channel cannot write config on its own authority) and an `execApprovals`
# block naming who may approve a command.
read -r -a EXPECTED_CHANNEL_POSTURE <<<"${KATABRAIN_EXPECT_CHANNELS:-telegram}"

# Ids that must stay in `plugins.allow`. When that list is set it is a hard
# gate: an unlisted plugin stays installed and inert while AlphaClaw's UI still
# reports it enabled.
read -r -a EXPECTED_PLUGINS_ALLOW <<<"${KATABRAIN_EXPECT_PLUGINS_ALLOW:-}"

# Official plugins installed on the persistent volume (npm packages, e.g.
# @openclaw/tavily-plugin). They are not in the image, so a replacement volume
# comes up without them.
read -r -a EXPECTED_STATE_DIR_PLUGINS <<<"${KATABRAIN_EXPECT_PLUGINS:-}"

# The pinned voice-transcription model as provider/model, or empty for none.
# Auto-detect keeps transcribing when the pin is lost, which is what makes the
# loss invisible. Since OpenClaw 2026.10.2 the pin is the first audio-capable
# entry in `tools.media.models`.
readonly EXPECTED_AUDIO="${KATABRAIN_EXPECT_AUDIO:-}"

if [[ -f "$CONFIG_FILE" ]]; then
  while IFS=$'\t' read -r verdict message; do
    case "$verdict" in
      DEGRADED) note_degraded "$message" ;;
      INFO)     log "$message" ;;
    esac
    # Process substitution, not a pipe: a pipe would run this loop in a subshell
    # and discard every note_degraded, reporting OK while listing failures.
  done < <(python3 - \
      "$CONFIG_FILE" \
      "${EXPECTED_CHANNEL_POSTURE[*]-}" \
      "${EXPECTED_PLUGINS_ALLOW[*]-}" \
      "$EXPECTED_AUDIO" <<'PY' 2>/dev/null || printf 'DEGRADED\topenclaw.json could not be read or parsed; none of the reviewed invariants were checked this tick\n'
import json, sys

cfg_path, channels_s, allow_s, audio_s = sys.argv[1:5]

def emit(verdict, message):
    print("%s\t%s" % (verdict, message))

try:
    cfg = json.load(open(cfg_path))
except Exception as exc:
    emit("DEGRADED", "openclaw.json is present but not valid JSON (%s); the gateway may be running on a config nobody has read" % exc)
    raise SystemExit(0)

# --- Channel posture ---
configured = cfg.get("channels") or {}
for name in [c for c in channels_s.split() if c]:
    ch = configured.get(name)
    if not isinstance(ch, dict):
        emit("DEGRADED", "channel '%s' is absent from openclaw.json. If it was removed with `channels remove --delete`, re-adding it rebuilds the block from defaults and drops the reviewed keys; check both before assuming it is gone on purpose." % name)
        continue
    if ch.get("configWrites") is not False:
        emit("DEGRADED", "channel '%s' has configWrites=%r, not false; this channel can now write openclaw.json on its own authority." % (name, ch.get("configWrites")))
    approvals = ch.get("execApprovals") or {}
    approvers = approvals.get("approvers") or []
    if not approvals.get("enabled") or not approvers:
        emit("DEGRADED", "channel '%s' has no usable execApprovals (enabled=%r, %d approver(s)); exec approval requests from this channel have no named approver." % (name, approvals.get("enabled"), len(approvers)))
    else:
        emit("INFO", "config: channel %s cautious (configWrites=false, %d approver(s))" % (name, len(approvers)))

# --- Plugin allow gate ---
plugins = cfg.get("plugins") or {}
allow = plugins.get("allow")
expected_allow = [p for p in allow_s.split() if p]
if allow is None:
    emit("INFO", "config: plugins.allow is unset, so no plugin is gated by it")
elif expected_allow:
    missing = [p for p in expected_allow if p not in allow]
    if missing:
        emit("DEGRADED", "plugins.allow is missing %s. With the list set, an unlisted plugin cannot load; it stays installed and inert while any UI that reads config intent still reports it enabled." % ", ".join(sorted(missing)))
    else:
        emit("INFO", "config: plugins.allow carries all %d expected ids" % len(expected_allow))

# --- Audio understanding ---
if audio_s:
    audio_provider, _, audio_model = audio_s.partition("/")
    media = (cfg.get("tools") or {}).get("media") or {}
    audio = media.get("audio")
    if not isinstance(audio, dict):
        emit("DEGRADED", "tools.media.audio is absent; transcription silently reverts to auto-detect. It keeps working, so nothing looks broken, but the provider is no longer pinned.")
    elif audio.get("enabled") is False:
        emit("DEGRADED", "tools.media.audio.enabled is false; inbound voice notes are no longer transcribed.")
    else:
        audio_models = [m for m in media.get("models") or []
                        if isinstance(m, dict) and "audio" in (m.get("capabilities") or [])]
        first = audio_models[0] if audio_models else {}
        got = (first.get("provider"), first.get("model"))
        if got != (audio_provider, audio_model):
            emit("DEGRADED", "the first audio-capable entry in tools.media.models is %r, expected ('%s', '%s'). Selection is no longer pinned and can move when another audio-capable key appears." % (list(got), audio_provider, audio_model))
        else:
            emit("INFO", "config: audio pinned to %s/%s" % (audio_provider, audio_model))
PY
  )

  # --- Official plugins on the persistent volume ---------------------------------
  #
  # Asserted as a path, not via `openclaw plugins inspect`: without the state-dir
  # environment that command resolves to /root/.openclaw and reports `loaded` for
  # an install the gateway cannot see.
  npm_root="$OPENCLAW_DIR/npm/projects"
  for pkg in ${EXPECTED_STATE_DIR_PLUGINS[@]+"${EXPECTED_STATE_DIR_PLUGINS[@]}"}; do
    if compgen -G "$npm_root/*/node_modules/$pkg/package.json" >/dev/null 2>&1; then
      log "config: plugin $pkg present on the persistent volume"
    else
      note_degraded "plugin '$pkg' is not installed under $npm_root. It is not in the image, so a replacement volume comes up without it. Reinstall the release equal to the gateway's OpenClaw version through katabrain-openclaw, which sets ALPHACLAW_ROOT_DIR=/data OPENCLAW_STATE_DIR=/data/.openclaw (a bare openclaw installs under /root, gone on restart): ./kb openclaw plugins install $pkg@<gateway version> --pin"
    fi
  done

  # --- Who last wrote the config --------------------------------------------
  #
  # OpenClaw records every write to openclaw.json in `state/openclaw.sqlite`,
  # table `diagnostic_events`, scope `config-audit`: `config.write` rows from its
  # own writers (argv, `suspicious`) and `config.external` rows for edits by
  # anything else, such as AlphaClaw's UI. Both name the changed paths, never the
  # values. Reported, never asserted: a write is normal, and the value is
  # attribution when something HAS drifted.
  audit_db="$OPENCLAW_DIR/state/openclaw.sqlite"
  if [[ -f "$audit_db" ]]; then
    while IFS=$'\t' read -r verdict message; do
      case "$verdict" in
        DEGRADED) note_degraded "$message" ;;
        INFO)     log "$message" ;;
      esac
    done < <(python3 - "$audit_db" <<'PY' 2>/dev/null || true
import json, sqlite3, sys

db = sqlite3.connect("file:%s?mode=ro" % sys.argv[1], uri=True)
rows = db.execute(
    "SELECT payload_json FROM diagnostic_events WHERE scope = 'config-audit' "
    "ORDER BY created_at, sequence"
).fetchall()

last, suspicious = None, []
for (payload,) in rows:
    try:
        entry = json.loads(payload)
    except Exception:
        continue
    last = entry
    if entry.get("suspicious"):
        suspicious.append(entry)

if last:
    if last.get("event") == "config.external":
        writer = "an external edit (not an OpenClaw command)"
    else:
        writer = " ".join(last.get("argv", [])[1:])[:120] or last.get("origin") or "(no argv recorded)"
    paths = ", ".join(last.get("changedPaths") or [])[:160]
    print("INFO\tconfig: last written %s by %s%s" % (last.get("ts"), writer, "; changed " + paths if paths else ""))
for entry in suspicious[-3:]:
    print("DEGRADED\tconfig-audit flagged a write at %s as suspicious: %s" % (entry.get("ts"), entry.get("suspicious")))
PY
    )
  fi
else
  note_degraded "$CONFIG_FILE is absent; the gateway has no reviewed configuration to run from"
fi

# --- Verdict ----------------------------------------------------------------

if (( ${#degraded[@]} == 0 )); then
  log "OK: sync fresh, $tree_state, nothing unpushed, governing files intact, reviewed config invariants hold"
  exit 0
fi

log "DEGRADED: ${#degraded[@]} condition(s) above need attention"

# --- Alert, if a webhook is configured -------------------------------------------
#
# Optional. KATABRAIN_SELFCHECK_WEBHOOK in /data/.env takes a Discord-compatible
# webhook URL ({"content": ...}). Read with grep rather than by sourcing
# /data/.env, which holds every other credential too.

webhook=""
if [[ -f "$ENV_FILE" ]]; then
  webhook="$(grep -m1 '^KATABRAIN_SELFCHECK_WEBHOOK=' "$ENV_FILE" 2>/dev/null | cut -d= -f2-)"
  webhook="${webhook%\"}"; webhook="${webhook#\"}"
fi

if [[ -n "$webhook" ]]; then
  # Truncated: Discord rejects payloads over 2000 characters, and a rejected
  # alert is a missing alert. The log holds the full detail.
  body="**agent-selfcheck DEGRADED** on \`$(hostname 2>/dev/null || echo unknown)\`"$'\n'
  for finding in "${degraded[@]}"; do
    body+="- ${finding:0:300}"$'\n'
  done
  payload="$(printf '%s' "${body:0:1900}" | python3 -c 'import json,sys; print(json.dumps({"content": sys.stdin.read()}))' 2>/dev/null)"
  if [[ -n "$payload" ]] && curl -sS -m 15 -X POST -H 'Content-Type: application/json' \
       -d "$payload" "$webhook" >/dev/null 2>&1; then
    log "alert sent"
  else
    log "alert could not be delivered; findings above are still valid"
  fi
fi

exit 1

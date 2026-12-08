#!/usr/bin/env bash
#
# Tests for the openclaw.json reviewed-invariants section of
# images/agent/selfcheck.sh.
#
# A check is code. Untested code that runs unattended every hour and cries wolf
# is worse than no check: it gets muted, and the muting is invisible. So the
# section runs against fixtures reproducing real states, including the
# regressions it was written for. Green means it finds the real failures AND
# stays quiet on a healthy config.
#
# Two configurations are exercised: KataBrain's defaults (Telegram only), and a
# fuller deployment (Discord and Telegram, plugin gate, official plugins on the
# volume, a pinned audio model) set through the KATABRAIN_EXPECT_* variables.
#
# Run: tests/agent/selfcheck-invariants.sh

set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/images/agent/selfcheck.sh"
readonly SRC
WORK="$(mktemp -d)"
readonly WORK
trap 'rm -rf "$WORK"' EXIT

failures=0

fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures + 1)); }
pass() { printf 'ok   %s\n' "$*"; }

# The section is extracted rather than sourced whole: selfcheck.sh asserts a git
# checkout, sync freshness and cron plumbing long before reaching this code, none
# of which a fixture can satisfy. Extracting keeps the test honest about what it
# covers — this section only — instead of pretending to exercise the file.
extract_section() {
  sed -n '/^# --- openclaw.json reviewed invariants/,/^# --- Verdict/p' "$SRC" | sed '$d'
}

# A fuller deployment's configuration carrying every reviewed invariant, with
# the audio pin in the tools.media.models shape OpenClaw 2026.10.2 uses.
good_config() {
  cat <<'JSON'
{
  "tools": {
    "media": {
      "audio": {
        "enabled": true,
        "language": "pt",
        "echoTranscript": true
      },
      "models": [{ "provider": "groq", "model": "whisper-large-v3-turbo", "capabilities": ["audio"] }]
    }
  },
  "plugins": {
    "allow": ["discord", "usage-tracker", "browser", "telegram", "groq", "tavily"]
  },
  "channels": {
    "discord": {
      "enabled": true,
      "configWrites": false,
      "execApprovals": { "enabled": true, "approvers": ["100000000000000001"] }
    },
    "telegram": {
      "enabled": true,
      "configWrites": false,
      "execApprovals": { "enabled": true, "approvers": ["1000000001"] }
    }
  }
}
JSON
}

# Builds a fixture state dir. $1 is its name; stdin is the config. Plugin
# directories and an audit log are created unless the name says otherwise.
build_fixture() {
  # Separate declarations on purpose: in `local a="$1" b="$WORK/$a"`, bash
  # declares both names local before assigning, so the second expansion sees an
  # unset `a` and trips `set -u`. Cost twenty minutes the first time.
  local name="$1"
  local dir="$WORK/$name"
  mkdir -p "$dir/logs"
  cat > "$dir/openclaw.json"
  if [[ "$name" != no-plugins* ]]; then
    local pkg
    for pkg in "@openclaw/discord" "@openclaw/groq-provider" "@openclaw/tavily-plugin"; do
      mkdir -p "$dir/npm/projects/x/node_modules/$pkg"
      echo '{"version":"2026.7.1"}' > "$dir/npm/projects/x/node_modules/$pkg/package.json"
    done
  fi
  audit_row "$dir" '{"ts":"2026-08-26T22:14:56.094Z","source":"config-io","event":"config.write","argv":["node","openclaw","plugins","install","npm:@openclaw/groq-provider@2026.7.1"],"suspicious":[]}'
  printf '%s' "$dir"
}

# Appends one config-audit record where OpenClaw 2026.10.2 keeps them: a row of
# state/openclaw.sqlite `diagnostic_events`, scope `config-audit`. Each row is
# stamped one second after the last, so insertion order is audit order.
audit_row() {
  mkdir -p "$1/state"
  python3 - "$1/state/openclaw.sqlite" "$2" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE IF NOT EXISTS diagnostic_events (scope TEXT, event_key TEXT, payload_json TEXT, created_at INTEGER, sequence INTEGER)")
n = db.execute("SELECT COUNT(*) FROM diagnostic_events").fetchone()[0]
db.execute("INSERT INTO diagnostic_events VALUES ('config-audit', ?, ?, ?, ?)", ("k%d" % n, sys.argv[2], 1787000000000 + 1000 * n, n + 1))
db.commit()
PY
}

# Runs the section against a fixture and prints "<count>\n<messages>". Logged
# lines come through prefixed LOG, degraded ones MSG.
run_section() {
  local dir="$1"
  local -a expect=(
    KATABRAIN_EXPECT_CHANNELS="discord telegram"
    KATABRAIN_EXPECT_PLUGINS_ALLOW="discord telegram browser usage-tracker groq tavily"
    KATABRAIN_EXPECT_PLUGINS="@openclaw/discord @openclaw/groq-provider @openclaw/tavily-plugin"
    KATABRAIN_EXPECT_AUDIO="groq/whisper-large-v3-turbo"
  )
  [[ "${DEFAULTS:-0}" == 1 ]] && expect=(KATABRAIN_UNUSED=1)
  env "${expect[@]}" OPENCLAW_DIR="$dir" bash -c '
    set -uo pipefail
    log() { printf "LOG %s\n" "$1"; }
    degraded=()
    note_degraded() { degraded+=("$1"); printf "MSG %s\n" "$1"; }
    source /dev/stdin
    printf "COUNT %d\n" "${#degraded[@]}"
  ' <<<"$(extract_section)"
}

expect_count() {
  local label="$1" dir="$2" want="$3" out got
  out="$(run_section "$dir")"
  got="$(printf '%s' "$out" | sed -n 's/^COUNT //p')"
  if [[ "$got" == "$want" ]]; then
    pass "$label — $got degraded"
  else
    fail "$label — expected $want degraded, got ${got:-<none>}"
    printf '%s\n' "$out" >&2
  fi
}

expect_mentions() {
  local label="$1"
  local dir="$2"
  local needle="$3"
  # Captured before matching, never piped into `grep -q`. Under `set -o
  # pipefail` grep exits at the first match, run_section takes SIGPIPE, and the
  # pipeline reports failure for a needle that WAS found — a false negative in
  # the test for a check whose entire job is avoiding false readings.
  local out
  out="$(run_section "$dir")"
  if printf '%s' "$out" | grep -qF "$needle"; then
    pass "$label — reports \"${needle:0:44}…\""
  else
    fail "$label — no message containing \"$needle\""
  fi
}

# Like expect_mentions, but only for logged (informational) lines.
expect_logged() {
  local label="$1"
  local dir="$2"
  local needle="$3"
  local out
  out="$(run_section "$dir")"
  if printf '%s\n' "$out" | grep '^LOG ' | grep -qF "$needle"; then
    pass "$label — logs \"${needle:0:44}…\""
  else
    fail "$label — no logged line containing \"$needle\""
  fi
}

printf 'syntax\n'
bash -n "$SRC" && pass "selfcheck.sh parses" || fail "selfcheck.sh does not parse"

printf '\nhealthy state\n'
good="$(good_config | build_fixture good)"
expect_count "healthy full configuration" "$good" 0

printf '\nthe two regressions this section exists for\n'

# A real incident: telegram rebuilt from defaults after
# `channels remove --delete`, groq not yet in the allow gate, no tools.media.
r26="$(python3 -c "
import json, sys
c = json.load(sys.stdin)
c['channels']['telegram'] = {'enabled': True, 'dmPolicy': 'pairing', 'groupPolicy': 'allowlist'}
c['plugins']['allow'].remove('groq')
del c['tools']['media']
json.dump(c, sys.stdout)
" < <(good_config) | build_fixture r26)"
expect_count "telegram rebuilt from defaults, groq ungated, media unset" "$r26" 4
expect_mentions "configWrites loss is named" "$r26" "configWrites=None, not false"
expect_mentions "allow-gate loss is named" "$r26" "plugins.allow is missing groq"
expect_mentions "audio unpinning is named" "$r26" "tools.media.audio is absent"

printf '\nindividual failure modes\n'

no_writes="$(python3 -c "
import json, sys
c = json.load(sys.stdin); del c['channels']['telegram']['configWrites']; json.dump(c, sys.stdout)
" < <(good_config) | build_fixture no-writes)"
expect_count "configWrites removed from one channel" "$no_writes" 1

no_approvers="$(python3 -c "
import json, sys
c = json.load(sys.stdin); c['channels']['discord']['execApprovals']['approvers'] = []; json.dump(c, sys.stdout)
" < <(good_config) | build_fixture no-approvers)"
expect_count "execApprovals emptied" "$no_approvers" 1

gone="$(python3 -c "
import json, sys
c = json.load(sys.stdin); del c['channels']['telegram']; json.dump(c, sys.stdout)
" < <(good_config) | build_fixture channel-gone)"
expect_mentions "a deleted channel is distinguished from a loosened one" "$gone" "channels remove --delete"

drifted="$(python3 -c "
import json, sys
c = json.load(sys.stdin)
c['tools']['media']['models'] = [{'provider': 'openai', 'model': 'gpt-4o-transcribe', 'capabilities': ['audio']}]
json.dump(c, sys.stdout)
" < <(good_config) | build_fixture drifted-model)"
expect_count "audio model repointed at another provider" "$drifted" 1

no_plugins="$(good_config | build_fixture no-plugins)"
expect_count "external plugin code missing from the state dir" "$no_plugins" 3
expect_mentions "the remedy goes through kb's openclaw wrapper" "$no_plugins" "./kb openclaw plugins install"

printf '\nunreadable and absent config\n'
mkdir -p "$WORK/malformed/logs"; printf '{ oops' > "$WORK/malformed/openclaw.json"
for pkg in discord groq-provider tavily-plugin; do
  mkdir -p "$WORK/malformed/npm/projects/x/node_modules/@openclaw/$pkg"
  echo '{}' > "$WORK/malformed/npm/projects/x/node_modules/@openclaw/$pkg/package.json"
done
expect_count "malformed config degrades rather than crashing" "$WORK/malformed" 1

mkdir -p "$WORK/absent"
expect_count "absent config degrades exactly once" "$WORK/absent" 1

printf '\nattribution\n'
expect_logged "the last writer is named" "$good" "by openclaw plugins install"
susp="$(good_config | build_fixture suspicious)"
audit_row "$susp" '{"ts":"2026-08-26T23:00:00Z","source":"config-io","event":"config.write","argv":["node","openclaw","config","set","x"],"suspicious":["gatewayMode changed"]}'
expect_mentions "config-audit suspicious writes surface" "$susp" "flagged a write"

# A model switch from AlphaClaw's UI: an external edit, with paths.
ext="$(good_config | build_fixture external)"
audit_row "$ext" '{"ts":"2026-11-20T19:48:42.611Z","source":"config-io","event":"config.external","changedPaths":["agents.defaults.model.primary"]}'
expect_logged "an external edit is named with its paths" "$ext" "an external edit (not an OpenClaw command); changed agents.defaults.model.primary"
expect_count "an external edit alone is not degraded" "$ext" 0

printf '\nKataBrain defaults (Telegram only, nothing else pinned)\n'
minimal="$(python3 -c "
import json, sys
c = json.load(sys.stdin)
del c['channels']['discord']; del c['tools']; c['plugins'] = {}
json.dump(c, sys.stdout)
" < <(good_config) | build_fixture no-plugins-minimal)"
DEFAULTS=1 expect_count "a Telegram-only config with no plugins passes the defaults" "$minimal" 0
loose="$(python3 -c "
import json, sys
c = json.load(sys.stdin); del c['channels']['telegram']['configWrites']; json.dump(c, sys.stdout)
" < <(good_config) | build_fixture defaults-loose)"
DEFAULTS=1 expect_count "the defaults still require the Telegram posture" "$loose" 1

printf '\n'
if (( failures == 0 )); then
  printf 'all checks passed\n'
  exit 0
fi
printf '%d check(s) failed\n' "$failures"
exit 1

#!/usr/bin/env bash
#
# Tests for the exec approval posture section of images/agent/selfcheck.sh.
#
# Since OpenClaw 2026.10.2 the policy lives in `state/openclaw.sqlite`, not
# `exec-approvals.json`; a check still reading the file would report "absent"
# on every healthy run. So the section runs against a healthy policy and
# against each failure it exists to catch, with KataBrain's default allowlist
# expectation and with an extra entry configured.
#
# Run: tests/agent/selfcheck-exec-posture.sh

set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/images/agent/selfcheck.sh"
readonly SRC
WORK="$(mktemp -d)"
readonly WORK
trap 'rm -rf "$WORK"' EXIT

failures=0

fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures + 1)); }
pass() { printf 'ok   %s\n' "$*"; }

# Extracted rather than sourced whole: everything before this section asserts
# live state (a git checkout, sync freshness, cron) that a fixture cannot provide.
extract_section() {
  sed -n '/^# --- Exec approval posture/,/^# --- openclaw.json reviewed invariants/p' "$SRC" | sed '$d'
}

# A healthy policy as OpenClaw 2026.10.2 stores it, socket token omitted, with
# one extra tool allowlisted beside Gbrain.
good_policy() {
  cat <<'JSON'
{
  "version": 1,
  "defaults": { "security": "allowlist", "ask": "on-miss", "askFallback": "deny" },
  "agents": {
    "main": {
      "allowlist": [
        { "id": "a", "pattern": "/opt/gbrain/bin/gbrain" },
        { "id": "b", "pattern": "/usr/local/bin/gog", "source": "allow-always" },
        { "id": "c", "pattern": "=node-command:778710ee6d21e660", "source": "allow-always" }
      ]
    }
  }
}
JSON
}

# Builds a state directory. The policy JSON is read from stdin; empty stdin
# creates the table with no row. The table carries only the two columns the
# section reads, of the real schema's eleven.
build_fixture() {
  local name="$1"
  local dir="$WORK/$name"
  mkdir -p "$dir/state"
  python3 - "$dir/state/openclaw.sqlite" "$(cat)" <<'PY'
import sqlite3, sys
db = sqlite3.connect(sys.argv[1])
db.execute("CREATE TABLE exec_approvals_config (config_key TEXT NOT NULL PRIMARY KEY, raw_json TEXT NOT NULL)")
if sys.argv[2].strip():
    db.execute("INSERT INTO exec_approvals_config VALUES ('current', ?)", (sys.argv[2],))
db.commit()
PY
  printf '%s' "$dir"
}

# Rewrites the healthy policy with a Python expression applied to `d`.
mutate() {
  good_policy | python3 -c "import json,sys; d=json.load(sys.stdin); $1; print(json.dumps(d))"
}

# Runs the section against a fixture and prints "<count>\n<messages>".
run_section() {
  local dir="$1"
  KATABRAIN_EXPECT_EXEC_ALLOWLIST="${ALLOWLIST:-/opt/gbrain/bin/gbrain /usr/local/bin/gog}" \
    KATABRAIN_OWNER_TOOLS_DIR="${OWNER_TOOLS:-$WORK/no-owner-tools}" \
    SYNC_BIN=/usr/local/bin/katabrain-agent-sync GOG_DIR="$WORK/no-gog" \
    OPENCLAW_DIR="$dir" bash -c '
    set -uo pipefail
    log() { :; }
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

# Captured before matching, never piped into `grep -q`: under pipefail, grep
# exiting at the first match makes the pipeline fail for a needle that WAS found.
expect_mentions() {
  local label="$1"
  local dir="$2"
  local needle="$3"
  local out
  out="$(run_section "$dir")"
  if printf '%s' "$out" | grep -qF "$needle"; then
    pass "$label — reports \"${needle:0:44}…\""
  else
    fail "$label — no message containing \"$needle\""
  fi
}

printf 'syntax\n'
if bash -n <(extract_section); then
  pass "extracted section parses"
else
  fail "extracted section does not parse"
fi

printf '\nhealthy\n'
good="$(good_policy | build_fixture good)"
expect_count "healthy policy" "$good" 0

printf '\nmigration\n'
pending="$(good_policy | build_fixture pending)"
good_policy > "$pending/exec-approvals.json"
expect_count "legacy file left beside the database" "$pending" 1
expect_mentions "the remedy is named" "$pending" "openclaw doctor --fix"

expect_count "no state database" "$WORK/nothing" 1
no_row="$(build_fixture no-row </dev/null)"
expect_mentions "table without the policy row" "$no_row" "has no exec approvals row"
garbage="$(printf 'not json' | build_fixture garbage)"
expect_mentions "row that is not JSON" "$garbage" "could not be read"

printf '\nposture\n'
full="$(mutate "d['defaults']['security']='full'" | build_fixture full)"
expect_count "security loosened to full" "$full" 1
prompts_off="$(mutate "d['defaults']['ask']='off'; d['defaults']['askFallback']='allowlist'" | build_fixture prompts-off)"
expect_count "ask off and fallback opened" "$prompts_off" 2

printf '\nallowlist\n'
no_gog="$(mutate "d['agents']['main']['allowlist']=[e for e in d['agents']['main']['allowlist'] if 'gog' not in e['pattern']]" | build_fixture no-gog)"
expect_mentions "gog entry lost" "$no_gog" "missing '/usr/local/bin/gog'"
no_gbrain="$(mutate "d['agents']['main']['allowlist']=[e for e in d['agents']['main']['allowlist'] if 'gbrain' not in e['pattern']]" | build_fixture no-gbrain)"
expect_mentions "Gbrain entry lost" "$no_gbrain" "missing '/opt/gbrain/bin/gbrain'"

printf '\nprograms the agent can rewrite\n'
in_volume="$(mutate "d['agents']['main']['allowlist'].append({'id': 'd', 'pattern': '/data/.local/bin/tvly', 'source': 'allow-always'})" | build_fixture in-volume)"
expect_mentions "an allowed program in the agent's volume" "$in_volume" "is in the agent's own volume"
expect_count "and only that one" "$in_volume" 1
owner_tools="$(mutate "d['agents']['main']['allowlist'].append({'id': 'e', 'pattern': '/opt/owner-tools/market-collect'})" | build_fixture owner-tools)"
expect_count "an owner tool is fine" "$owner_tools" 0
mkdir -p "$WORK/tools-rw" "$WORK/tools-ro"
chmod 0555 "$WORK/tools-ro"
OWNER_TOOLS="$WORK/tools-rw" expect_mentions "a writable owner-tools folder" "$owner_tools" "is writable from the agent"
OWNER_TOOLS="$WORK/tools-ro" expect_count "a read-only owner-tools folder" "$owner_tools" 0
chmod 0755 "$WORK/tools-ro"

printf '\nKataBrain default expectation (Gbrain only)\n'
ALLOWLIST=/opt/gbrain/bin/gbrain expect_count "the default needs only the Gbrain entry" "$no_gog" 0
ALLOWLIST=/opt/gbrain/bin/gbrain expect_mentions "and still requires it" "$no_gbrain" "missing '/opt/gbrain/bin/gbrain'"

printf '\n'
if (( failures == 0 )); then
  printf 'all checks passed\n'
  exit 0
fi
printf '%d check(s) failed\n' "$failures"
exit 1

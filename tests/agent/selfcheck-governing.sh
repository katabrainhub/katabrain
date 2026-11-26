#!/usr/bin/env bash
#
# Tests for the governing-files section of images/agent/selfcheck.sh: a
# container-authored commit to a governing file needs review, unless the
# content is as reviewed but for whitespace (OpenClaw rewrites openclaw.json
# without its final newline on every start).

set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/images/agent/selfcheck.sh"
readonly SRC
WORK="$(mktemp -d)"
readonly WORK
trap 'rm -rf "$WORK"' EXIT

failures=0

fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures + 1)); }
pass() { printf 'ok   %s\n' "$*"; }

# Extracted rather than sourced whole, as in selfcheck-invariants.sh.
extract_section() {
  sed -n '/^# --- Governing files/,/^# --- Thin client/p' "$SRC" | sed '$d'
}

run_section() {
  {
    printf 'OPENCLAW_DIR=%q\nGOVERNING_BASELINE=%q\nAGENT_AUTHOR="AlphaClaw Agent"\n' "$WORK/oc" "$(cat "$WORK/oc/.governing-baseline")"
    printf 'GOVERNING_PATHS=(workspace/AGENTS.md openclaw.json)\n'
    printf 'degraded=()\nlog() { printf "LOG %%s\\n" "$*"; }\nnote_degraded() { degraded+=("$1"); printf "DEGRADED %%s\\n" "$1"; }\n'
    extract_section
  } > "$WORK/section.sh"
  bash "$WORK/section.sh" 2>&1
}

agent_commit() { git -C "$WORK/oc" -c user.name="AlphaClaw Agent" -c user.email=agent@example.test commit -q -am "$1"; }

git init -q -b main "$WORK/oc" 2>/dev/null || { git init -q "$WORK/oc" && git -C "$WORK/oc" checkout -q -b main; }
mkdir -p "$WORK/oc/workspace"
printf '# Agents\n' > "$WORK/oc/workspace/AGENTS.md"
printf '{\n  "a": 1\n}\n' > "$WORK/oc/openclaw.json"
git -C "$WORK/oc" add -A && git -C "$WORK/oc" -c user.name=kb -c user.email=kb@example.test commit -q -m reviewed
git -C "$WORK/oc" rev-parse --short HEAD > "$WORK/oc/.governing-baseline"

out="$(run_section)"
if grep -q DEGRADED <<<"$out"; then fail "a reviewed tree needed review: $out"; fi
[[ $failures -eq 0 ]] && pass "nothing to review at the reviewed head"

# OpenClaw drops the final newline on start; the hourly sync commits it.
printf '{\n  "a": 1\n}' > "$WORK/oc/openclaw.json"
agent_commit "Auto-commit hourly sync"
out="$(run_section)"
if grep -q DEGRADED <<<"$out"; then fail "a newline-only commit needed review: $out"; fi
grep -q 'change only whitespace; the content is as reviewed' <<<"$out" || fail "the whitespace-only commit was not named: $out"
[[ $failures -eq 0 ]] && pass "a commit that changes only whitespace needs no review"

# A real change after it.
printf '{\n  "a": 2\n}' > "$WORK/oc/openclaw.json"
agent_commit "Auto-commit hourly sync"
out="$(run_section)"
grep -q 'DEGRADED 2 container-authored commit(s) since' <<<"$out" || fail "a real change did not need review: $out"
[[ $failures -eq 0 ]] && pass "a real change needs review, with every commit since the reviewed head"

# Changed and changed back: the content is as reviewed again.
printf '{\n  "a": 1\n}\n' > "$WORK/oc/openclaw.json"
agent_commit "Auto-commit hourly sync"
out="$(run_section)"
if grep -q DEGRADED <<<"$out"; then fail "a change undone needed review: $out"; fi
[[ $failures -eq 0 ]] && pass "a change undone before review needs none"

if (( failures )); then exit 1; fi
echo "all agent governing-file checks passed"

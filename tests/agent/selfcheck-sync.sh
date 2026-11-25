#!/usr/bin/env bash
#
# Tests for the durability section of images/agent/selfcheck.sh: an
# uncommitted change made since the sync's last pull waits for the next tick
# and is no finding; one older than that pull is one the sync passed over.

set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/images/agent/selfcheck.sh"
readonly SRC
WORK="$(mktemp -d)"
readonly WORK
trap 'rm -rf "$WORK"' EXIT

failures=0

fail() { printf 'FAIL: %s\n' "$*" >&2; failures=$((failures + 1)); }
pass() { printf 'ok   %s\n' "$*"; }

# Extracted rather than sourced whole, as in selfcheck-invariants.sh: the
# rest of the file needs a real deployment.
extract_section() {
  sed -n '/^# --- Durability/,/^# --- Governing files/p' "$SRC" | sed '$d'
}

# run_section <fetched_at> [had_fetch_head]: the section against $WORK/oc,
# printing its log and its findings.
run_section() {
  {
    printf 'OPENCLAW_DIR=%q\nfetched_at=%s\nhad_fetch_head=%s\n' "$WORK/oc" "$1" "${2:-1}"
    printf 'degraded=()\nlog() { printf "LOG %%s\\n" "$*"; }\nnote_degraded() { degraded+=("$1"); printf "DEGRADED %%s\\n" "$1"; }\n'
    extract_section
    printf 'printf "STATE %%s\\n" "$tree_state"\n'
  } > "$WORK/section.sh"
  bash "$WORK/section.sh" 2>&1
}

git init -q -b main "$WORK/oc" 2>/dev/null || { git init -q "$WORK/oc" && git -C "$WORK/oc" checkout -q -b main; }
git -C "$WORK/oc" -c user.name=t -c user.email=t@example.test commit -q --allow-empty -m init
mkdir -p "$WORK/oc/workspace/memory/dreaming"

out="$(run_section "$(date +%s)")"
grep -q 'STATE tree clean' <<<"$out" && ! grep -q DEGRADED <<<"$out" || fail "a clean tree was reported: $out"
[[ $failures -eq 0 ]] && pass "a clean tree is clean"

# OpenClaw's overnight notes, written after the last pull.
pulled_at=$(( $(date +%s) - 600 ))
printf 'rem\n' > "$WORK/oc/workspace/memory/dreaming/2026-11-24.md"
out="$(run_section "$pulled_at")"
if grep -q DEGRADED <<<"$out"; then fail "a change since the last pull was a finding: $out"; fi
grep -q 'STATE 1 change(s) waiting for the next sync' <<<"$out" || fail "the waiting change was not named: $out"
grep -q 'dirty, for the next tick: ?? workspace/memory/dreaming/2026-11-24.md' <<<"$out" ||
  fail "the waiting file was not logged: $out"
[[ $failures -eq 0 ]] && pass "a change made since the last pull waits for the next tick"

# The same file, but the sync has pulled since and left it.
out="$(run_section $(( $(date +%s) + 5 )))"
grep -q 'DEGRADED 1 uncommitted change(s) are older than the sync' <<<"$out" || fail "a passed-over change was not a finding: $out"
grep -q 'STATE tree dirty' <<<"$out" || fail "a passed-over change left the tree called clean: $out"
[[ $failures -eq 0 ]] && pass "a change the sync passed over is a finding"

# No pull ever: every change is one no sync will take.
out="$(run_section 0 0)"
grep -q 'DEGRADED 1 uncommitted change(s)' <<<"$out" || fail "a change with no pull ever was not a finding: $out"
[[ $failures -eq 0 ]] && pass "without any pull, an uncommitted change is a finding"

if (( failures )); then exit 1; fi
echo "all agent sync checks passed"

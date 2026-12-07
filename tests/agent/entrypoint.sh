#!/usr/bin/env bash
#
# Tests for images/agent/entrypoint.sh: it installs the hourly cron entries,
# hands the selfcheck's configuration to cron (which does not inherit the
# container environment), refuses values cron cannot carry, onboards an empty
# volume (and stops when that fails), applies the cautious exec policy, runs
# the boot check without failing the boot, and execs the command.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

# A selfcheck stub that records its arguments and reports DEGRADED.
cat > "$work/selfcheck" <<'STUB'
#!/usr/bin/env bash
echo "stub selfcheck $*"
exit 1
STUB
chmod +x "$work/selfcheck"

# Stubs for the sync, the onboarding and the openclaw wrapper, recording calls.
for stub in sync onboard openclaw; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/calls"\n' "$stub" "$work" > "$work/$stub"
  chmod +x "$work/$stub"
done
# The onboarding stub writes the marker, as the real one does at its end.
cat >> "$work/onboard" <<STUB
mkdir -p "$work/data/.openclaw" && echo '{}' > "$work/data/.openclaw/openclaw.json" && : > "$work/data/.openclaw/.katabrain-onboarded"
STUB

run() {
  env -i PATH="$PATH" HOME="$work" KATABRAIN_LIB_DIR="$root/images/shared" KATABRAIN_SECRETS_DIR="$work/no-secrets" \
    KATABRAIN_SELFCHECK_BIN="$work/selfcheck" \
    KATABRAIN_CRON_FILE="$work/cron" \
    KATABRAIN_SYNC_CRON_FILE="$work/sync-cron" \
    KATABRAIN_SYNC_LOG="$work/sync.log" \
    KATABRAIN_DATA_DIR="$work/data" \
    KATABRAIN_SELFCHECK_LOG="$work/selfcheck.log" \
    KATABRAIN_SYNC_BIN="$work/sync" KATABRAIN_ONBOARD_BIN="$work/onboard" KATABRAIN_OPENCLAW_BIN="$work/openclaw" \
    KATABRAIN_GATEWAY_COMMAND="${GATEWAY_COMMAND:-echo command-ran}" \
    "$@"
}

out="$(run GBRAIN_VERSION=0.0.0-test KATABRAIN_AGENT_REPO=owner/agent-workspace \
  KATABRAIN_EXPECT_CHANNELS="discord telegram" \
  KATABRAIN_EXPECT_EXEC_ALLOWLIST="/opt/gbrain/bin/gbrain /usr/local/bin/gog|needs-arg" \
  KATABRAIN_EXPECT_AUDIO='groq/whisper; touch /tmp/pwned' \
  UNRELATED_SECRET=do-not-copy \
  bash "$root/images/agent/entrypoint.sh" echo command-ran 2>&1)"

grep -q 'command-ran' <<<"$out" || die "the command was not exec'd: $out"
grep -q 'boot self-check: DEGRADED' <<<"$out" || die "a degraded boot check must be reported and ignored"
grep -q 'stub selfcheck --boot' "$work/selfcheck.log" || die "the boot check did not run with --boot"
ok "boot check runs with --boot, is logged, and never blocks the command"

grep -qx '30 \* \* \* \* agent '"$work"'/selfcheck >> '"$work"'/selfcheck.log 2>&1' "$work/cron" ||
  die "hourly entry missing: $(cat "$work/cron")"
grep -qx 'GBRAIN_VERSION=0.0.0-test' "$work/cron" || die "GBRAIN_VERSION not handed to cron"
grep -qx 'KATABRAIN_EXPECT_CHANNELS=discord telegram' "$work/cron" || die "expectations not handed to cron"
grep -qx 'KATABRAIN_EXPECT_EXEC_ALLOWLIST=/opt/gbrain/bin/gbrain /usr/local/bin/gog|needs-arg' "$work/cron" ||
  die "allowlist expectation not handed to cron"
ok "the selfcheck's configuration reaches cron"

if grep -q 'KATABRAIN_EXPECT_AUDIO' "$work/cron"; then die "an unsafe value reached the cron file"; fi
grep -q 'KATABRAIN_EXPECT_AUDIO has characters cron cannot carry' <<<"$out" || die "the unsafe value was not reported"
if grep -q 'UNRELATED_SECRET' "$work/cron"; then die "an unrelated variable reached the cron file"; fi
ok "unsafe values and unrelated variables stay out of the cron file"

# cron may reject a whole file over one malformed line, so every line must be an
# assignment or a schedule.
if grep -vE '^[A-Z_]+=|^30 \* \* \* \* agent ' "$work/cron"; then
  die "the cron file has a line that is neither an assignment nor the schedule"
fi
ok "every cron line is an assignment or the schedule"

# The workspace sync runs hourly as the agent user, with the repository in its
# environment.
grep -qx '0 \* \* \* \* agent '"$work"'/sync >> '"$work"'/sync.log 2>&1' "$work/sync-cron" ||
  die "the workspace sync entry is wrong: $(cat "$work/sync-cron" 2>/dev/null)"
grep -qx "KATABRAIN_AGENT_REPO=owner/agent-workspace" "$work/sync-cron" || die "the sync entry lacks KATABRAIN_AGENT_REPO"
if grep -vE '^[A-Z_]+=|^0 \* \* \* \* agent ' "$work/sync-cron"; then
  die "the sync cron file has a line that is neither an assignment nor the schedule"
fi
ok "the workspace sync runs hourly as the agent user, with its repository"

# An empty volume is onboarded before the command, then the policy applied.
grep -qx 'onboard ' "$work/calls" || die "an empty volume was not onboarded: $(cat "$work/calls")"
grep -qx 'openclaw exec-policy preset cautious' "$work/calls" || die "the cautious exec policy was not applied: $(cat "$work/calls")"
[[ "$(grep -n 'onboard' "$work/calls" | cut -d: -f1)" -lt "$(grep -n 'exec-policy' "$work/calls" | cut -d: -f1)" ]] ||
  die "the policy was applied before onboarding"
ok "an empty volume is onboarded, then the cautious exec policy applied"

: > "$work/calls"
run GBRAIN_VERSION=0.0.0-test bash "$root/images/agent/entrypoint.sh" echo command-ran >/dev/null 2>&1
if grep -q '^onboard' "$work/calls"; then die "an onboarded volume was onboarded again"; fi
grep -qx 'openclaw exec-policy preset cautious' "$work/calls" || die "the policy is not applied on every boot"
ok "an onboarded volume is left as it is; the policy is applied on every boot"

# Another command (a debugging shell) starts without either.
: > "$work/calls"
rm -f "$work/data/.openclaw/.katabrain-onboarded"
run GBRAIN_VERSION=0.0.0-test bash "$root/images/agent/entrypoint.sh" true >/dev/null 2>&1
[[ ! -s "$work/calls" ]] || die "a command other than the gateway onboarded or applied the policy: $(cat "$work/calls")"
ok "another command starts without onboarding or the policy"

# A failed onboarding stops the boot: the gateway cannot start without it.
rm -f "$work/data/.openclaw/.katabrain-onboarded"
printf '#!/usr/bin/env bash\necho "onboarding broke" >&2\nexit 1\n' > "$work/onboard"
rc=0
out="$(run GBRAIN_VERSION=0.0.0-test bash "$root/images/agent/entrypoint.sh" echo command-ran 2>&1)" || rc=$?
(( rc != 0 )) || die "a failed onboarding let the boot continue"
if grep -q 'command-ran' <<<"$out"; then die "the command ran after a failed onboarding"; fi
ok "a failed onboarding stops the boot before the command"

echo "all entrypoint checks passed"

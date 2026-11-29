#!/usr/bin/env bash
#
# Tests for images/agent/entrypoint.sh: it installs the hourly cron entry, hands
# the selfcheck's configuration to cron (which does not inherit the container
# environment), refuses values cron cannot carry, runs the boot check without
# failing the boot, and execs the command.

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

run() {
  env -i PATH="$PATH" HOME="$work" KATABRAIN_LIB_DIR="$root/images/shared" KATABRAIN_SECRETS_DIR="$work/no-secrets" \
    KATABRAIN_SELFCHECK_BIN="$work/selfcheck" \
    KATABRAIN_CRON_FILE="$work/cron" \
    KATABRAIN_SYNC_CRON_FILE="$work/sync-cron" \
    KATABRAIN_SYNC_LOG="$work/sync.log" \
    KATABRAIN_DATA_DIR="$work/data" \
    KATABRAIN_SELFCHECK_LOG="$work/selfcheck.log" \
    "$@"
}

out="$(run GBRAIN_VERSION=0.0.0-test \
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

# The workspace sync, which AlphaClaw would install as root, runs as the agent
# user, with ALPHACLAW_ROOT_DIR in its environment, on AlphaClaw's schedule.
grep -qx '0 \* \* \* \* agent bash "'"$work"'/data/.openclaw/.alphaclaw/hourly-git-sync.sh" >> '"$work"'/sync.log 2>&1' "$work/sync-cron" ||
  die "the workspace sync entry is wrong: $(cat "$work/sync-cron" 2>/dev/null)"
grep -qx "ALPHACLAW_ROOT_DIR=$work/data" "$work/sync-cron" || die "the sync entry lacks ALPHACLAW_ROOT_DIR"
mkdir -p "$work/data/.openclaw/cron"
printf '{"enabled": true, "schedule": "15 */2 * * *"}\n' > "$work/data/.openclaw/cron/system-sync.json"
run GBRAIN_VERSION=0.0.0-test bash "$root/images/agent/entrypoint.sh" true >/dev/null 2>&1
grep -q '^15 \*/2 \* \* \* agent bash ' "$work/sync-cron" || die "the schedule in AlphaClaw's config was not used: $(tail -1 "$work/sync-cron")"
printf '{"enabled": false}\n' > "$work/data/.openclaw/cron/system-sync.json"
run GBRAIN_VERSION=0.0.0-test bash "$root/images/agent/entrypoint.sh" true >/dev/null 2>&1
[[ ! -e "$work/sync-cron" ]] || die "a disabled sync kept its cron entry"
ok "the workspace sync runs as the agent user, on AlphaClaw's schedule, and not at all when disabled"

echo "all entrypoint checks passed"

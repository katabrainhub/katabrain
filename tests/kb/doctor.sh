#!/usr/bin/env bash
#
# kb doctor against the stubs: a healthy instance passes; a stopped service, an
# image or a plugin that drifted from versions.env, a degraded self-check and a
# terminal left on another release are each reported with their fix; --fix
# applies the fixes kb owns (refresh, backup, restore --test) and checks again.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
stubs="$root/tests/kb/stubs"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

export STUB_DIR="$work/stub"
mkdir -p "$STUB_DIR" "$work/bin" "$work/home"
# shellcheck source=../../versions.env
source "$root/versions.env"

readonly PAT="github_pat_TESTONLY0000000000000000000000"
readonly OPENAI="sk-proj-TESTONLY000000000000000000"
readonly ANTHROPIC="sk-ant-api03-TESTONLY000000000000000"
readonly BOT="123456789:TESTONLY_telegram_token_000000000000"
readonly AGENT_PAT="github_pat_TESTONLY1111111111111111111111"

# launchd and systemd record instead of acting.
for tool in launchctl systemctl; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/scheduler.log"\n' "$tool" "$STUB_DIR" > "$work/bin/$tool"
  chmod +x "$work/bin/$tool"
done

kb() {
  env NO_COLOR=1 PATH="$work/bin:$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" \
    KATABRAIN_INSTANCE=kbdoctor KATABRAIN_CONFIG_DIR="$work/config" \
    KATABRAIN_KEYSTORE=keychain KATABRAIN_SECURITY_BIN="$stubs/security" \
    KATABRAIN_CURL_BIN="$stubs/curl" KATABRAIN_DOCKER_BIN="$stubs/docker" \
    KATABRAIN_PORT=3999 KATABRAIN_AGENT_PORT=3998 \
    KATABRAIN_CLAUDE_SKILLS_DIR="$work/skills/claude" \
    "$root/kb" "$@"
}
line() { grep -E "^  (OK|WARN|FAIL) +.*$1" <<<"$out" || die "doctor did not report '$1': $out"; }

printf '%s\n' you/knowledge main "$PAT" "$OPENAI" "$ANTHROPIC" "$BOT" you/agent-workspace "$AGENT_PAT" "" |
  kb setup >/dev/null 2>&1 || die "setup failed"
printf 'KATABRAIN_TELEGRAM_CHAT_ID=42\n' >> "$work/config/settings.env"
kb client add claude-code >/dev/null 2>&1 || die "client add failed"
mkdir -p "$STUB_DIR/vol/kbdoctor_gbrain-data" "$STUB_DIR/vol/kbdoctor_agent-data/.openclaw"
printf '{}\n' > "$STUB_DIR/vol/kbdoctor_agent-data/.openclaw/openclaw.json"

# --- a fresh instance -------------------------------------------------------------------

out="$(kb doctor 2>&1)" || die "doctor failed on a healthy instance: $out"
line 'gbrain running \(healthy\)' | grep -q '^  OK' || die "the brain is not OK"
line 'agent running' | grep -q '^  OK' || die "the agent is not OK"
line "brain: Gbrain $GBRAIN_VERSION" >/dev/null
line "agent: OpenClaw $OPENCLAW_VERSION" >/dev/null
line "agent: the gateway and its channels are ready" >/dev/null
line "every official OpenClaw plugin at $OPENCLAW_VERSION" >/dev/null
line 'managed persistence active' >/dev/null
line 'claude-code up to date' >/dev/null
line 'no backup yet' | grep -q '^  WARN' || die "a missing backup is not a warning"
grep -q 'kb can fix: backup · restore-test' <<<"$out" || die "doctor did not offer its fixes: $out"
grep -q 'Next: ./kb doctor --fix' <<<"$out" || die "doctor must point at --fix"
ok "a healthy instance passes, with the missing backup offered as a fix"

# --- findings ------------------------------------------------------------------------------

printf 'exited' > "$STUB_DIR/status.kbdoctor-gbrain-1"; : > "$STUB_DIR/health.kbdoctor-gbrain-1"
out="$(kb doctor 2>&1)" && die "doctor passed with the brain stopped"
line 'gbrain is exited' | grep -q '^  FAIL' || die "a stopped brain is not a failure"
grep -q 'kb can fix: up' <<<"$out" || die "a stopped brain did not offer kb up: $out"
if grep -q 'Drift from the pins' <<<"$out"; then die "doctor kept checking a stopped brain"; fi
rm -f "$STUB_DIR/status.kbdoctor-gbrain-1" "$STUB_DIR/health.kbdoctor-gbrain-1"
ok "a stopped service fails, with kb up as the fix"

printf 'katabrain-local/gbrain:0.59.0.0\n' > "$STUB_DIR/image.kbdoctor-gbrain-1"
printf 'openclaw %s\nplugin @openclaw/telegram %s\nplugin @openclaw/groq-provider 2026.11.1\n' \
  "$OPENCLAW_VERSION" "$OPENCLAW_VERSION" > "$STUB_DIR/agent-versions"
printf '{"ready":false,"coreReady":true,"failing":["telegram"]}' > "$STUB_DIR/readyz"
printf '[gbrain-selfcheck] DEGRADED: 2 commit(s) not pushed\n[gbrain-selfcheck] DEGRADED: 1 condition(s) above need attention\n' \
  > "$STUB_DIR/brain-selfcheck"
out="$(kb doctor 2>&1)" && die "doctor passed with a drifted image"
line 'the brain runs katabrain-local/gbrain:0.59.0.0' | grep -q '^  FAIL' || die "image drift is not a failure"
line "plugin @openclaw/groq-provider is 2026.11.1, not the gateway's $OPENCLAW_VERSION" | grep -q '^  WARN' ||
  die "plugin drift is not a warning"
grep -q "kb openclaw plugins install @openclaw/groq-provider@$OPENCLAW_VERSION --pin --force --no-enable" <<<"$out" ||
  die "plugin drift did not say how to pin it back: $out"
line 'self-check: 2 commit\(s\) not pushed' | grep -q '^  WARN' || die "the self-check finding was not relayed"
line 'the gateway is not ready; failing: telegram' | grep -q '^  WARN' || die "a channel that cannot connect is not a warning"
if grep -q 'condition(s) above need attention' <<<"$out"; then die "the self-check's summary line was relayed as a finding"; fi
rm -f "$STUB_DIR/image.kbdoctor-gbrain-1" "$STUB_DIR/agent-versions" "$STUB_DIR/brain-selfcheck" "$STUB_DIR/readyz"
ok "a drifted image fails, a drifted plugin and a degraded self-check warn, each with its fix"


client_env="$work/config/clients/claude-code/client.env"
sed -i.bak 's#^KATABRAIN_CLIENT_IMAGE=.*#KATABRAIN_CLIENT_IMAGE=katabrain-local/gbrain:0.59.0.0#' "$client_env" && rm -f "$client_env.bak"
printf '# an older launcher\n' >> "$work/skills/claude/katabrain-memory/scripts/gbrain"
out="$(kb doctor 2>&1)" || true
line 'claude-code runs katabrain-local/gbrain:0.59.0.0' | grep -q '^  WARN' || die "a stale terminal is not a warning"
grep -q 'kb can fix: refresh · backup · restore-test' <<<"$out" || die "a stale terminal did not offer refresh: $out"
ok "a terminal left on another release is offered a refresh"

# --- --fix ---------------------------------------------------------------------------------

: > "$STUB_DIR/argv.log"
out="$(kb doctor --fix 2>&1)" || die "doctor --fix did not end clean: $out"
grep -qx "KATABRAIN_CLIENT_IMAGE=katabrain-local/gbrain:$GBRAIN_VERSION" "$client_env" || die "refresh left the old image"
cmp -s "$root/clients/katabrain-memory/scripts/gbrain" "$work/skills/claude/katabrain-memory/scripts/gbrain" ||
  die "refresh left the old launcher"
[[ -n "$(find "$work/config/backups" -name '*.kbbackup' 2>/dev/null)" ]] || die "--fix took no backup"
[[ -f "$work/config/restore.tested" ]] || die "--fix did not prove the backup restores: $out"
grep -q 'compose .*kbdoctor-restoretest.* down --volumes\|compose .*down --volumes' "$STUB_DIR/argv.log" ||
  die "the throwaway brain was not removed"
checked_again="$(sed -n '/Checking again/,$p' <<<"$out")"
out="$checked_again"
line 'claude-code up to date' >/dev/null
line 'last backup 0 hours ago' >/dev/null
if grep -q 'FAIL\|kb can fix' <<<"$checked_again"; then die "--fix left something to fix: $checked_again"; fi
ok "--fix refreshes the terminal, takes a backup, proves it restores, and checks again"

touch "$STUB_DIR/relocated"
out="$(kb doctor 2>&1)" && die "doctor passed with a re-created checkout"
line 'its checkout was re-created' | grep -q '^  FAIL' || die "a re-created checkout is not a failure: $out"
grep -q 'kb can fix: restamp' <<<"$out" || die "a re-created checkout did not offer the re-stamp: $out"
: > "$STUB_DIR/restamped"
out="$(kb doctor --fix 2>&1)" || die "doctor --fix did not re-stamp: $out"
[[ -s "$STUB_DIR/restamped" && ! -f "$STUB_DIR/relocated" ]] || die "--fix did not run gbrain-restamp: $out"
ok "a re-created checkout fails, and --fix re-stamps it"

echo "all doctor checks passed"

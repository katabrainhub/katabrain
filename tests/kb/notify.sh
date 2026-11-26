#!/usr/bin/env bash
#
# kb notify against the stubs: the summary reads the brain and the agent; the
# alerts are silent when all is well, name what needs attention, warn before
# a GitHub token expires, reach Telegram through the bot without the token on
# a command line, and are not repeated every half hour.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
stubs="$root/tests/kb/stubs"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

export STUB_DIR="$work/stub"
mkdir -p "$STUB_DIR"

readonly PAT="github_pat_TESTONLY0000000000000000000000"
readonly BOT="123456789:TESTONLY_telegram_token_000000000000"
readonly AGENT_PAT="github_pat_TESTONLY1111111111111111111111"

kb() {
  env NO_COLOR=1 KATABRAIN_INSTANCE=kbnotify KATABRAIN_CONFIG_DIR="$work/config" \
    KATABRAIN_KEYSTORE=keychain KATABRAIN_SECURITY_BIN="$stubs/security" \
    KATABRAIN_CURL_BIN="$stubs/curl" KATABRAIN_DOCKER_BIN="$stubs/docker" \
    KATABRAIN_PORT=3999 KATABRAIN_AGENT_PORT=3998 \
    "$root/kb" "$@"
}

# An instance with the agent, set up and paired.
printf '%s\n' you/knowledge main "$PAT" sk-proj-TESTONLY000000000000000000 sk-ant-api03-TESTONLY000000000000000 \
  "$BOT" you/agent-workspace "$AGENT_PAT" "" | kb setup >/dev/null 2>&1 || die "setup failed"
printf 'KATABRAIN_TELEGRAM_CHAT_ID=4242\n' >> "$work/config/settings.env"

out="$(kb notify summary --print 2>&1)" || die "summary failed: $out"
for want in "Brain: 12 pages, 100% embedded, health score 60." "Dream cycle: last pass" \
    "Persistence: pages are committed and pushed to you/knowledge." "Agent: running, self-check clear."; do
  grep -qF "$want" <<<"$out" || die "the summary lacks '$want': $out"
done
if grep -q 'Needs you' <<<"$out"; then die "a healthy summary asked for attention: $out"; fi
ok "the summary reports the brain, the dream cycle, persistence and the agent"

out="$(kb notify alerts --print 2>&1)" || die "alerts failed: $out"
[[ "$out" == "nothing needs you" ]] || die "alerts spoke up while all is well: $out"
kb notify alerts >/dev/null 2>&1 || die "silent alerts failed"
[[ ! -f "$STUB_DIR/telegram-sent" ]] || die "alerts sent a message while all is well"
ok "alerts are silent while all is well"

# The model provider refusing for billing stops the agent; only its log says so.
printf '%s\n' '[gateway] ⚠️ anthropic (claude-sonnet-5-5) returned a billing error — check your account' \
  > "$STUB_DIR/logs.kbnotify-agent-1"
out="$(kb notify alerts --print 2>&1)" || die "alerts failed: $out"
grep -q "The agent's model provider (anthropic) refused for billing" <<<"$out" || die "a billing refusal raised no alert: $out"
# Nothing calls the model afterwards: the log goes quiet, the credit is still gone.
rm -f "$STUB_DIR/logs.kbnotify-agent-1"
out="$(kb notify alerts --print 2>&1)" || die "alerts failed: $out"
grep -q "refused for billing" <<<"$out" || die "the refusal was forgotten once the log went quiet: $out"
printf '%s\n' '[gateway] [model-fetch] response provider=openai api=openai-embeddings model=text-embedding-3-small status=200' \
  > "$STUB_DIR/logs.kbnotify-agent-1"
out="$(kb notify alerts --print 2>&1)" || die "alerts failed: $out"
grep -q "refused for billing" <<<"$out" || die "another provider's answer cleared the refusal: $out"
printf '%s\n' '[gateway] [model-fetch] response provider=anthropic api=anthropic-messages model=claude-sonnet-5-5 status=200' \
  > "$STUB_DIR/logs.kbnotify-agent-1"
out="$(kb notify alerts --print 2>&1)" || die "alerts failed: $out"
if grep -q "refused for billing" <<<"$out"; then die "the provider answering again did not clear the refusal: $out"; fi
rm -f "$STUB_DIR/logs.kbnotify-agent-1"
ok "a billing refusal is an alert until that provider answers again"

printf 'today 1.20 yesterday 13.64\n' > "$STUB_DIR/spend"
out="$(kb notify summary --print 2>&1)" || die "summary failed: $out"
grep -qF 'Agent model spend: $13.64 yesterday, $1.20 today so far.' <<<"$out" || die "the summary did not show the spend: $out"
if grep -q 'model spend today passed' <<<"$out"; then die "spend under the limit raised an alert: $out"; fi
printf 'today 6.10 yesterday 13.64\n' > "$STUB_DIR/spend"
out="$(kb notify alerts --print 2>&1)" || die "alerts failed: $out"
grep -qF 'model spend today passed $5' <<<"$out" || die "spend over the limit raised no alert: $out"
rm -f "$STUB_DIR/spend"
out="$(kb notify summary --print 2>&1)" || die "summary failed: $out"
if grep -q 'model spend' <<<"$out"; then die "spend was shown without the agent reporting any: $out"; fi
ok "the agent's model spend is in the summary, and past the daily limit it is an alert"

printf '73.03%%\n' > "$STUB_DIR/mem.kbnotify-agent-1"
out="$(kb notify alerts --print 2>&1)" || die "alerts failed: $out"
if grep -q 'of its memory limit' <<<"$out"; then die "an agent within its memory raised an alert: $out"; fi
printf '91.40%%\n' > "$STUB_DIR/mem.kbnotify-agent-1"
out="$(kb notify alerts --print 2>&1)" || die "alerts failed: $out"
grep -q 'The agent uses 91% of its memory limit' <<<"$out" || die "an agent near its memory limit raised no alert: $out"
rm -f "$STUB_DIR/mem.kbnotify-agent-1"
ok "an agent near its memory limit is an alert"

printf '[gbrain-selfcheck] DEGRADED: source default: 2 commit(s) on main have not reached origin/main\n' > "$STUB_DIR/brain-selfcheck"
printf '%s\n' pages=12 embedded=97 score=55 maintenance=warn maintenance_at=2026-01-30T05:00:00.000Z \
  "maintenance_message=Brain-wide maintenance has not completed a pass in 26 hours." wedged=false persistence=true parked=1 \
  > "$STUB_DIR/brain-facts"
expiry="$(date -v+5d +%F 2>/dev/null || date -d '+5 days' +%F)"
: > "$STUB_DIR/argv.log"
STUB_TOKEN_EXPIRY="$expiry" kb notify alerts >/dev/null 2>&1 || die "alerts failed"
sent="$(cat "$STUB_DIR/telegram-sent")"
for want in "--- 4242" "needs you:" "Dream cycle is warn: Brain-wide maintenance has not completed a pass in 26 hours." \
    "1 group(s) of page pushes are parked" "Brain self-check: source default: 2 commit(s) on main have not reached origin/main" \
    "The github-pat token expires in "; do
  grep -qF -- "$want" <<<"$sent" || die "the alert lacks '$want': $sent"
done
if grep -Fq -- "$BOT" "$STUB_DIR/argv.log"; then die "the bot token reached a command line"; fi
ok "alerts name each problem, warn before a token expires, and reach Telegram with the token off the command line"

before="$(grep -c '^--- ' "$STUB_DIR/telegram-sent")"
STUB_TOKEN_EXPIRY="$expiry" kb notify alerts >/dev/null 2>&1 || die "alerts failed"
[[ "$(grep -c '^--- ' "$STUB_DIR/telegram-sent")" == "$before" ]] || die "the same alerts were sent again within 12 hours"
rm -f "$STUB_DIR/brain-selfcheck"
STUB_TOKEN_EXPIRY="$expiry" kb notify alerts >/dev/null 2>&1 || die "alerts failed"
[[ "$(grep -c '^--- ' "$STUB_DIR/telegram-sent")" == $(( before + 1 )) ]] || die "changed alerts were not sent"
ok "the same alerts are not repeated within 12 hours; changed ones are"

STUB_RUNNING=false kb notify summary --print > "$work/down" 2>&1 || true
grep -q 'The brain is not running. Start it with: ./kb up' "$work/down" || die "a stopped brain was not reported: $(cat "$work/down")"
ok "a stopped brain is reported, not hidden"

before="$(grep -c '^--- ' "$STUB_DIR/telegram-sent")"
out="$(kb notify test 2>&1)" || die "notify test failed: $out"
[[ "$(grep -c '^--- ' "$STUB_DIR/telegram-sent")" == $(( before + 1 )) ]] && tail -2 "$STUB_DIR/telegram-sent" |
  grep -q 'notifications reach you here' || die "notify test sent nothing to the paired chat: $out"
grep -q "sent to @kb_test_bot's chat with you" <<<"$out" || die "notify test did not say it was sent: $out"
ok "notify test sends one message to the paired chat"

# Scheduling, with launchctl and systemctl stubbed and HOME in the scratch area.
mkdir -p "$work/bin" "$work/home"
for tool in launchctl systemctl; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/scheduler.log"\n' "$tool" "$STUB_DIR" > "$work/bin/$tool"
  chmod +x "$work/bin/$tool"
done
sched() { PATH="$work/bin:$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" kb "$@"; }
out="$(sched notify schedule 06:45 2>&1)" || die "schedule failed: $out"
grep -q 'summary daily at 06:45, alerts checked every 30 minutes' <<<"$out" || die "schedule did not confirm: $out"
if [[ "$(uname -s)" == Darwin ]]; then
  plist="$work/home/Library/LaunchAgents/com.katabrain.kbnotify.notify-summary.plist"
  plutil -lint "$plist" >/dev/null || die "the summary plist is not valid"
  grep -q '<key>Hour</key><integer>6</integer><key>Minute</key><integer>45</integer>' "$plist" || die "the summary time is wrong"
  grep -q "<string>$root/kb</string><string>notify</string><string>summary</string>" "$plist" || die "the summary job does not run kb notify summary"
  grep -q '<key>StartInterval</key><integer>1800</integer>' "$work/home/Library/LaunchAgents/com.katabrain.kbnotify.notify-alerts.plist" ||
    die "alerts are not every 30 minutes"
  grep -q '^launchctl bootstrap gui/' "$STUB_DIR/scheduler.log" || die "launchd was not asked to load the jobs"
else
  unit="$work/home/.config/systemd/user/katabrain-kbnotify-notify"
  grep -qx 'OnCalendar=\*-\*-\* 06:45:00' "$unit-summary.timer" || die "the summary timer is wrong"
  grep -qx 'OnUnitActiveSec=30min' "$unit-alerts.timer" || die "alerts are not every 30 minutes"
  grep -q "ExecStart=/bin/bash \"$root/kb\" notify summary" "$unit-summary.service" || die "the summary unit does not run kb"
  grep -q '^systemctl --user enable --now katabrain-kbnotify-notify-summary.timer' "$STUB_DIR/scheduler.log" ||
    die "systemd was not asked to start the timers"
fi
sched notify unschedule >/dev/null 2>&1 || die "unschedule failed"
if [[ -n "$(find "$work/home" -name '*kbnotify*' -print -quit)" ]]; then die "unschedule left a job behind"; fi
ok "schedule installs a daily summary and half-hourly alerts for this instance; unschedule removes them"

echo "all notify checks passed"

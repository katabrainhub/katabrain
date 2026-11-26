# shellcheck shell=bash
#
# kb notify: a morning summary and alerts in Telegram, sent from this machine
# through your bot, so they arrive even when the agent is the thing that broke.
# The agent never sees them and never touches the database.
#
#   ./kb notify summary [--print]   how the brain and the agent are doing
#   ./kb notify alerts [--print]    only what needs you; silent when all is well
#   ./kb notify test                one message, to check the wiring
#   ./kb notify schedule [HH:MM]    summary daily (default 07:30), alerts every 30 min
#   ./kb notify unschedule
#
# --print writes the message here instead of sending it.

readonly KB_NOTIFY_ALERT_REPEAT_SECONDS=$(( 12 * 3600 ))

kb_cmd_notify() {
  local sub="${1:-}"
  shift || true
  local print=0 arg at=""
  for arg in "$@"; do
    case "$arg" in
      --print) print=1 ;;
      [0-9]*:[0-9]*) at="$arg" ;;
      *) die "usage: ./kb notify summary|alerts|test [--print] | schedule [HH:MM] | unschedule" ;;
    esac
  done
  case "$sub" in
    summary) kb_notify_summary "$print" ;;
    alerts) kb_notify_alerts "$print" ;;
    test)
      kb_load_settings
      kb_require_secret_store
      kb_notify_send_or_print "$print" "KataBrain ($KB_INSTANCE): notifications reach you here."
      if (( ! print )); then
        ok "sent to @$KATABRAIN_TELEGRAM_BOT's chat with you"
        next "nothing; the morning summary and the alerts arrive the same way"
      fi
      ;;
    schedule) kb_notify_schedule "${at:-07:30}" ;;
    unschedule) kb_notify_unschedule ;;
    *) die "usage: ./kb notify summary|alerts|test [--print] | schedule [HH:MM] | unschedule" ;;
  esac
}

# --- What is going on ---------------------------------------------------------------
#
# kb_notify_collect fills KB_NOTE_LINES (the summary) and KB_NOTE_ALERTS (what
# needs attention), one item per line.

KB_NOTE_LINES="" KB_NOTE_ALERTS=""
note() { KB_NOTE_LINES+="$*"$'\n'; }
alert() { KB_NOTE_ALERTS+="$*"$'\n'; }

kb_notify_collect() {
  KB_NOTE_LINES="" KB_NOTE_ALERTS=""
  kb_brain_prepare
  kb_require_secret_store

  if ! kb_brain_running; then
    alert "The brain is not running. Start it with: ./kb up"
  elif [[ "$(kb_brain_health)" != healthy ]]; then
    alert "The brain is running but not healthy ($(kb_brain_health)). See: ./kb compose logs gbrain"
  else
    kb_notify_collect_brain
  fi
  if kb_agent_enabled; then
    kb_notify_collect_agent
  fi
  kb_notify_collect_backup
  kb_notify_collect_tunnel
  kb_notify_collect_release
  kb_notify_collect_tokens
}

# With remote access on, every failed check is an alert: the dashboard open
# to the internet, or the brain unreachable for every client.
kb_notify_collect_tunnel() {
  kb_tunnel_on || return 0
  local finding failed=0
  while IFS= read -r finding; do
    if [[ "$finding" == "fail "* ]]; then alert "Remote access: ${finding#fail }"; failed=1; fi
  done < <(kb_tunnel_findings)
  if (( ! failed )); then note "Remote access: https://$KATABRAIN_TUNNEL_HOSTNAME, /admin behind Cloudflare Access."; fi
}

# A failed update rolled back is an alert; a release that is waiting for you
# (only attention releases wait when nightly updates are on) is a note.
kb_notify_collect_release() {
  local when release label
  if [[ -f "$KB_CONFIG_DIR/update.failed" ]]; then
    read -r when release < "$KB_CONFIG_DIR/update.failed" || true
    alert "The update to ${release:-a new release} failed and was rolled back. ./kb doctor shows the state."
  fi
  if [[ -f "$KB_CONFIG_DIR/update.last" ]]; then
    read -r when release < "$KB_CONFIG_DIR/update.last" || true
    if [[ -n "${when:-}" ]] && (( $(date +%s) - when < 86400 )); then
      note "Updated to $release."
    fi
  fi
  if [[ -f "$KB_CONFIG_DIR/update.available" ]]; then
    read -r release label < "$KB_CONFIG_DIR/update.available" || true
    [[ -n "${release:-}" ]] && note "Release $release ($label) is available: ./kb update"
  fi
}

# A backup counts once there has been one; from then on, two days without a
# new one is an alert.
kb_notify_collect_backup() {
  local age failed
  # A failed attempt is an alert at once: a nightly one fails while nobody
  # looks, and the backup it leaves the summary counting from gets older.
  if failed="$(kb_backup_failed_at)"; then
    alert "The backup at $failed failed. Its log: $(kb_job_log backup); ./kb backup tries again and says why."
  fi
  if ! age="$(kb_backup_age)"; then
    note "Backups: none yet (./kb backup schedule makes them daily)."
  elif (( age > 2 * 86400 )); then
    alert "No backup for $(( age / 86400 )) days. Take one: ./kb backup"
  elif (( age >= 3600 )); then
    note "Last backup: $(( age / 3600 )) hours ago."
  else
    note "Last backup: under an hour ago."
  fi
}

kb_notify_collect_brain() {
  # One exec, formatted inside the container with its jq.
  local facts
  facts="$(kb_compose exec -T -u bun gbrain sh -c '
    h="$(gbrain health --json 2>/dev/null)"; [ -n "$h" ] || h="{}"
    a="$(gbrain autopilot --status --json 2>/dev/null)"; [ -n "$a" ] || a="{}"
    j="$(gbrain jobs stats --json 2>/dev/null)"; [ -n "$j" ] || j="{}"
    w="$(gbrain sources writer status --json 2>/dev/null)"; [ -n "$w" ] || w="{}"
    jq -rn --argjson h "$h" --argjson a "$a" --argjson j "$j" --argjson w "$w" "
      \"pages=\(\$h.page_count // \"?\")\",
      \"embedded=\(if \$h.embed_coverage then ((\$h.embed_coverage * 100) | floor) else \"?\" end)\",
      \"score=\(\$h.brain_score // \"?\")\",
      \"maintenance=\(\$a.global_maintenance.status // \"unknown\")\",
      \"maintenance_at=\(\$a.global_maintenance.last_global_at // \"\")\",
      \"maintenance_message=\(\$a.global_maintenance.message // \"\" | gsub(\"\\n\"; \" \"))\",
      \"wedged=\(\$j.wedged // false)\",
      \"persistence=\(\$w.enabled // \"unknown\")\",
      \"parked=\((\$w.parked_groups // []) | length)\""' 2>/dev/null)" || facts=""
  fact() { sed -n "s/^$1=//p" <<<"$facts" | head -n 1; }

  if [[ -z "$facts" ]]; then
    alert "Could not read the brain's state. See: ./kb status"
    return
  fi
  note "Brain: $(fact pages) pages, $(fact embedded)% embedded, health score $(fact score)."
  local maint maint_at
  maint="$(fact maintenance)" maint_at="$(fact maintenance_at)"
  case "$maint" in
    ok) note "Dream cycle: last pass ${maint_at:+at $(kb_notify_time "$maint_at")}, all well." ;;
    *) alert "Dream cycle is $maint: $(fact maintenance_message)" ;;
  esac
  if [[ "$(fact wedged)" == true ]]; then alert "The brain's job queue is wedged. See: ./kb status"; fi
  case "$(fact persistence)" in
    true) note "Persistence: pages are committed and pushed to $(kb_repo_slug "$KATABRAIN_KNOWLEDGE_REPO")." ;;
    *) alert "Managed persistence is off: captures fail until ./kb up activates it." ;;
  esac
  local parked
  parked="$(fact parked)"
  if [[ "${parked:-0}" =~ ^[0-9]+$ ]] && (( parked > 0 )); then
    alert "$parked group(s) of page pushes are parked; GitHub may be rejecting the token."
  fi

  local degraded line
  degraded="$(kb_compose exec -T gbrain gbrain-selfcheck 2>&1 | sed -n 's/^\[gbrain-selfcheck\] DEGRADED: //p' |
    grep -v 'condition(s) above need attention' || true)"
  while IFS= read -r line; do
    if [[ -n "$line" ]]; then alert "Brain self-check: $line"; fi
  done <<<"$degraded"
}

kb_notify_collect_agent() {
  if [[ "$("$KB_DOCKER" inspect -f '{{.State.Running}}' "$(kb_agent_container)" 2>/dev/null)" != true ]]; then
    alert "The agent is not running. Start it with: ./kb up"
    return
  fi
  local degraded line
  degraded="$(kb_compose exec -T agent agent-selfcheck 2>&1 | sed -n 's/^\[agent-selfcheck\] DEGRADED: //p' |
    grep -v 'condition(s) above need attention' || true)"
  if [[ -z "$degraded" ]]; then
    note "Agent: running, self-check clear."
  fi
  while IFS= read -r line; do
    if [[ -n "$line" ]]; then alert "Agent self-check: $line"; fi
  done <<<"$degraded"
  # The model provider refusing for billing stops every reply, and only the
  # agent's own log says why. A refusal stands until that provider answers
  # again: with nothing calling the model meanwhile, the log goes quiet while
  # the credit is still gone.
  local billing="$KB_CONFIG_DIR/notify/agent-billing" refused="" entry
  if [[ -f "$billing" ]]; then read -r refused < "$billing" || refused=""; fi
  while IFS= read -r entry; do
    case "$entry" in
      *"returned a billing error"*)
        refused="$(sed -E 's/.*[^a-z0-9-]([a-z0-9-]+) \([^)]*\) returned a billing error.*/\1/' <<<"$entry")" ;;
      *"status=2"*) if [[ -n "$refused" && "$entry" == *"provider=$refused "* ]]; then refused=""; fi ;;
    esac
  done < <("$KB_DOCKER" logs --since 35m "$(kb_agent_container)" 2>&1 |
    grep -E 'returned a billing error|\[model-fetch\] response provider=[a-z0-9-]+ .*status=2[0-9][0-9]' || true)
  if [[ -n "$refused" ]]; then
    mkdir -p "$KB_CONFIG_DIR/notify"
    printf '%s\n' "$refused" > "$billing"
    alert "The agent's model provider ($refused) refused for billing (no credit left?); the agent cannot answer. Top up, then: ./kb compose restart agent"
  else
    rm -f "$billing"
  fi
  # What the model calls cost, from the usage the agent records. The alert's
  # words do not change with the amount, so it repeats on the 12-hour cycle
  # rather than every half hour.
  local spend today yesterday limit="${KATABRAIN_AGENT_SPEND_ALERT:-5}"
  spend="$(kb_compose exec -T agent katabrain-agent-spend 2>/dev/null || true)"
  read -r _ today _ yesterday <<<"$spend" || true
  if [[ "${today:-}" =~ ^[0-9]+\.[0-9]+$ && "${yesterday:-}" =~ ^[0-9]+\.[0-9]+$ ]]; then
    note "Agent model spend: \$$yesterday yesterday, \$$today today so far."
    if [[ "$limit" =~ ^[0-9]+(\.[0-9]+)?$ ]] && awk -v a="$today" -v b="$limit" 'BEGIN { exit !(a + 0 >= b + 0) }'; then
      alert "The agent's model spend today passed \$$limit (KATABRAIN_AGENT_SPEND_ALERT). ./kb openclaw cron list shows what runs on its own; docs/telegram-agent.md explains the costs."
    fi
  fi
  # At its memory limit Docker restarts the agent, mid-conversation.
  local mem
  mem="$("$KB_DOCKER" stats --no-stream --format '{{.MemPerc}}' "$(kb_agent_container)" 2>/dev/null | tr -d '%' || true)"
  if [[ "$mem" =~ ^[0-9]+(\.[0-9]+)?$ ]] && (( ${mem%.*} >= 85 )); then
    alert "The agent uses ${mem%.*}% of its memory limit; at 100% Docker restarts it mid-conversation. ./kb compose restart agent frees it for now."
  fi
}

# Fine-grained GitHub tokens expire; when one does, pushes stop quietly. GitHub
# names the expiry in a response header.
kb_notify_collect_tokens() {
  local name repo token headers expiry days
  for name in github-pat agent-github-pat; do
    kb_secret_in_use "$name" || continue
    token="$(secret_get "$name")" || continue
    case "$name" in
      github-pat) repo="$(kb_repo_slug "$KATABRAIN_KNOWLEDGE_REPO")" ;;
      agent-github-pat) repo="${KATABRAIN_AGENT_REPO:-}" ;;
    esac
    [[ -n "$repo" ]] || continue
    headers="$("$KB_CURL_BIN" -sS -o /dev/null -D - --max-time 20 -H @<(github_headers "$token") \
      "https://api.github.com/repos/$repo" 2>/dev/null)" || continue
    expiry="$(sed -n 's/^[Gg]ithub-[Aa]uthentication-[Tt]oken-[Ee]xpiration: \([0-9-]*\).*/\1/p' <<<"$headers" | head -n 1)"
    [[ -n "$expiry" ]] || continue
    days="$(kb_days_until "$expiry")" || continue
    if (( days < 0 )); then
      alert "The $name token expired on $expiry. Rotate it: ./kb secrets rotate $name"
    elif (( days <= 14 )); then
      alert "The $name token expires in $days day(s), on $expiry. Rotate it: ./kb secrets rotate $name"
    fi
  done
}

# YYYY-MM-DD -> whole days from today (negative when past).
kb_days_until() {
  local then now
  if then="$(date -j -f %Y-%m-%d "$1" +%s 2>/dev/null)"; then :; else then="$(date -d "$1" +%s 2>/dev/null)" || return 1; fi
  now="$(date +%s)"
  printf '%s' $(( (then - now) / 86400 ))
}

# An ISO timestamp as local HH:MM, or the date when it is not today.
kb_notify_time() {
  local epoch
  epoch="$(date -j -u -f %Y-%m-%dT%H:%M:%S "${1%%.*}" +%s 2>/dev/null || date -u -d "$1" +%s 2>/dev/null)" ||
    { printf '%s' "$1"; return; }
  if [[ "$(date -r "$epoch" +%F 2>/dev/null || date -d "@$epoch" +%F)" == "$(date +%F)" ]]; then
    date -r "$epoch" +%H:%M 2>/dev/null || date -d "@$epoch" +%H:%M
  else
    date -r "$epoch" '+%b %d %H:%M' 2>/dev/null || date -d "@$epoch" '+%b %d %H:%M'
  fi
}

# --- Messages -----------------------------------------------------------------------------

kb_notify_summary() {
  local print="$1" text
  kb_notify_collect
  text="KataBrain ($KB_INSTANCE), $(date '+%a %b %d')"$'\n'"$KB_NOTE_LINES"
  if [[ -n "$KB_NOTE_ALERTS" ]]; then
    text+=$'\n'"Needs you:"$'\n'"$(sed 's/^/- /' <<<"${KB_NOTE_ALERTS%$'\n'}")"$'\n'
  fi
  kb_notify_send_or_print "$print" "$text"
}

kb_notify_alerts() {
  local print="$1" text state_dir sum now last_sum last_at
  kb_notify_collect
  if [[ -z "$KB_NOTE_ALERTS" ]]; then
    (( print )) && say "nothing needs you"
    return 0
  fi
  text="KataBrain ($KB_INSTANCE) needs you:"$'\n'"$(sed 's/^/- /' <<<"${KB_NOTE_ALERTS%$'\n'}")"
  if (( print )); then
    say "$text"
    return 0
  fi
  # The same alerts are repeated every 12 hours, not every half hour.
  state_dir="$KB_CONFIG_DIR/notify"
  mkdir -p "$state_dir"
  sum="$(printf '%s' "$KB_NOTE_ALERTS" | cksum | cut -d' ' -f1)"
  now="$(date +%s)"
  if [[ -f "$state_dir/last-alert" ]]; then
    read -r last_sum last_at < "$state_dir/last-alert" || true
    if [[ "$last_sum" == "$sum" ]] && (( now - ${last_at:-0} < KB_NOTIFY_ALERT_REPEAT_SECONDS )); then
      return 0
    fi
  fi
  kb_notify_send_or_print 0 "$text"
  printf '%s %s\n' "$sum" "$now" > "$state_dir/last-alert"
}

kb_notify_send_or_print() {
  local print="$1" text="$2"
  if (( print )); then
    say "$text"
    return 0
  fi
  kb_agent_enabled || die "notifications go through the agent's Telegram bot; this brain has no agent. Use --print."
  [[ -n "${KATABRAIN_TELEGRAM_CHAT_ID:-}" ]] || die "pair your Telegram account first: ./kb agent pair"
  kb_telegram_send "$KATABRAIN_TELEGRAM_CHAT_ID" "$text"
}

# kb_telegram_send <chat id> <text>: the Bot API's sendMessage. The token is in
# the URL, so the URL goes to curl as config on stdin; the text, from a
# private temporary file.
kb_telegram_send() {
  local chat="$1" text="$2" token file code
  [[ "$chat" =~ ^-?[0-9]+$ ]] || die "invalid Telegram chat ID: $chat"
  token="$(secret_get telegram-bot-token)" || die "the telegram-bot-token secret is missing; run: ./kb setup"
  file="$(mktemp)"
  printf '%s' "$text" > "$file"
  code="$(printf 'url = "https://api.telegram.org/bot%s/sendMessage"\ndata-urlencode = "chat_id=%s"\ndata-urlencode = "text@%s"\n' \
      "$token" "$chat" "$file" |
    "$KB_CURL_BIN" -sS -o /dev/null -w '%{http_code}' --max-time 30 -K - 2>/dev/null)" || code=000
  rm -f "$file"
  unset token
  [[ "$code" == 200 ]] || die "Telegram did not accept the message ($code)"
}

# --- Schedule ---------------------------------------------------------------------------------
#
# macOS: two launchd agents in ~/Library/LaunchAgents. Linux: two systemd user
# timers (on a server, `loginctl enable-linger $USER` keeps them running while
# you are logged out).

kb_notify_label() { printf 'com.katabrain.%s.%s' "$KB_INSTANCE" "$1"; }

kb_notify_schedule() {
  local at="$1" hour minute
  [[ "$at" =~ ^([01]?[0-9]|2[0-3]):([0-5][0-9])$ ]] || die "the time must be HH:MM"
  hour=$(( 10#${at%%:*} )) minute=$(( 10#${at##*:} ))
  kb_load_settings
  kb_agent_enabled || die "notifications go through the agent's Telegram bot; this brain has no agent"
  [[ -n "${KATABRAIN_TELEGRAM_CHAT_ID:-}" ]] || die "pair your Telegram account first: ./kb agent pair"
  mkdir -p "$KB_CONFIG_DIR/notify"

  if [[ "$(uname -s)" == Darwin ]]; then
    kb_schedule_launchd notify-summary \
      "<key>StartCalendarInterval</key><dict><key>Hour</key><integer>$hour</integer><key>Minute</key><integer>$minute</integer></dict>" \
      notify summary
    kb_schedule_launchd notify-alerts "<key>StartInterval</key><integer>1800</integer>" notify alerts
  else
    command -v systemctl >/dev/null && systemctl --user show-environment >/dev/null 2>&1 ||
      die "no systemd user session here; run the two commands from your scheduler of choice:
  $KB_ROOT/kb notify summary   (daily)
  $KB_ROOT/kb notify alerts    (every 30 minutes)"
    kb_schedule_systemd notify-summary "OnCalendar=*-*-* $(printf '%02d:%02d' "$hour" "$minute"):00" notify summary
    kb_schedule_systemd notify-alerts $'OnBootSec=5min\nOnUnitActiveSec=30min' notify alerts
  fi
  ok "summary daily at $(printf '%02d:%02d' "$hour" "$minute"), alerts checked every 30 minutes"
  next "./kb notify test  sends one message now"
}

kb_notify_unschedule() {
  kb_schedule_remove notify-summary
  kb_schedule_remove notify-alerts
  ok "notifications unscheduled"
  next "./kb notify schedule  turns them back on"
}

# --- Jobs on this machine's scheduler, shared by notify and backup ----------------------------
#
# A job runs ./kb with its arguments for this instance: a launchd agent in
# ~/Library/LaunchAgents on macOS, a systemd user timer on Linux.

kb_job_label() { printf 'com.katabrain.%s.%s' "$KB_INSTANCE" "$1"; }
kb_job_unit() { printf 'katabrain-%s-%s' "$KB_INSTANCE" "$1"; }

# kb_schedule_launchd <job> <timing plist fragment> <kb args...>
kb_schedule_launchd() {
  local job="$1" timing="$2" label plist args="" arg
  shift 2
  for arg in "$@"; do args+="<string>$arg</string>"; done
  label="$(kb_job_label "$job")"
  plist="$HOME/Library/LaunchAgents/$label.plist"
  mkdir -p "$HOME/Library/LaunchAgents" "$KB_CONFIG_DIR/notify"
  cat > "$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$KB_ROOT/kb</string>$args</array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>KATABRAIN_INSTANCE</key><string>$KB_INSTANCE</string>
    <key>KATABRAIN_CONFIG_DIR</key><string>$KB_CONFIG_DIR</string>
    <key>PATH</key><string>/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  $timing
  <key>StandardOutPath</key><string>$KB_CONFIG_DIR/notify/$job.log</string>
  <key>StandardErrorPath</key><string>$KB_CONFIG_DIR/notify/$job.log</string>
</dict>
</plist>
EOF
  plutil -lint "$plist" >/dev/null || die "could not write a valid $plist"
  launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1 || true
  launchctl bootstrap "gui/$(id -u)" "$plist" || die "launchd refused $plist"
}

# kb_schedule_systemd <job> <[Timer] lines> <kb args...>
kb_schedule_systemd() {
  local job="$1" timing="$2" unit dir
  shift 2
  unit="$(kb_job_unit "$job")"
  dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  mkdir -p "$dir"
  cat > "$dir/$unit.service" <<EOF
[Unit]
Description=KataBrain ($KB_INSTANCE) $*

[Service]
Type=oneshot
Environment=KATABRAIN_INSTANCE=$KB_INSTANCE
Environment="KATABRAIN_CONFIG_DIR=$KB_CONFIG_DIR"
ExecStart=/bin/bash "$KB_ROOT/kb" $*
EOF
  cat > "$dir/$unit.timer" <<EOF
[Unit]
Description=KataBrain ($KB_INSTANCE) $*

[Timer]
$timing
Persistent=true

[Install]
WantedBy=timers.target
EOF
  systemctl --user daemon-reload
  systemctl --user enable --now "$unit.timer" >/dev/null 2>&1 || die "systemd refused $unit.timer"
}

kb_schedule_remove() {
  local job="$1" label unit dir
  if [[ "$(uname -s)" == Darwin ]]; then
    label="$(kb_job_label "$job")"
    launchctl bootout "gui/$(id -u)/$label" >/dev/null 2>&1 || true
    rm -f "$HOME/Library/LaunchAgents/$label.plist"
  else
    unit="$(kb_job_unit "$job")"
    dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
    systemctl --user disable --now "$unit.timer" >/dev/null 2>&1 || true
    rm -f "$dir/$unit.service" "$dir/$unit.timer"
    systemctl --user daemon-reload >/dev/null 2>&1 || true
  fi
}

# kb_job_log <job>: where a scheduled job's output goes, for a message.
kb_job_log() {
  if [[ "$(uname -s)" == Darwin ]]; then printf '%s' "$KB_CONFIG_DIR/notify/$1.log"
  else printf 'journalctl --user -u %s' "$(kb_job_unit "$1")"; fi
}

kb_job_scheduled() {
  if [[ "$(uname -s)" == Darwin ]]; then
    [[ -f "$HOME/Library/LaunchAgents/$(kb_job_label "$1").plist" ]]
  else
    [[ -f "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$(kb_job_unit "$1").timer" ]]
  fi
}

# Whether the jobs are installed, for kb status.
kb_notify_scheduled() { kb_job_scheduled notify-summary; }

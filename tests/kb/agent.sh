#!/usr/bin/env bash
#
# kb with the Telegram agent, against the stubs in tests/kb/stubs: setup asks
# for the bot and an empty workspace repository, `kb up` registers the agent's
# own client, starts it (the container onboards itself from its Compose
# secrets) and finishes it, and `kb agent pair` approves the owner's Telegram
# account. No secret may reach a command line on the way.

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
readonly OPENAI="sk-proj-TESTONLY000000000000000000"
readonly ANTHROPIC="sk-ant-api03-TESTONLY000000000000000"
readonly BOT="123456789:TESTONLY_telegram_token_000000000000"
readonly AGENT_PAT="github_pat_TESTONLY1111111111111111111111"

kb() {
  env NO_COLOR=1 \
    KATABRAIN_INSTANCE=kbagent \
    KATABRAIN_CONFIG_DIR="$work/config" \
    KATABRAIN_KEYSTORE=keychain \
    KATABRAIN_SECURITY_BIN="$stubs/security" \
    KATABRAIN_CURL_BIN="$stubs/curl" \
    KATABRAIN_DOCKER_BIN="$stubs/docker" \
    KATABRAIN_PORT=3999 KATABRAIN_AGENT_PORT=3998 \
    "$root/kb" "$@"
}
keychain() { cat "$STUB_DIR/keychain/com.katabrain.kbagent__$1"; }
assert_no_secret_in_argv() {
  local value
  for value in "$PAT" "$OPENAI" "$ANTHROPIC" "$BOT" "$AGENT_PAT" "$@"; do
    if grep -Fq -- "$value" "$STUB_DIR/argv.log" 2>/dev/null; then
      die "a secret reached a command line: $(grep -F -- "$value" "$STUB_DIR/argv.log" | head -1 | cut -c1-60)..."
    fi
  done
}

# --- setup ---------------------------------------------------------------------------

answers() { printf '%s\n' you/knowledge main "$PAT" "$OPENAI" "$ANTHROPIC" "$BOT" "$@"; }

out="$(answers you/knowledge | kb setup 2>&1)" && die "setup accepted the knowledge repository as the agent's workspace"
grep -q 'must be a different repository' <<<"$out" || die "the shared repository was not explained: $out"
rm -rf "$work/config" "$STUB_DIR/keychain"

out="$(answers you/agent-repo "$AGENT_PAT" | kb setup 2>&1)" && die "setup accepted a workspace repository with commits"
grep -q 'needs an empty repository' <<<"$out" || die "the non-empty repository was not explained: $out"
rm -rf "$work/config" "$STUB_DIR/keychain"
ok "the agent's workspace must be its own, empty repository"

out="$(answers you/agent-workspace "$AGENT_PAT" "" | kb setup 2>&1)" || die "setup with the agent failed: $out"
settings="$work/config/settings.env"
for want in KATABRAIN_AGENT=yes KATABRAIN_AGENT_REPO=you/agent-workspace KATABRAIN_TELEGRAM_BOT=kb_test_bot \
    KATABRAIN_AGENT_MODEL=anthropic/claude-sonnet-5-5 KATABRAIN_AGENT_PORT=3998; do
  grep -qx "$want" "$settings" || die "settings lack $want: $(cat "$settings")"
done
[[ "$(keychain telegram-bot-token)" == "$BOT" && "$(keychain agent-github-pat)" == "$AGENT_PAT" ]] ||
  die "the agent's tokens are not in the store"
for name in gateway-token gog-keyring-password; do
  [[ "$(keychain "$name")" =~ ^[0-9a-f]{48,64}$ ]] || die "$name was not generated"
done
[[ ! -e "$STUB_DIR/keychain/com.katabrain.kbagent__setup-password" ]] || die "setup still generates AlphaClaw's dashboard password"
grep -q 'bot@kb_test_bot\|bot @kb_test_bot' <<<"$out" || die "setup did not name the bot: $out"
assert_no_secret_in_argv
ok "setup checks the bot with Telegram and the workspace with GitHub, without a token on any command line"

# --- up ---------------------------------------------------------------------------------

: > "$STUB_DIR/docker-env.log"
out="$(kb up 2>&1)" || die "kb up failed: $out"
grep -qx "KATABRAIN_AGENT_CLIENT_ID=$(grep -m1 . "$STUB_DIR/registered")" "$settings" ||
  die "the agent's client ID was not recorded"
[[ "$(keychain agent-client-secret)" == client-secret-TESTONLY-telegram-agent ]] ||
  die "the agent's client secret is not in the store"
grep -q 'auth register-client telegram-agent' "$STUB_DIR/argv.log" || die "the agent was not registered as its own client"
ok "kb up registers the agent as its own OAuth client, secret in the store"

grep -q '^profiles=agent$' "$STUB_DIR/docker-env.log" || die "Compose ran without the agent profile"
grep -q 'compose .* build gbrain agent$' "$STUB_DIR/argv.log" || die "kb up did not build the brain and the agent (and so the client layer)"
for var in GATEWAY_TOKEN AGENT_CLIENT_SECRET ANTHROPIC_API_KEY GOG_KEYRING_PASSWORD TELEGRAM_BOT_TOKEN \
    AGENT_GITHUB_PAT AGENT_KEYS; do
  grep -qx "KATABRAIN_SECRET_$var" "$STUB_DIR/docker-env.log" || die "the agent's $var did not reach Compose"
done
if grep -qx 'KATABRAIN_SECRET_SETUP_PASSWORD\|KATABRAIN_SECRET_WEBHOOK_TOKEN' "$STUB_DIR/docker-env.log"; then
  die "AlphaClaw's dashboard password or webhook token still reaches Compose"
fi
grep -qx 'agent-port=3998 model=anthropic/claude-sonnet-5-5 repo=you/agent-workspace' "$STUB_DIR/docker-env.log" ||
  die "Compose did not get the agent's port, model and repository: $(grep '^agent-port' "$STUB_DIR/docker-env.log" | tail -1)"
ok "the agent's container gets its credentials as Compose secrets, and its model and repository"

if grep -q 'api/onboard\|api/auth/login\|katabrain-agent-prepare' "$STUB_DIR/argv.log"; then
  die "kb up still onboards through AlphaClaw's API"
fi
assert_no_secret_in_argv "$(keychain gateway-token)" "$(keychain gog-keyring-password)" client-secret-TESTONLY-telegram-agent
ok "kb up leaves onboarding to the container, and no secret reaches a command line"

grep -q 'exec -T agent katabrain-agent-finish' "$STUB_DIR/argv.log" || die "the agent was not finished"
grep -q 'compose .*restart agent' "$STUB_DIR/argv.log" || die "a changed session bootstrap did not restart the agent"
grep -q 'exec -T agent katabrain-agent-finish --settle' "$STUB_DIR/argv.log" || die "the agent was not settled after its restart"
grep -q 'Next: ./kb agent pair' <<<"$out" || die "kb up must point at pairing next: $out"
ok "kb up finishes the agent, restarts it for the new bootstrap, and points at pairing"

: > "$STUB_DIR/argv.log"
out="$(kb up 2>&1)" || die "a second kb up failed: $out"
if grep -q 'register-client' "$STUB_DIR/argv.log"; then die "a second kb up registered the agent again"; fi
ok "a second kb up does not register the agent again"

# A set-up agent's repository holds its history: a new token for it is
# checked for access, not for an empty repository.
sed -i.bak 's#^KATABRAIN_AGENT_REPO=.*#KATABRAIN_AGENT_REPO=you/agent-repo#' "$settings" && rm -f "$settings.bak"
readonly AGENT_PAT2="github_pat_TESTONLY2222222222222222222222"
out="$(printf '%s\n' "$AGENT_PAT2" | kb secrets rotate agent-github-pat 2>&1)" || die "rotating the workspace token failed: $out"
[[ "$(keychain agent-github-pat)" == "$AGENT_PAT2" ]] || die "the new workspace token is not in the store: $out"
if grep -q 'needs an empty repository' <<<"$out"; then die "a rotation asked for an empty repository: $out"; fi
assert_no_secret_in_argv "$AGENT_PAT2"
sed -i.bak 's#^KATABRAIN_AGENT_REPO=.*#KATABRAIN_AGENT_REPO=you/agent-workspace#' "$settings" && rm -f "$settings.bak"
ok "a new workspace token for a set-up agent is checked for access, not for an empty repository"

# An update never runs setup: kb up makes a generated secret a release added.
rm "$STUB_DIR/keychain/com.katabrain.kbagent__gog-keyring-password"
out="$(kb up 2>&1)" || die "kb up without a secret this release adds failed: $out"
[[ "$(keychain gog-keyring-password)" =~ ^[0-9a-f]{48}$ ]] || die "kb up did not generate the missing gog-keyring-password"
grep -q 'generated gog-keyring-password, which this release adds' <<<"$out" || die "the new secret was not reported: $out"
ok "kb up generates a secret a release adds, for an install set up before it"

# Compose does not see a secret's value; the digests in the services' labels do.
rev() { grep "^KATABRAIN_REV_$1=" "$STUB_DIR/docker-env.log" | tail -n 1 | cut -d= -f2; }
before_anthropic="$(rev ANTHROPIC_API_KEY)" before_gateway="$(rev GATEWAY_TOKEN)"
[[ "$before_anthropic" =~ ^[0-9a-f]{12}$ ]] || die "kb up passed Compose no digest of the Anthropic key"
if grep -qF "$(keychain anthropic-api-key)" "$STUB_DIR/docker-env.log"; then die "a secret value reached the logged environment"; fi
printf 'sk-ant-api03-TESTONLY-ROTATED000000000000' > "$STUB_DIR/keychain/com.katabrain.kbagent__anthropic-api-key"
: > "$STUB_DIR/docker-env.log"
out="$(kb up 2>&1)" || die "kb up after a rotation failed: $out"
[[ "$(rev ANTHROPIC_API_KEY)" != "$before_anthropic" ]] || die "a rotated key left the brain's label unchanged"
[[ "$(rev GATEWAY_TOKEN)" == "$before_gateway" ]] || die "an unrotated secret's digest changed"
ok "a rotated secret changes the digest in its services' labels, so kb up recreates them"

# A first start: Gbrain's doctor completes a minute or two later.
echo 2 > "$STUB_DIR/doctor-pending"
out="$(KATABRAIN_SELFCHECK_WAIT_SECONDS=0 kb up 2>&1)" || die "kb up failed while doctor caught up: $out"
grep -q "waiting for the brain's first maintenance pass" <<<"$out" && grep -q 'OK: stub' <<<"$out" ||
  die "kb up did not wait for the first doctor pass: $out"
if grep -q 'the self-check reported something' <<<"$out"; then die "kb up warned about a first start that resolved: $out"; fi
printf '[gbrain-selfcheck] DEGRADED: 2 commit(s) not pushed\n' > "$STUB_DIR/brain-selfcheck"
out="$(KATABRAIN_SELFCHECK_WAIT_SECONDS=0 kb up 2>&1)" || die "kb up failed: $out"
if grep -q 'waiting for the brain' <<<"$out"; then die "kb up waited on a finding that is not the first doctor pass: $out"; fi
rm -f "$STUB_DIR/brain-selfcheck" "$STUB_DIR/doctor-pending"
ok "kb up waits out the first doctor pass, and reports any other finding at once"

# --- review -------------------------------------------------------------------------------

out="$(kb agent review 2>&1)" || die "review with nothing to review failed: $out"
grep -q 'nothing awaits your review' <<<"$out" && [[ ! -f "$STUB_DIR/accepted" ]] ||
  die "an empty review accepted something or said nothing: $out"
printf '1 commit(s) since abc1234 change governing files:\n\ncommit def5678 2026-11-23  AlphaClaw Agent\n    Auto-commit hourly sync\n' > "$STUB_DIR/review"
out="$(printf 'n\n' | kb agent review 2>&1)" || die "declining a review failed: $out"
grep -q 'Auto-commit hourly sync' <<<"$out" || die "the changes were not shown: $out"
if grep -q '^head ' <<<"$out"; then die "the head line was shown as a change: $out"; fi
[[ ! -f "$STUB_DIR/accepted" ]] || die "a review was accepted without a yes"
out="$(printf 'y\n' | kb agent review 2>&1)" || die "accepting a review failed: $out"
[[ "$(cat "$STUB_DIR/accepted")" == def5678 ]] || die "the reviewed head was not recorded: $out"
grep -q 'reviewed up to def5678' <<<"$out" || die "the acceptance was not reported: $out"
rm -f "$STUB_DIR/review" "$STUB_DIR/accepted"
ok "agent review shows the governed changes and records the reviewed head only on a yes"

# --- tools ---------------------------------------------------------------------------------

tools="$work/config/agent-tools"
[[ -d "$tools" && "$(ls -ld "$tools" | cut -c1-10)" == "drwx------" ]] ||
  die "kb up did not create the agent's tools folder, private"
out="$(kb agent tools 2>&1)" || die "listing the tools failed: $out"
grep -q 'none yet' <<<"$out" || die "an empty tools folder was not explained: $out"
printf '#!/bin/sh\necho ok\n' > "$tools/market-collect"
out="$(kb agent tools allow market-collect 2>&1)" && die "a program that is not executable was allowed: $out"
grep -q 'chmod +x' <<<"$out" || die "the refusal did not say how to fix it: $out"
chmod +x "$tools/market-collect"
out="$(kb agent tools allow ../market-collect 2>&1)" && die "a path outside the folder was accepted: $out"
out="$(kb agent tools allow nothing-here 2>&1)" && die "a missing program was allowed: $out"
out="$(kb agent tools allow market-collect 2>&1)" || die "allowing a tool failed: $out"
grep -qx '/opt/owner-tools/market-collect' "$STUB_DIR/allowlist" || die "the tool was not allowlisted at its read-only path"
out="$(kb agent tools 2>&1)"
grep -q 'market-collect  allowed' <<<"$out" || die "the list did not show the allowed tool: $out"
out="$(kb agent tools deny market-collect 2>&1)" || die "denying the tool failed: $out"
if grep -qx '/opt/owner-tools/market-collect' "$STUB_DIR/allowlist"; then die "deny left the tool allowlisted"; fi
rm -f "$tools/market-collect" "$STUB_DIR/allowlist"
ok "kb agent tools allows only executable programs in its folder, at their read-only path, and takes them back"

# --- pair ---------------------------------------------------------------------------------

printf 'ABC123\t4242\tTest User @tester\n' > "$STUB_DIR/pairing"
out="$(printf 'n\n' | kb agent pair 2>&1)" && die "pairing went ahead without a yes"
[[ ! -f "$STUB_DIR/approved" ]] || die "a request was approved without a yes"
out="$(printf 'y\n' | kb agent pair 2>&1)" || die "pairing failed: $out"
grep -q 'Message from Test User @tester (Telegram id 4242)' <<<"$out" || die "pairing did not show who asked: $out"
[[ "$(cat "$STUB_DIR/approved")" == "ABC123 4242" ]] || die "the wrong code or approver was passed: $(cat "$STUB_DIR/approved")"
checkpoint_line="$(grep -n 'katabrain-agent-finish --checkpoint' "$STUB_DIR/argv.log" | tail -1 | cut -d: -f1 || true)"
approve_line="$(grep -n 'katabrain-agent-pair approve' "$STUB_DIR/argv.log" | tail -1 | cut -d: -f1 || true)"
[[ -n "$checkpoint_line" && -n "$approve_line" ]] && (( checkpoint_line < approve_line )) ||
  die "the agent's own pending changes were not set apart before pairing"
grep -qx 'KATABRAIN_TELEGRAM_CHAT_ID=4242' "$settings" || die "the chat ID was not recorded"
ok "pairing shows who wrote, approves only on a yes, and records the chat for notifications"

: > "$STUB_DIR/argv.log"
kb openclaw pairing list telegram >/dev/null 2>&1 || die "kb openclaw failed"
grep -q '^docker compose .* exec -T agent katabrain-openclaw pairing list telegram$' "$STUB_DIR/argv.log" ||
  die "kb openclaw did not run katabrain-openclaw in the agent: $(grep exec "$STUB_DIR/argv.log" | tail -1)"
[[ "$(kb agent token 2>/dev/null)" == "$(keychain gateway-token)" ]] || die "kb agent token does not print the gateway token"
assert_no_secret_in_argv "$(keychain gateway-token)"
ok "kb openclaw runs OpenClaw's CLI in the agent; kb agent token prints the gateway's token"

# --- phone and talk ---------------------------------------------------------------------

export KATABRAIN_TAILSCALE_BIN="$stubs/tailscale"
out="$(kb agent phone 2>&1)" || die "phone status failed: $out"
grep -q 'Phone access is off' <<<"$out" || die "phone access was not off by default: $out"
printf '%s' '{"BackendState":"Running","Self":{"DNSName":"mac.tailtest.ts.net."},"CertDomains":null}' > "$STUB_DIR/tailscale-status"
out="$(kb agent phone on 2>&1)" && die "phone access went on without HTTPS certificates: $out"
grep -q 'HTTPS Certificates' <<<"$out" || die "the missing HTTPS certificates were not explained: $out"
[[ ! -f "$STUB_DIR/serve" ]] || die "a refused phone on still served the gateway"
rm "$STUB_DIR/tailscale-status"
: > "$STUB_DIR/argv.log"
: > "$STUB_DIR/docker-env.log"
out="$(kb agent phone on 2>&1)" || die "phone on failed: $out"
grep -qx 'KATABRAIN_PHONE_HOST=mac.tailtest.ts.net' "$settings" || die "the tailnet name was not recorded"
port=3998
if grep -q 'compose .* up ' "$STUB_DIR/argv.log"; then die "phone on recreated the agent; its gateway is already published"; fi
grep -qF 'katabrain-openclaw config set gateway.trustedProxies ["172.30.0.1"] --strict-json' "$STUB_DIR/argv.log" ||
  die "the gateway does not trust the Docker network's gateway, where Tailscale Serve's requests come from"
grep -q 'katabrain-agent-finish --settle' "$STUB_DIR/argv.log" || die "kb's own config change was not settled"
[[ "$(cat "$STUB_DIR/serve")" == "http://127.0.0.1:$port" ]] || die "Tailscale Serve does not point at the gateway: $(cat "$STUB_DIR/serve")"
! grep -qi funnel "$STUB_DIR/argv.log" || die "phone access used Funnel"
grep -q 'https://mac.tailtest.ts.net reaches the gateway' <<<"$out" || die "the address was not given: $out"
ok "phone on needs Tailscale's HTTPS, and serves the agent's published gateway to the tailnet only"

out="$(kb agent phone pair 2>&1)" || die "phone pair failed: $out"
grep -q 'exec -T agent katabrain-openclaw qr --url wss://mac.tailtest.ts.net$' "$STUB_DIR/argv.log" ||
  die "the setup code was not made for the tailnet address: $(grep ' qr' "$STUB_DIR/argv.log" | tail -1)"
ok "phone pair makes a setup code for the tailnet address"

# kb up adds the network's new gateway address when Docker gave it another one,
# beside what is there (an address the owner trusts), and leaves a right list
# alone.
printf '172.31.0.1' > "$STUB_DIR/netgw.kbagent-agent-1"
printf '["127.0.0.1"]' > "$STUB_DIR/config.gateway.trustedProxies"
: > "$STUB_DIR/argv.log"
kb up >/dev/null 2>&1 || die "kb up with phone access on failed"
grep -qF 'config set gateway.trustedProxies ["127.0.0.1","172.31.0.1"] --strict-json' "$STUB_DIR/argv.log" ||
  die "kb up did not add the network's new gateway beside the owner's entry: $(grep trustedProxies "$STUB_DIR/argv.log" | tail -1)"
printf '["127.0.0.1","172.31.0.1"]' > "$STUB_DIR/config.gateway.trustedProxies"
: > "$STUB_DIR/argv.log"
kb up >/dev/null 2>&1 || die "kb up with phone access on failed"
! grep -q 'config set gateway.trustedProxies' "$STUB_DIR/argv.log" || die "kb up rewrote a trusted-proxy list that was already right"
rm "$STUB_DIR/netgw.kbagent-agent-1"
printf '["127.0.0.1","172.30.0.1"]' > "$STUB_DIR/config.gateway.trustedProxies"
# A route an earlier release made to a port of its own follows the agent's.
printf 'http://127.0.0.1:18790' > "$STUB_DIR/serve"
kb up >/dev/null 2>&1 || die "kb up with an old phone route failed"
[[ "$(cat "$STUB_DIR/serve")" == "http://127.0.0.1:3998" ]] || die "kb up did not move Serve to the agent's port: $(cat "$STUB_DIR/serve")"
ok "kb up keeps the agent network's current gateway trusted, beside the owner's, and Serve on the agent's port"

: > "$STUB_DIR/argv.log"
out="$(kb agent talk realtime --lang pt-BR 2>&1)" || die "talk realtime failed: $out"
for want in 'talk.realtime.mode "realtime"' 'talk.realtime.transport "gateway-relay"' 'talk.realtime.provider "openai"' \
    'talk.realtime.brain "agent-consult"' 'talk.realtime.providers.openai.model "gpt-live-1"' 'talk.speechLocale "pt-BR"'; do
  grep -qF "katabrain-openclaw config set $want --strict-json" "$STUB_DIR/argv.log" || die "talk realtime did not set $want"
done
: > "$STUB_DIR/argv.log"
out="$(kb agent talk local --lang auto 2>&1)" || die "talk local failed: $out"
grep -qF 'config set talk.realtime.mode "stt-tts"' "$STUB_DIR/argv.log" || die "talk local did not choose the phone's speech"
grep -qF 'config unset talk.speechLocale' "$STUB_DIR/argv.log" || die "--lang auto did not return to the phone's language"
out="$(kb agent talk local --lang 'pt"BR' 2>&1)" && die "a malformed language was accepted: $out"
ok "talk switches between realtime and the phone's speech, with the language, as kb's own change"

: > "$STUB_DIR/argv.log"
out="$(kb agent talk reset 2>&1)" || die "talk reset failed: $out"
grep -qF 'gateway call sessions.reset --params {"key":"agent:main:node-abc","expectedSessionId":"sid-1"}' "$STUB_DIR/argv.log" ||
  die "talk reset did not reset the phone's conversation at its current session"
! grep -q 'sessions.reset --params {"key":"agent:main:main"' "$STUB_DIR/argv.log" || die "talk reset touched the main conversation"
grep -q '1 phone conversation(s) start afresh' <<<"$out" || die "talk reset did not report: $out"
ok "talk reset starts each phone's conversation afresh, and nothing else"

: > "$STUB_DIR/argv.log"
out="$(kb agent phone off 2>&1)" || die "phone off failed: $out"
[[ ! -f "$STUB_DIR/serve" ]] || die "Tailscale still serves the gateway"
if grep -q 'config set gateway.bind' "$STUB_DIR/argv.log"; then die "phone off rebound the gateway the dashboard uses"; fi
grep -qF 'katabrain-openclaw config set gateway.trustedProxies ["127.0.0.1"] --strict-json' "$STUB_DIR/argv.log" ||
  die "phone off did not take only kb's address out of the trusted proxies"
rm -f "$STUB_DIR/config.gateway.trustedProxies"
grep -qx 'KATABRAIN_PHONE_HOST=' "$settings" || die "the settings still name the phone route"
if grep -q 'KATABRAIN_PHONE_PORT' "$settings"; then die "the retired phone port is still written"; fi
ok "phone off stops Serve, stops trusting it, and clears the setting"

# --- the dashboard -------------------------------------------------------------------

printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$1" > "%s/opened"\n' "$STUB_DIR" > "$work/opener"
chmod +x "$work/opener"
out="$(KATABRAIN_OPEN_BIN="$work/opener" kb open agent 2>&1)" || die "kb open agent failed: $out"
[[ "$(cat "$STUB_DIR/opened")" == "http://localhost:3998/#bootstrapToken=TESTONLY&bootstrapProfile=owner&gatewayUrl=ws%3A%2F%2Flocalhost%3A3998" ]] ||
  die "the dashboard link does not point at this machine's port: $(cat "$STUB_DIR/opened")"
assert_no_secret_in_argv "$(keychain gateway-token)"
ok "kb open agent opens OpenClaw's one-time link on the published port, without the token"

# --- the agent's own keys --------------------------------------------------------------

out="$(kb agent keys 2>&1)" || die "keys list failed: $out"
grep -q 'none yet' <<<"$out" || die "no keys was not said: $out"
out="$(printf 'x\n' | kb agent keys set PATH 2>&1)" && die "a name that is no credential's was accepted: $out"
out="$(printf 'x\n' | kb agent keys set ANTHROPIC_API_KEY 2>&1)" && die "a key kb provides itself was accepted: $out"
: > "$STUB_DIR/docker-env.log"; : > "$STUB_DIR/argv.log"
out="$(printf 'short\nsk-proj-TESTONLY-agent-key-000000\n' | kb agent keys set OPENAI_API_KEY 2>&1)" || die "keys set failed: $(printf "%s" "$out" | tail -5)"
grep -q 'expected one line' <<<"$out" || die "a malformed value was not refused before the good one: $out"
[[ "$(keychain agent-key-openai-api-key)" == sk-proj-TESTONLY-agent-key-000000 ]] || die "the key is not in the store"
grep -qx 'KATABRAIN_AGENT_KEYS=OPENAI_API_KEY' "$settings" || die "the key's name is not in the settings"
grep -qx 'agent-keys=OPENAI_API_KEY' "$STUB_DIR/docker-env.log" || die "the key did not reach the agent's Compose secret: $(grep -E '^(---|agent-keys)' "$STUB_DIR/docker-env.log" | tail -4) / $out"
grep -q 'exec -T agent katabrain-agent-finish' "$STUB_DIR/argv.log" || die "the agent was not finished with its new key"
assert_no_secret_in_argv sk-proj-TESTONLY-agent-key-000000
printf 'tvly-TESTONLY-00000000\n' | kb agent keys set TAVILY_API_KEY >/dev/null 2>&1 || die "a second key failed"
grep -qx 'KATABRAIN_AGENT_KEYS=OPENAI_API_KEY TAVILY_API_KEY' "$settings" || die "the second key's name was not added"
kb agent keys remove OPENAI_API_KEY >/dev/null 2>&1 || die "keys remove failed"
grep -qx 'KATABRAIN_AGENT_KEYS=TAVILY_API_KEY' "$settings" || die "the removed key's name stayed"
[[ ! -e "$STUB_DIR/keychain/com.katabrain.kbagent__agent-key-openai-api-key" ]] || die "the removed key stayed in the store"
ok "agent keys: only credential names kb does not provide, stored in the keychain, sent as one secret, never on a command line"

# --- Google -------------------------------------------------------------------------------

client_json="$work/client_secret.json"
printf '{"installed":{"client_id":"TESTONLY.apps.googleusercontent.com","client_secret":"GOCSPX-TESTONLY"}}' > "$client_json"
out="$(kb agent google client "$client_json" 2>&1)" || die "google client failed: $out"
cmp -s "$client_json" "$STUB_DIR/gog-client" || die "the OAuth client did not reach gog on stdin"
: > "$STUB_DIR/argv.log"
out="$(printf 'not-a-url\n' | kb agent google add you@example.com 2>&1)" && die "a redirect that is not localhost was accepted: $out"
redirect='http://localhost:51234/oauth2/callback?state=x&code=4/TESTONLY-code'
out="$(printf '%s\n' "$redirect" | kb agent google add you@example.com --services gmail,calendar 2>&1)" || die "google add failed: $out"
grep -q 'https://accounts.google.com/o/oauth2/auth' <<<"$out" || die "the sign-in link was not shown: $out"
grep -qx 'finish you@example.com gmail,calendar' "$STUB_DIR/gog" || die "the sign-in was not finished for that account: $(cat "$STUB_DIR/gog")"
[[ "$(cat "$STUB_DIR/gog-redirect")" == "$redirect" ]] || die "the redirect did not reach gog on stdin"
assert_no_secret_in_argv "4/TESTONLY-code" "GOCSPX-TESTONLY"
grep -qx 'KATABRAIN_GOOGLE_ACCOUNT=you@example.com' "$settings" || die "the account is not the agent's default"
jq -e '.agents.main.allowlist[] | select(.pattern == "/usr/local/bin/gog" and (.argPattern | test("gmail")))' \
  "$STUB_DIR/approvals-set" >/dev/null || die "read-only gog commands were not allowed: $(cat "$STUB_DIR/approvals-set")"
if jq -e '.agents.main.allowlist[] | select(.pattern == "/usr/local/bin/gog" and (.argPattern | test("send")))' "$STUB_DIR/approvals-set" >/dev/null; then
  die "the gog rule lets the agent send mail without an approval"
fi
ok "google: the client and the browser's redirect reach gog on stdin, reading mail needs no approval, sending does"

# --- an AlphaClaw agent, and a fresh one ---------------------------------------------------

mkdir -p "$STUB_DIR/vol/kbagent_agent-data/.alphaclaw"
printf 'OPENAI_API_KEY=sk-proj-TESTONLY-legacy-000000\nGITHUB_TOKEN=%s\nSETUP_PASSWORD=x\nGEMINI_API_KEY="AIzaTESTONLY000000"\nPATH=/evil\nEMPTY_KEY=\nALPHACLAW_ROOT_DIR=/data' "$AGENT_PAT" \
  > "$STUB_DIR/vol/kbagent_agent-data/.env"
out="$(kb up 2>&1)" && die "kb up started over an AlphaClaw volume: $out"
grep -q './kb agent reset' <<<"$out" || die "an AlphaClaw volume did not point at kb agent reset: $out"
[[ -d "$STUB_DIR/vol/kbagent_agent-data/.alphaclaw" ]] || die "kb up removed the AlphaClaw volume on its own"
: > "$STUB_DIR/argv.log"
out="$(KB_REPLACE_LEGACY_AGENT=1 kb up 2>&1)" || die "the update's kb up did not replace the AlphaClaw agent: $out"
[[ ! -d "$STUB_DIR/vol/kbagent_agent-data/.alphaclaw" ]] || die "the AlphaClaw volume is still there"
grep -qx 'KATABRAIN_TELEGRAM_CHAT_ID=' "$settings" && grep -qx 'KATABRAIN_GOOGLE_ACCOUNT=' "$settings" ||
  die "the old agent's pairing and Google account are still recorded"
[[ "$(keychain agent-key-openai-api-key)" == sk-proj-TESTONLY-legacy-000000 && "$(keychain agent-key-gemini-api-key)" == AIzaTESTONLY000000 ]] ||
  die "the AlphaClaw agent's provider keys were not kept"
grep -qx 'KATABRAIN_AGENT_KEYS=TAVILY_API_KEY OPENAI_API_KEY GEMINI_API_KEY' "$settings" ||
  die "the kept keys are not the agent's: $(grep '^KATABRAIN_AGENT_KEYS=' "$settings")"
grep -q 'kept the agent.s keys in .*: OPENAI_API_KEY GEMINI_API_KEY' <<<"$out" || die "the kept keys were not named: $out"
assert_no_secret_in_argv sk-proj-TESTONLY-legacy-000000 AIzaTESTONLY000000
grep -q 'exec -T agent katabrain-agent-finish' "$STUB_DIR/argv.log" || die "the fresh agent was not finished"
ok "an AlphaClaw volume stops kb up, except in the update, which replaces it with a fresh agent"

mkdir -p "$STUB_DIR/vol/kbagent_agent-data/.openclaw" "$STUB_DIR/vol/kbagent_gbrain-data"
: > "$STUB_DIR/argv.log"
out="$(printf 'n\n' | kb agent reset 2>&1)" && die "reset went ahead without a yes: $out"
[[ -d "$STUB_DIR/vol/kbagent_agent-data/.openclaw" ]] || die "a refused reset removed the volume"
out="$(kb agent reset --yes 2>&1)" || die "reset failed: $(tail -8 <<<"$out")"
[[ -s "$work/config/backup.last" ]] || die "reset took no backup first"
[[ ! -d "$STUB_DIR/vol/kbagent_agent-data/.openclaw" ]] || die "reset kept the agent's volume"
grep -q 'Next: ./kb agent pair' <<<"$out" || die "reset did not point at pairing: $out"
ok "agent reset asks, takes a backup, removes the agent's volume and starts a fresh agent"

echo "all agent checks passed"

#!/usr/bin/env bash
#
# Tests for images/agent/openclaw.sh (katabrain-openclaw): it hands openclaw the
# credentials the gateway has, from the Compose secrets. Credential-named files
# become variables; the agent's own keys (/run/secrets/agent-keys, a NAME=value
# line each) are read as data, never run as shell; a variable already set
# wins, and only credential names are taken, so none changes how a program
# loads. The files that stay files (the bot token, the workspace token) are
# not exported.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/secrets"
cat > "$work/bin/openclaw" <<'STUB'
#!/usr/bin/env bash
printf 'args=%s\n' "$*"
for v in OPENAI_API_KEY TAVILY_API_KEY ANTHROPIC_API_KEY OPENCLAW_GATEWAY_TOKEN TELEGRAM_BOT_TOKEN LD_PRELOAD NODE_OPTIONS \
    PLAIN_NAME ALREADY_SET_KEY OPENCLAW_STATE_DIR HOME; do
  printf '%s=%s\n' "$v" "${!v-unset}"
done
STUB
chmod +x "$work/bin/openclaw"

printf 'sk-ant-api03-TESTONLY' > "$work/secrets/ANTHROPIC_API_KEY"
printf 'gateway-TESTONLY' > "$work/secrets/OPENCLAW_GATEWAY_TOKEN"
printf '123456:TESTONLY' > "$work/secrets/telegram-bot-token"
cat > "$work/secrets/agent-keys" <<'KEYS'
OPENAI_API_KEY=sk-proj-TESTONLY-$(touch /tmp/kb-openclaw-pwned)=tail
LD_PRELOAD=/tmp/evil.so
NODE_OPTIONS=--require=/tmp/evil.js
PLAIN_NAME=not-a-credential
ALREADY_SET_KEY=from-file
not a pair
1BAD_KEY=x
KEYS
printf 'TAVILY_API_KEY=tvly-TESTONLY' >> "$work/secrets/agent-keys"

out="$(env -i PATH="$work/bin:$PATH" KATABRAIN_LIB_DIR="$root/images/shared" KATABRAIN_SECRETS_DIR="$work/secrets" \
  ALREADY_SET_KEY=from-env bash "$root/images/agent/openclaw.sh" memory index --force)"

grep -qx 'args=memory index --force' <<<"$out" || die "the arguments did not reach openclaw: $out"
grep -qxF 'OPENAI_API_KEY=sk-proj-TESTONLY-$(touch /tmp/kb-openclaw-pwned)=tail' <<<"$out" ||
  die "a key was not passed through verbatim (split at the first =): $out"
[[ ! -e /tmp/kb-openclaw-pwned ]] || die "a value in agent-keys was run as shell"
grep -qx 'TAVILY_API_KEY=tvly-TESTONLY' <<<"$out" || die "the last line, without a newline, was lost: $out"
grep -qx 'ALREADY_SET_KEY=from-env' <<<"$out" || die "a variable already set was overridden by agent-keys: $out"
grep -qx 'LD_PRELOAD=unset' <<<"$out" && grep -qx 'NODE_OPTIONS=unset' <<<"$out" && grep -qx 'PLAIN_NAME=unset' <<<"$out" ||
  die "a name that is not a credential's was taken from agent-keys: $out"
ok "the agent's keys reach openclaw as data; set variables and other names are kept out"

grep -qx 'ANTHROPIC_API_KEY=sk-ant-api03-TESTONLY' <<<"$out" && grep -qx 'OPENCLAW_GATEWAY_TOKEN=gateway-TESTONLY' <<<"$out" ||
  die "the model key and gateway token secrets were not passed: $out"
grep -qx 'TELEGRAM_BOT_TOKEN=unset' <<<"$out" || die "the bot token file became a variable: $out"
ok "credential secrets reach openclaw; the bot token stays a file"

grep -qx 'OPENCLAW_STATE_DIR=/data/.openclaw' <<<"$out" && grep -qx 'HOME=/data' <<<"$out" ||
  die "openclaw was not pointed at /data: $out"
ok "openclaw runs against the state on /data"

env -i PATH="$work/bin:$PATH" KATABRAIN_LIB_DIR="$root/images/shared" KATABRAIN_SECRETS_DIR="$work/missing" \
  bash "$root/images/agent/openclaw.sh" status >/dev/null || die "a missing secrets folder stopped the command"
ok "no secrets is not an error"

echo "all katabrain-openclaw checks passed"

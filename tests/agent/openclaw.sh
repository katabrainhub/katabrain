#!/usr/bin/env bash
#
# Tests for images/agent/openclaw.sh (katabrain-openclaw): it hands openclaw the
# provider keys AlphaClaw keeps in /data/.env, read as data the way AlphaClaw
# reads them, never run as shell; a variable already set wins, and none that
# changes how a program loads is taken.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

mkdir -p "$work/bin" "$work/data"
cat > "$work/bin/openclaw" <<'STUB'
#!/usr/bin/env bash
printf 'args=%s\n' "$*"
for v in OPENAI_API_KEY ANTHROPIC_API_KEY TELEGRAM_BOT_TOKEN LD_PRELOAD NODE_OPTIONS ALREADY_SET OPENCLAW_STATE_DIR; do
  printf '%s=%s\n' "$v" "${!v-unset}"
done
STUB
chmod +x "$work/bin/openclaw"

cat > "$work/data/.env" <<'ENV'
# AI provider keys
  OPENAI_API_KEY=sk-proj-TESTONLY-$(touch /tmp/kb-openclaw-pwned)=tail
ANTHROPIC_API_KEY=sk-ant-api03-TESTONLY
TELEGRAM_BOT_TOKEN=123456:TESTONLY
LD_PRELOAD=/tmp/evil.so
NODE_OPTIONS=--require=/tmp/evil.js
ALREADY_SET=from-file
not a pair
1BAD=x
ENV
printf 'LAST_LINE=no-newline' >> "$work/data/.env"

out="$(env -i PATH="$work/bin:$PATH" ALPHACLAW_ROOT_DIR="$work/data" ALREADY_SET=from-env \
  bash "$root/images/agent/openclaw.sh" memory index --force)"

grep -qx 'args=memory index --force' <<<"$out" || die "the arguments did not reach openclaw: $out"
grep -qxF 'OPENAI_API_KEY=sk-proj-TESTONLY-$(touch /tmp/kb-openclaw-pwned)=tail' <<<"$out" ||
  die "a key was not passed through verbatim (trimmed, split at the first =): $out"
[[ ! -e /tmp/kb-openclaw-pwned ]] || die "a value in .env was run as shell"
grep -qx 'ANTHROPIC_API_KEY=sk-ant-api03-TESTONLY' <<<"$out" && grep -qx 'TELEGRAM_BOT_TOKEN=123456:TESTONLY' <<<"$out" ||
  die "the other keys were not passed: $out"
grep -qx 'ALREADY_SET=from-env' <<<"$out" || die "a variable already set was overridden by .env: $out"
grep -qx 'LD_PRELOAD=unset' <<<"$out" && grep -qx 'NODE_OPTIONS=unset' <<<"$out" ||
  die "a loader variable was taken from .env: $out"
grep -qx 'OPENCLAW_STATE_DIR=/data/.openclaw' <<<"$out" || die "openclaw was not pointed at /data: $out"
ok "provider keys from .env reach openclaw as data; set variables and loader variables are kept out"

env -i PATH="$work/bin:$PATH" ALPHACLAW_ROOT_DIR="$work/missing" bash "$root/images/agent/openclaw.sh" status >/dev/null ||
  die "a missing .env stopped the command"
ok "a missing .env is not an error"

echo "all katabrain-openclaw checks passed"

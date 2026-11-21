#!/usr/bin/env bash
#
# Agent image tests against a built image: the pinned Gbrain client, AlphaClaw
# and OpenClaw versions, the runtime conventions, and nothing about a
# deployment baked in.
#
# Usage: tests/agent/image.sh <image>

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
image="${1:?usage: tests/agent/image.sh <image>}"
# shellcheck source=../../versions.env
source "$root/versions.env"

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

in_image() { docker run --rm --entrypoint bash "$image" -c "$1"; }

[[ "$(in_image 'gbrain --version')" == "gbrain $GBRAIN_VERSION" ]] || die "gbrain is not $GBRAIN_VERSION"
[[ "$(in_image 'readlink -f "$(command -v gbrain)"')" == /opt/gbrain/bin/gbrain ]] || die "gbrain is not /opt/gbrain/bin/gbrain"
ok "Gbrain thin client $GBRAIN_VERSION at /opt/gbrain/bin/gbrain"

versions="$(in_image 'cd /app && node -e "const f=require(\"fs\");const v=p=>JSON.parse(f.readFileSync(p)).version;console.log(v(\"node_modules/@chrysb/alphaclaw/package.json\"),v(\"node_modules/openclaw/package.json\"))"')"
[[ "$versions" == "$ALPHACLAW_VERSION $OPENCLAW_VERSION" ]] || die "installed alphaclaw/openclaw are $versions"
ok "AlphaClaw $ALPHACLAW_VERSION with OpenClaw $OPENCLAW_VERSION"

in_image 'test ! -e /opt/gbrain/test/katabrain-thin-client-probe.test.ts && ! grep -RFq KATABRAIN_PATCH /opt/gbrain/src' ||
  die "the runtime tree carries the probe or a retired patch marker"
in_image 'test -x /usr/local/bin/agent-selfcheck && test -x /usr/local/bin/katabrain-entrypoint' ||
  die "selfcheck or entrypoint missing"
ok "pristine runtime tree; selfcheck and entrypoint installed"

env_dump="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$image")"
for want in ALPHACLAW_ROOT_DIR=/data GBRAIN_HOME=/data "GBRAIN_VERSION=$GBRAIN_VERSION" "OPENCLAW_VERSION=$OPENCLAW_VERSION"; do
  grep -Fxq "$want" <<<"$env_dump" || die "image environment lacks $want"
done
for unwanted in GBRAIN_REMOTE_ISSUER_URL GBRAIN_REMOTE_MCP_URL GBRAIN_REMOTE_CLIENT_ID GBRAIN_REMOTE_CLIENT_SECRET DATABASE_URL; do
  if grep -q "^$unwanted=" <<<"$env_dump"; then die "image bakes $unwanted"; fi
done
[[ "$(docker inspect --format '{{json .Config.Entrypoint}} {{json .Config.Cmd}}' "$image")" == '["/usr/bin/tini","--","/usr/local/bin/katabrain-entrypoint"] ["alphaclaw","start"]' ]] ||
  die "unexpected entrypoint or command"
ok "runtime conventions hold and no brain URL or credential is baked in"

if docker history --no-trunc "$image" | grep -E 'sk-[A-Za-z0-9]|postgres(ql)?://|github_pat_|ghp_[A-Za-z0-9]'; then
  die "credential-shaped content in the image history"
fi
ok "no credential-shaped content in the image history"

echo "all agent image checks passed"

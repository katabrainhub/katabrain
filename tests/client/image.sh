#!/usr/bin/env bash
#
# The client layer (images/client) as an existing OpenClaw image would use it:
# copied with COPY --from into node:<pinned>-slim, then the thin client, the
# relay started on demand towards a stand-in brain on a Docker network, the
# secret read from a Compose-style secret file, and katabrain-verify's report.
#
# Usage: tests/client/image.sh <client image>

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
client="${1:?usage: tests/client/image.sh <client image>}"
# shellcheck source=../../versions.env
source "$root/versions.env"

probe="katabrain-client-probe:test"
net="kb-client-probe-$$"
work="$(mktemp -d)"
cleanup() {
  docker rm -f "$net-brain" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
  docker image rm "$probe" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

# An "existing OpenClaw image": the pinned Node base and the one COPY line.
docker build -q -t "$probe" - >/dev/null <<EOF
FROM node:${NODE_VERSION}-slim@${NODE_DIGEST}
COPY --from=${client} /opt/katabrain /opt/katabrain
EOF
in_probe() { docker run --rm "$@"; }

# --- The layer ------------------------------------------------------------------

files="$(in_probe "$probe" bash -c 'cd /opt/katabrain && find . -type f | sort')"
for want in ./VERSION ./bin/gbrain ./bin/gbrain-thin ./bin/katabrain-verify ./bin/katabrain-openclaw-setup \
    ./lib/brain-relay.js ./lib/workspace.history ./workspace/hooks/katabrain/memory-contract/AGENTS.md \
    ./workspace/hooks/katabrain/governance/AGENTS.md \
    ./workspace/skills/capture/SKILL.md \
    ./workspace/skills/query/SKILL.md; do
  grep -qx "$want" <<<"$files" || die "the layer lacks $want"
done
[[ "$(in_probe "$probe" /opt/katabrain/bin/gbrain --version)" == "gbrain $GBRAIN_VERSION" ]] ||
  die "the thin client is not gbrain $GBRAIN_VERSION"
[[ "$(in_probe "$probe" head -1 /opt/katabrain/VERSION)" == "gbrain $GBRAIN_VERSION" ]] || die "VERSION is wrong"
in_probe "$probe" bash -c '! grep -rq "{{GBRAIN}}" /opt/katabrain/workspace &&
  grep -q "/opt/katabrain/bin/gbrain capture" /opt/katabrain/workspace/skills/capture/SKILL.md' ||
  die "the workspace files do not name /opt/katabrain/bin/gbrain"
ok "the layer: the pinned thin client, its tools, and workspace files rendered for /opt/katabrain"

# --- The relay, on demand ------------------------------------------------------------
#
# A stand-in brain on its own network, answering every request with the Host
# header it saw. The relay must make it localhost:3131 inside the probe.

docker network create "$net" >/dev/null
docker run -d --name "$net-brain" --network "$net" --network-alias gbrain \
  "node:${NODE_VERSION}-slim@${NODE_DIGEST}" node -e '
    require("http").createServer((q, r) => r.end("brain saw host " + q.headers.host)).listen(3131, "0.0.0.0");' >/dev/null
sleep 1
out="$(in_probe --network "$net" -e KATABRAIN_BRAIN_RELAY=gbrain:3131 "$probe" bash -c '
  /opt/katabrain/bin/gbrain --version >/dev/null
  node -e "fetch(\"http://localhost:3131/\").then(r => r.text()).then(t => console.log(t), e => console.log(\"no answer: \" + e.message))"
  /opt/katabrain/bin/gbrain --version >/dev/null
  for f in /proc/[0-9]*/cmdline; do tr "\0" " " < "$f" 2>/dev/null; echo; done > /tmp/procs
  echo "relays: $(grep -c "^node /opt/katabrain/lib/brain-relay.js" /tmp/procs)"')"
grep -qx 'brain saw host localhost:3131' <<<"$out" || die "the relay did not make the brain localhost:3131: $out"
grep -qx 'relays: 1' <<<"$out" || die "a second call started a second relay: $out"
ok "the first call starts one relay that makes the brain localhost:3131; later calls reuse it"

# --- katabrain-verify ----------------------------------------------------------------------

out="$(in_probe "$probe" /opt/katabrain/bin/katabrain-verify 2>&1)" && die "verify passed without any configuration"
grep -q '^FAIL not set: GBRAIN_HOME' <<<"$out" || die "verify did not name the missing variables: $out"
ok "verify fails, naming what is missing, on an unconfigured container"

printf 'probe-secret-TESTONLY' > "$work/GBRAIN_REMOTE_CLIENT_SECRET"
chmod 0644 "$work/GBRAIN_REMOTE_CLIENT_SECRET"
out="$(in_probe --network "$net" -v "$work:/run/secrets:ro" -e GBRAIN_HOME=/tmp/katabrain \
  -e GBRAIN_REMOTE_ISSUER_URL=http://localhost:3131/ -e GBRAIN_REMOTE_MCP_URL=http://localhost:3131/mcp \
  -e GBRAIN_REMOTE_CLIENT_ID=gbrain_cl_beef -e KATABRAIN_BRAIN_RELAY=gbrain:3131 \
  "$probe" /opt/katabrain/bin/katabrain-verify 2>&1)" && die "verify passed against a brain that is not one"
for want in "PASS thin client gbrain $GBRAIN_VERSION" "PASS GBRAIN_HOME and the four GBRAIN_REMOTE_* variables are set" \
    "PASS issuer http://localhost:3131/, reached through the relay to gbrain:3131" "FAIL no thin-client profile"; do
  grep -qF "$want" <<<"$out" || die "verify lacks '$want': $out"
done
if grep -q 'probe-secret-TESTONLY' <<<"$out"; then die "verify printed the secret"; fi
ok "verify reads the secret from /run/secrets, checks the issuer and relay, and points at the missing profile"

out="$(in_probe "$probe" /opt/katabrain/bin/katabrain-openclaw-setup 2>&1)" && die "setup ran without OpenClaw"
grep -q 'openclaw is not on PATH' <<<"$out" || die "setup did not explain the missing OpenClaw: $out"
ok "setup refuses, with the reason, where OpenClaw is not installed"

echo "all client layer checks passed"

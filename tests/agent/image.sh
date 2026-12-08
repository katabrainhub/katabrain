#!/usr/bin/env bash
#
# Agent image tests against a built image: the pinned Gbrain client and
# OpenClaw version, the runtime conventions, and nothing about a deployment
# baked in.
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

versions="$(in_image 'cd /app && node -e "console.log(require(\"/app/node_modules/openclaw/package.json\").version)"')"
[[ "$versions" == "$OPENCLAW_VERSION" ]] || die "installed openclaw is $versions"
in_image 'test ! -e /app/node_modules/@chrysb' || die "AlphaClaw is still installed"
# What kb doctor reads: the same, and the bundled official plugins at the
# gateway's version.
versions="$(in_image 'katabrain-agent-versions')"
grep -qx "openclaw $OPENCLAW_VERSION" <<<"$versions" ||
  die "katabrain-agent-versions reports: $(head -2 <<<"$versions" | tr '\n' ' ')"
grep -q '^plugin @openclaw/' <<<"$versions" || die "katabrain-agent-versions lists no official plugin"
in_image 'bash -n /usr/local/bin/katabrain-openclaw && grep -q "OPENCLAW_STATE_DIR=\"\$OPENCLAW_DIR\"" /usr/local/bin/katabrain-openclaw' ||
  die "katabrain-openclaw is missing or does not target /data"
if grep '^plugin @openclaw/' <<<"$versions" | grep -vq " $OPENCLAW_VERSION\$"; then
  die "a bundled plugin is not at $OPENCLAW_VERSION: $(grep '^plugin' <<<"$versions" | grep -v " $OPENCLAW_VERSION\$" | head -1)"
fi
ok "OpenClaw $OPENCLAW_VERSION, no AlphaClaw, its bundled plugins at the same version"

# gog, for OpenClaw's gog skill: in the image, root-owned, so the agent runs it
# and cannot change it; its store is on the volume.
[[ "$(in_image 'gog --version' | cut -d' ' -f1)" == "v$GOG_VERSION" ]] || die "gog is not $GOG_VERSION"
[[ "$(in_image 'stat -c "%U %a" "$(command -v gog)"')" == "root 755" ]] || die "gog is not root-owned 0755"
[[ "$(in_image 'echo $GOG_CONFIG_DIR')" == /data/.config/gogcli ]] || die "gog's store is not on the volume"
ok "gog $GOG_VERSION in /usr/local/bin, which the agent can run and not change"

# The thin client comes from the client layer, which builds and tests it: one
# compiled file and its VERSION, no Gbrain source tree, owned by root.
[[ "$(in_image 'cd /opt/gbrain && find . -mindepth 1 | sort | tr "\n" " "')" == "./VERSION ./bin ./bin/gbrain " ]] ||
  die "/opt/gbrain holds more than the client layer's thin client: $(in_image 'find /opt/gbrain | head -5')"
in_image "grep -qx 'commit $GBRAIN_COMMIT' /opt/gbrain/VERSION && test ! -L /opt/gbrain/bin/gbrain &&
  test \"\$(stat -c %U:%a /opt/gbrain/bin/gbrain)\" = root:755" ||
  die "the thin client is not the client layer's root-owned binary at $GBRAIN_COMMIT"
in_image 'test -x /usr/local/bin/agent-selfcheck && test -x /usr/local/bin/katabrain-entrypoint' ||
  die "selfcheck or entrypoint missing"
ok "the client layer's thin client at the pinned commit, no source tree; selfcheck and entrypoint installed"

in_image 'test -x /usr/local/bin/katabrain-agent-finish && test -x /usr/local/bin/katabrain-agent-pair &&
  test -x /usr/local/bin/katabrain-agent-onboard && test -x /usr/local/bin/katabrain-agent-sync &&
  test -x /usr/local/bin/katabrain-gog && command -v flock >/dev/null &&
  grep -q katabrain_load_secrets /usr/local/lib/katabrain/secrets.sh &&
  grep -q katabrain_load_agent_keys /usr/local/lib/katabrain/secrets.sh &&
  grep -q "  hooks/katabrain/memory-contract/AGENTS.md\$" /usr/local/lib/katabrain/workspace.history &&
  node --check /usr/local/lib/katabrain/brain-relay.js' ||
  die "finish, pair, onboard, the sync, the secrets loaders or the brain relay is missing"
sha() { if command -v sha256sum >/dev/null; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi; }
for f in hooks/katabrain/memory-contract/AGENTS.md hooks/katabrain/governance/AGENTS.md skills/capture/SKILL.md skills/query/SKILL.md; do
  [[ "$(in_image "sha256sum /opt/katabrain/workspace/$f" | cut -d' ' -f1)" == \
     "$(sed 's#{{GBRAIN}}#/opt/gbrain/bin/gbrain#g' "$root/images/shared/openclaw-workspace/$f" | sha)" ]] ||
    die "the image's workspace/$f differs from the repository's"
done
ok "finish, pair, onboard, the sync, the brain relay and the reviewed workspace files are installed"

# The entrypoint loads Compose secrets and starts the relay; the relay answers
# on localhost with the brain's port (no brain behind it here, so the
# connection is accepted, then closed).
secrets_dir="$(mktemp -d)"
trap 'rm -rf "$secrets_dir"' EXIT
printf 'test-gateway-token-00000000000000' > "$secrets_dir/OPENCLAW_GATEWAY_TOKEN"
printf 'TEST_SEARCH_API_KEY=test-agent-key-0000' > "$secrets_dir/agent-keys"
chmod 0755 "$secrets_dir"; chmod 0644 "$secrets_dir"/*
out="$(docker run --rm -v "$secrets_dir:/run/secrets:ro" -e KATABRAIN_BRAIN_RELAY=gbrain:3131 \
  -e KATABRAIN_SELFCHECK_BIN=/bin/true "$image" bash -c '
    echo "secret=$OPENCLAW_GATEWAY_TOKEN key=$TEST_SEARCH_API_KEY"
    for i in $(seq 1 50); do (exec 3<>/dev/tcp/127.0.0.1/3131) 2>/dev/null && { echo relay-listening; exit 0; }; sleep 0.1; done
    echo relay-missing' 2>&1)"
grep -qx 'secret=test-gateway-token-00000000000000 key=test-agent-key-0000' <<<"$out" && grep -qx relay-listening <<<"$out" ||
  die "the entrypoint did not load the secrets and start the relay: $out"
ok "the entrypoint loads Compose secrets and the agent's keys, and starts the brain relay on localhost"

env_dump="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$image")"
for want in OPENCLAW_STATE_DIR=/data/.openclaw OPENCLAW_CONFIG_PATH=/data/.openclaw/openclaw.json GBRAIN_HOME=/data \
    "GBRAIN_VERSION=$GBRAIN_VERSION" "OPENCLAW_VERSION=$OPENCLAW_VERSION"; do
  grep -Fxq "$want" <<<"$env_dump" || die "image environment lacks $want"
done
for unwanted in GBRAIN_REMOTE_ISSUER_URL GBRAIN_REMOTE_MCP_URL GBRAIN_REMOTE_CLIENT_ID GBRAIN_REMOTE_CLIENT_SECRET DATABASE_URL; do
  if grep -q "^$unwanted=" <<<"$env_dump"; then die "image bakes $unwanted"; fi
done
[[ "$(docker inspect --format '{{json .Config.Entrypoint}} {{json .Config.Cmd}}' "$image")" == '["/usr/bin/tini","--","/usr/local/bin/katabrain-entrypoint"] ["katabrain-openclaw","gateway","run"]' ]] ||
  die "unexpected entrypoint or command"
ok "runtime conventions hold and no brain URL or credential is baked in"

if docker history --no-trunc "$image" | grep -E 'sk-[A-Za-z0-9]|postgres(ql)?://|github_pat_|ghp_[A-Za-z0-9]'; then
  die "credential-shaped content in the image history"
fi
ok "no credential-shaped content in the image history"

# The agent runs as its own user (docs/adr/0001-agent-privileges.md).
[[ "$(in_image 'echo "$(id -u agent):$(id -g agent)"')" == "1001:1001" ]] || die "no agent user with uid and gid 1001"
[[ "$(in_image 'stat -c %U /data /home/agent | sort -u')" == agent ]] || die "/data or /home/agent is not the agent user's"
in_image 'test "$(stat -c %U /opt/gbrain/bin/gbrain /usr/local/bin/gog /usr/local/bin/katabrain-agent-sync /usr/local/bin/katabrain-openclaw | sort -u)" = root &&
  test ! -e /usr/local/bin/git && test ! -e /usr/local/bin/systemctl' ||
  die "a program the agent runs is not root's, or AlphaClaw's shims are back"
for f in katabrain-agent-finish katabrain-agent-pair katabrain-agent-onboard katabrain-agent-sync katabrain-gog \
    katabrain-agent-versions katabrain-openclaw katabrain-agent-spend agent-selfcheck; do
  in_image "grep -q 'katabrain_as_agent \"\$0\" \"\$@\"' /usr/local/bin/$f" || die "$f does not drop to the agent user"
done
# Started as root, as docker compose exec starts it, a program runs as the agent.
[[ "$(docker run --rm --entrypoint katabrain-openclaw "$image" --version 2>/dev/null | tail -1)" == *"OpenClaw $OPENCLAW_VERSION"* ]] ||
  die "katabrain-openclaw does not run after dropping"
[[ "$(docker run --rm --entrypoint bash "$image" -c 'source /usr/local/lib/katabrain/as-agent.sh; katabrain_as_agent id -un')" == agent ]] ||
  die "katabrain_as_agent does not drop to the agent user"
# The entrypoint runs its command as the agent, whatever it does first.
[[ "$(docker run --rm "$image" id -un 2>/dev/null | tail -1)" == agent ]] || die "the entrypoint does not run its command as the agent user"
ok "the agent runs as its own user: kb's programs and the entrypoint's command drop to it, and what it runs is root's"

echo "all agent image checks passed"

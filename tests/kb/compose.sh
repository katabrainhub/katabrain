#!/usr/bin/env bash
#
# compose.yaml, rendered by the real Compose with placeholder values: the
# promises its comments make. Needs docker compose and jq; no daemon work.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

render() {
  (
    set -a
    # shellcheck source=../../versions.env
    source "$root/versions.env"
    set +a
    export COMPOSE_PROJECT_NAME=kbconfigcheck KATABRAIN_PORT=3999 KATABRAIN_CONFIG_DIR="/tmp/kb config"
    # What kb_compose_env derives: localhost unless a test says otherwise.
    export KATABRAIN_BRAIN_URL="${KATABRAIN_BRAIN_URL:-http://localhost:3999}"
    export KATABRAIN_BRAIN_RELAY_TARGET="${KATABRAIN_BRAIN_RELAY_TARGET-gbrain:3999}"
    export KATABRAIN_AGENT_TOOLS_DIR="/tmp/kb config/agent-tools"
    local v
    for v in POSTGRES_PASSWORD DATABASE_URL OPENAI_API_KEY ANTHROPIC_API_KEY ADMIN_TOKEN GITHUB_PAT \
        GATEWAY_TOKEN AGENT_CLIENT_SECRET GOG_KEYRING_PASSWORD TELEGRAM_BOT_TOKEN AGENT_GITHUB_PAT \
        AGENT_KEYS TUNNEL_TOKEN; do
      export "KATABRAIN_SECRET_$v=placeholder-$v" "KATABRAIN_REV_$v=rev-$v"
    done
    docker compose -f "$root/compose.yaml" config --format json "$@"
  )
}

if (cd "$root" && env -u GBRAIN_VERSION KATABRAIN_BRAIN_URL=http://localhost:1 docker compose -f compose.yaml config >/dev/null 2>&1); then
  die "compose.yaml must refuse to render without the pins (plain docker compose, not ./kb)"
fi
ok "plain docker compose, without kb, is refused"

config="$(render)"
q() { jq -r "$1" <<<"$config"; }

[[ "$(q '.services.gbrain.ports | map(.host_ip) | unique | join(",")')" == 127.0.0.1 ]] ||
  die "the brain must publish on 127.0.0.1 only"
[[ "$(q '.services.postgres.ports // [] | length')" == 0 ]] || die "Postgres must not publish a port"
ok "only the brain listens, on loopback"

[[ "$(q '.services.postgres.networks | keys | join(",")')" == db ]] || die "Postgres must be on the db network only"
[[ "$(q '.networks.db.internal')" == true ]] || die "the db network must be internal"
ok "Postgres is reachable from the brain alone and has no internet route"

[[ "$(q '.services.gbrain.secrets | map(.target) | sort | join(",")')" == \
   ANTHROPIC_API_KEY,DATABASE_URL,GBRAIN_ADMIN_BOOTSTRAP_TOKEN,GBRAIN_GITHUB_PAT,OPENAI_API_KEY ]] ||
  die "the brain's secrets changed: $(q '.services.gbrain.secrets | map(.target) | join(",")')"
if q '.services[].environment // {} | to_entries[] | .value' | grep -q placeholder-; then
  die "a secret leaked into a service's environment"
fi
ok "secrets arrive as files, under the names Gbrain reads, never as environment"

[[ "$(q '[.services[].labels["io.katabrain.kb"], .volumes[].labels["io.katabrain.kb"]] | unique | join(",")')" == 1 ]] ||
  die "every service and volume must carry io.katabrain.kb"
ok "every container and volume is labeled as kb's"

for service in postgres gbrain; do
  [[ "$(q ".services.$service.cap_drop | join(\",\")")" == ALL &&
     "$(q ".services.$service.cap_add | sort | join(\",\")")" == CHOWN,DAC_OVERRIDE,FOWNER,SETGID,SETUID &&
     "$(q ".services.$service.security_opt | join(\",\")")" == *no-new-privileges:true* ]] ||
    die "$service must keep only the capabilities its privilege drop takes, and forbid gaining more"
done
ok "Postgres and the brain keep only what their privilege drop needs, and cannot gain more"

[[ "$(q '.services.gbrain.environment.GBRAIN_PUBLIC_URL')" == http://localhost:3999 &&
   "$(q '.services.gbrain.environment.PORT')" == 3999 ]] ||
  die "the brain must listen on the port its public URL names, inside and out"
[[ "$(q '.services.gbrain.pull_policy')" == never ]] || die "the brain image must never be pulled"
ok "the brain's issuer URL works inside and outside its container"

# The agent, with its profile on.
config="$(COMPOSE_PROFILES=agent KATABRAIN_AGENT_PORT=3998 render)"
[[ "$(q '.services.agent.networks | keys | join(",")')" == default ]] ||
  die "the agent must be on the default network only, never the one Postgres is on"
[[ "$(q '.services.agent.ports | map(.host_ip) | unique | join(",")')" == 127.0.0.1 ]] ||
  die "the agent must publish on 127.0.0.1 only"
[[ "$(q '.services.agent.secrets | map(.target) | sort | join(",")')" == \
   ANTHROPIC_API_KEY,GBRAIN_REMOTE_CLIENT_SECRET,GOG_KEYRING_PASSWORD,OPENCLAW_GATEWAY_TOKEN,agent-keys,telegram-bot-token,workspace-github-token ]] ||
  die "the agent's secrets changed: $(q '.services.agent.secrets | map(.target) | join(",")')"
# Each secret is the agent user's alone.
[[ "$(q '.services.agent.secrets | map("\(.uid):\(.mode)") | unique | join(",")')" =~ ^1001:(256|0?400)$ ]] ||
  die "every agent secret must be owned by the agent user (1001), mode 0400: $(q '.services.agent.secrets | map("\(.uid):\(.mode)") | unique | join(",")')"
# The gateway, and nothing else, on the agent's port.
[[ "$(q '.services.agent.ports | map("\(.published):\(.target)") | join(",")')" == 3998:18789 ]] ||
  die "the agent must publish the gateway alone, on its port: $(q '.services.agent.ports | map("\(.published):\(.target)") | join(",")')"
[[ "$(q '.services.agent.environment.KATABRAIN_BRAIN_RELAY')" == gbrain:3999 &&
   "$(q '.services.agent.environment.GBRAIN_REMOTE_ISSUER_URL')" == http://localhost:3999/ ]] ||
  die "the agent must reach the brain as http://localhost:<brain port> through its relay"
if q '.services.agent.environment | to_entries[] | .value' | grep -q placeholder-; then
  die "a secret leaked into the agent's environment"
fi
[[ "$(q '.services.agent.build.additional_contexts.client')" == service:client &&
   "$(q '.services.client.scale')" == 0 && "$(q '.services.client.ports // [] | length')" == 0 &&
   "$(q '.services.client.secrets // [] | length')" == 0 ]] ||
  die "the agent must build from the client layer's service, which never runs and holds nothing"
[[ "$(q '.services.agent.security_opt | join(",")')" == *no-new-privileges:true* &&
   "$(q '.services.agent.cap_drop | sort | join(",")')" == AUDIT_WRITE,MKNOD,NET_RAW,SETFCAP,SYS_CHROOT ]] ||
  die "the agent must not gain privileges, and must drop the capabilities it never uses"
ok "the agent: the gateway on loopback only, off the database network, its secrets as files, the brain through its relay"

[[ -z "$(q '.services.tunnel // empty')" ]] || die "the tunnel must run only when its profile is on"
# Remote access on: the tunnel's profile, kb's https URL and no relay.
config="$(COMPOSE_PROFILES=agent,tunnel KATABRAIN_AGENT_PORT=3998 KATABRAIN_BRAIN_URL=https://brain.example.test \
  KATABRAIN_BRAIN_RELAY_TARGET='' render)"
[[ "$(q '.services.tunnel.ports // [] | length')" == 0 ]] || die "the tunnel must not publish a port"
[[ "$(q '.services.tunnel.networks | keys | join(",")')" == default ]] || die "the tunnel must be off the database network"
[[ "$(q '.services.tunnel.secrets | map(.target) | join(",")')" == TUNNEL_TOKEN &&
   "$(q '.services.tunnel.environment.TUNNEL_TOKEN_FILE')" == /run/secrets/TUNNEL_TOKEN &&
   "$(q '.services.tunnel.environment.TUNNEL_TOKEN // empty')" == "" ]] ||
  die "the tunnel token must arrive as a file"
[[ "$(q '.services.tunnel.command | join(" ")')" == *"--metrics 127.0.0.1:20241"* ]] ||
  die "the tunnel's metrics must stay on its loopback"
[[ "$(q '.services.tunnel.read_only')" == true && "$(q '.services.tunnel.cap_drop | join(",")')" == ALL ]] ||
  die "the tunnel must run read-only, without capabilities"
[[ "$(q '.services.gbrain.environment.GBRAIN_PUBLIC_URL')" == https://brain.example.test &&
   "$(q '.services.agent.environment.GBRAIN_REMOTE_ISSUER_URL')" == https://brain.example.test/ &&
   "$(q '.services.agent.environment.KATABRAIN_BRAIN_RELAY')" == "" ]] ||
  die "with remote access on, the brain and the agent must use the https URL, without the relay"
if q '.services[].environment // {} | to_entries[] | .value' | grep -q placeholder-; then
  die "a secret leaked into a service's environment"
fi
ok "the tunnel: its profile only, no port, its token as a file, read-only; the brain and agent move to https"

# Every service that mounts secrets names each one's digest in its label, in
# mount order, so a rotation recreates exactly the services that use it.
mismatch="$(q '.services | to_entries[] | select(.value.secrets) |
  select((.value.labels["io.katabrain.secrets"] // "") != (.value.secrets | map("rev-" + (.source | ascii_upcase)) | join("."))) | .key')"
[[ -z "$mismatch" ]] || die "these services' io.katabrain.secrets label does not match the secrets they mount: $mismatch"
if q '.services[].labels // {} | to_entries[] | .value' | grep -q placeholder-; then
  die "a secret value reached a label"
fi
ok "each service labels the digests of exactly the secrets it mounts"

[[ "$(q '.services.agent.volumes[] | select(.target == "/opt/owner-tools") | "\(.type) \(.source) \(.read_only)"')" == "bind /tmp/kb config/agent-tools true" ]] ||
  die "the agent's tools folder must be mounted read-only at /opt/owner-tools"
ok "the agent's tools folder is mounted read-only"

echo "all compose checks passed"

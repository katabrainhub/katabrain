#!/usr/bin/env bash
#
# The libsecret store against a real keyring: kb setup stores every secret with
# the real secret-tool, and a client launcher reads its secret back the same
# way. Docker and the network are still stubbed.
#
# Needs secret-tool and an unlocked Secret Service; CI runs it inside
#   dbus-run-session -- bash -c 'printf x | gnome-keyring-daemon --unlock --components=secrets; tests/kb/libsecret.sh'

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
stubs="$root/tests/kb/stubs"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

export STUB_DIR="$work/stub"
mkdir -p "$STUB_DIR"
instance="kblibsecret$$"
service="com.katabrain.$instance"
cleanup_keyring() {
  local name
  for name in openai-api-key anthropic-api-key github-pat admin-token postgres-password; do
    secret-tool clear service "$service" account "$name" 2>/dev/null || true
  done
  secret-tool clear service "$service.clients" account fixture 2>/dev/null || true
}
trap 'cleanup_keyring; rm -rf "$work"' EXIT

readonly PAT="github_pat_TESTONLY0000000000000000000000"
readonly OPENAI="sk-proj-TESTONLY000000000000000000"
readonly ANTHROPIC="sk-ant-api03-TESTONLY000000000000000"

# No KATABRAIN_KEYSTORE: kb must find the keyring on its own.
out="$(printf '%s\n' you/knowledge main "$PAT" "$OPENAI" "$ANTHROPIC" |
  env NO_COLOR=1 KATABRAIN_INSTANCE="$instance" KATABRAIN_CONFIG_DIR="$work/config" \
    KATABRAIN_CURL_BIN="$stubs/curl" KATABRAIN_DOCKER_BIN="$stubs/docker" KATABRAIN_PORT=3990 \
    "$root/kb" setup --brain-only 2>&1)" || die "setup failed: $out"
grep -qx 'KATABRAIN_KEYSTORE=libsecret' "$work/config/settings.env" ||
  die "kb did not choose the running keyring: $(grep KEYSTORE "$work/config/settings.env")"
[[ "$(secret-tool lookup service "$service" account openai-api-key)" == "$OPENAI" &&
   "$(secret-tool lookup service "$service" account github-pat)" == "$PAT" ]] || die "keys are not in the keyring"
[[ "$(secret-tool lookup service "$service" account admin-token)" =~ ^[0-9a-f]{64}$ ]] || die "admin token not in the keyring"
if [[ -e "$work/config/secrets" ]] || grep -rqF "$OPENAI" "$work/config"; then
  die "a secret landed in a file despite the keyring"
fi
ok "setup finds the keyring and stores every secret in it, none in files"

# The launcher reads its client secret from the same keyring.
printf '%s' client-secret-TESTONLY-libsecret | secret-tool store --label=test service "$service.clients" account fixture
client_dir="$work/config/clients/fixture" skill="$work/skill/katabrain-memory"
mkdir -p "$client_dir" "$skill/scripts"
cp "$root/clients/katabrain-memory/scripts/gbrain" "$skill/scripts/gbrain"
printf 'KATABRAIN_CLIENT_DIR=%s\n' "$client_dir" > "$skill/scripts/client.conf"
cat > "$client_dir/client.env" <<EOF
KATABRAIN_CLIENT_NAME=fixture
KATABRAIN_CLIENT_TARGET=codex
KATABRAIN_CLIENT_ID=gbrain_cl_beef
KATABRAIN_BRAIN_URL=http://localhost:3990
KATABRAIN_BRAIN_CONTAINER=$instance-gbrain-1
KATABRAIN_CLIENT_IMAGE=katabrain-local/gbrain:0.0.0
KATABRAIN_KEYSTORE=libsecret
KATABRAIN_SECRET_SERVICE=$service.clients
KATABRAIN_DOCKER=$stubs/docker
EOF
"$skill/scripts/gbrain" search x >/dev/null || die "the launcher could not read its secret from the keyring"
grep -qx 'GBRAIN_REMOTE_CLIENT_SECRET' "$STUB_DIR/docker-env.log" || die "the secret did not reach docker's environment"
if grep -Fq client-secret-TESTONLY "$STUB_DIR/argv.log"; then die "the client secret reached a command line"; fi
ok "the launcher reads its secret from the keyring and passes it by name"

echo "all libsecret checks passed"

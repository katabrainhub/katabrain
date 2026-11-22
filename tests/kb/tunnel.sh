#!/usr/bin/env bash
#
# kb tunnel against the stubs, with https://brain.example.test answering from
# fixture files: the token is checked locally and never reaches a command
# line; remote access stays off, and the tunnel stopped, while /admin is not
# behind Cloudflare Access; once it is, the brain, its clients and the agent
# move to the https URL; check, doctor and the alerts catch an exposed
# dashboard; restore --test stays on localhost; off moves everything back.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
stubs="$root/tests/kb/stubs"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

export STUB_DIR="$work/stub"
mkdir -p "$STUB_DIR/site"

readonly PAT="github_pat_TESTONLY0000000000000000000000"
readonly OPENAI="sk-proj-TESTONLY000000000000000000"
readonly ANTHROPIC="sk-ant-api03-TESTONLY000000000000000"
readonly HOST=brain.example.test
TOKEN="$(printf '{"a":"0123456789abcdef0123456789abcdef","t":"01234567-89ab-4def-8123-456789abcdef","s":"VEVTVE9OTFktdHVubmVsLXNlY3JldC0wMDAwMDAwMA=="}' |
  openssl base64 -A)"
readonly TOKEN

kb() {
  env NO_COLOR=1 KATABRAIN_INSTANCE=kbtunnel KATABRAIN_CONFIG_DIR="$work/config" \
    KATABRAIN_KEYSTORE=keychain KATABRAIN_SECURITY_BIN="$stubs/security" \
    KATABRAIN_CURL_BIN="$stubs/curl" KATABRAIN_DOCKER_BIN="$stubs/docker" KATABRAIN_PORT=3999 \
    KATABRAIN_CLAUDE_SKILLS_DIR="$work/skills/claude" \
    "$root/kb" "$@"
}
keychain() { cat "$STUB_DIR/keychain/com.katabrain.kbtunnel__$1"; }
setting() { sed -n "s/^$1=//p" "$work/config/settings.env"; }
# site <path> <status> [location] [body]: how https://$HOST<path> answers.
site() { printf '%s %s\n%s' "$2" "${3:-}" "${4:-}" > "$STUB_DIR/site/$(printf '%s' "$1" | tr '/' '_')"; }
access() { printf 'https://team.access.example.test/cdn-cgi/access/login/%s?redirect_url=%%2Fadmin%%2F' "$HOST"; }
client_env() { sed -n "s/^$1=//p" "$work/config/clients/claude-code/client.env"; }

printf '%s\n' you/knowledge main "$PAT" "$OPENAI" "$ANTHROPIC" | kb setup --brain-only >/dev/null 2>&1 || die "setup failed"
kb client add claude-code >/dev/null 2>&1 || die "client add failed"
mkdir -p "$STUB_DIR/vol/kbtunnel_gbrain-data/brain-knowledge"

out="$(kb tunnel check 2>&1)" || die "check failed with remote access off: $out"
grep -q 'remote access is off' <<<"$out" || die "check did not say remote access is off: $out"

# --- not behind Access: refused ----------------------------------------------------------------

site /health 200
site /admin/ 200
site /admin/api/stats 401
not_tunnel="$(printf '{"hello":"world","padding":"0000000000000000000000"}' | openssl base64 -A)"
: > "$STUB_DIR/argv.log"
out="$(printf '%s\n' "$HOST" not-a-token "$not_tunnel" "$TOKEN" "" | kb tunnel setup 2>&1)" &&
  die "remote access was turned on with /admin exposed: $out"
grep -q 'does not look like a valid Cloudflare Tunnel token' <<<"$out" || die "a malformed token was not refused: $out"
grep -q 'not a tunnel token' <<<"$out" || die "a token without a tunnel was not refused: $out"
grep -q "$HOST  →  type HTTP, URL gbrain:3999" <<<"$out" || die "the dashboard steps were not shown: $out"
grep -q '/admin/ answers 200 without Cloudflare Access' <<<"$out" && grep -q '/admin/api/stats answers 401 without' <<<"$out" ||
  die "the exposed dashboard was not reported: $out"
grep -q 'remote access stays off and the tunnel is stopped' <<<"$out" || die "the refusal was not explained: $out"
grep -q 'compose .*up --detach --wait --wait-timeout 120 tunnel' "$STUB_DIR/argv.log" &&
  grep -q 'compose .*rm --stop --force tunnel' "$STUB_DIR/argv.log" || die "the trial tunnel was not started and removed"
[[ "$(keychain tunnel-token)" == "$TOKEN" && -z "$(setting KATABRAIN_TUNNEL_VERIFIED)" ]] ||
  die "the token was not kept, or remote access was marked on"
[[ "$(client_env KATABRAIN_BRAIN_URL)" == http://localhost:3999 ]] || die "a client moved off localhost"
if grep -Fq "$TOKEN" "$STUB_DIR/argv.log"; then die "the tunnel token reached a command line"; fi
ok "a malformed token is refused; with /admin exposed, remote access stays off and the trial tunnel is removed"

# --- behind Access: on ----------------------------------------------------------------------------

site /admin/ 302 "$(access)"
site /admin/api/stats 302 "$(access)"
site /.well-known/oauth-authorization-server 200 "" "{\"issuer\":\"https://$HOST/\",\"token_endpoint\":\"https://$HOST/token\"}"
: > "$STUB_DIR/argv.log"; : > "$STUB_DIR/docker-env.log"
out="$(printf '\n\n\n' | kb tunnel setup 2>&1)" || die "setup failed with Access in place: $out"
grep -q "remote access on: https://$HOST" <<<"$out" || die "setup did not conclude: $out"
[[ "$(setting KATABRAIN_TUNNEL_VERIFIED)" == yes && "$(setting KATABRAIN_TUNNEL_HOSTNAME)" == "$HOST" ]] ||
  die "the settings do not say remote access is on"
grep -q "^brain-url=https://$HOST relay=$" "$STUB_DIR/docker-env.log" || die "the brain was not started on https://$HOST"
grep -q '^profiles=tunnel$' "$STUB_DIR/docker-env.log" || die "the tunnel's profile was not on"
grep -q 'KATABRAIN_SECRET_TUNNEL_TOKEN' "$STUB_DIR/docker-env.log" || die "the tunnel got no token"
[[ "$(client_env KATABRAIN_BRAIN_URL)" == "https://$HOST" && -z "$(client_env KATABRAIN_BRAIN_CONTAINER)" ]] ||
  die "the terminal was not moved to https://$HOST"
grep -q "the brain's OAuth issuer is https://$HOST" <<<"$out" || die "the issuer was not checked: $out"
if grep -Fq "$TOKEN" "$STUB_DIR/argv.log"; then die "the tunnel token reached a command line"; fi
out="$(kb status 2>&1)" || true
grep -q "reachable  https://$HOST" <<<"$out" || die "status does not show the https URL: $out"
ok "with /admin behind Access, the brain, its terminals and the tunnel move to https://$HOST"

# --- watching it ----------------------------------------------------------------------------------

out="$(kb tunnel check 2>&1)" || die "check failed: $out"
site /admin/ 200
out="$(kb tunnel check 2>&1)" && die "check passed with /admin exposed: $out"
grep -q '/admin/ answers 200 without Cloudflare Access' <<<"$out" || die "check did not report the exposure: $out"
out="$(kb doctor 2>&1)" && die "doctor passed with /admin exposed"
grep -qE '^  FAIL +/admin/ answers 200 without Cloudflare Access' <<<"$out" || die "doctor did not fail on it: $out"
out="$(kb notify alerts --print 2>&1)" || true
grep -q 'Remote access: /admin/ answers 200 without Cloudflare Access' <<<"$out" || die "no alert for it: $out"
site /admin/ 302 "https://$HOST/admin/login"
out="$(kb tunnel check 2>&1)" && die "a redirect to the brain's own login passed for Access: $out"
site /admin/ 302 "$(access)"
ok "check, doctor and the half-hourly alerts catch a dashboard that lost its Access application"

kb backup >/dev/null 2>&1 || die "backup failed"
: > "$STUB_DIR/docker-env.log"
out="$(kb restore --test "$(find "$work/config/backups" -name '*.kbbackup' | head -1)" 2>&1)" || die "restore --test failed: $out"
if grep -q "brain-url=https" "$STUB_DIR/docker-env.log"; then die "the throwaway brain took the tunnel's URL"; fi
grep -q '^brain-url=http://localhost:3190 relay=gbrain:3190$' "$STUB_DIR/docker-env.log" ||
  die "the throwaway brain is not on its own localhost port"
ok "restore --test keeps its throwaway brain on localhost, away from the tunnel"

# --- off -------------------------------------------------------------------------------------------

: > "$STUB_DIR/argv.log"; : > "$STUB_DIR/docker-env.log"
out="$(kb tunnel off --yes 2>&1)" || die "tunnel off failed: $out"
[[ -z "$(setting KATABRAIN_TUNNEL_HOSTNAME)" && -z "$(setting KATABRAIN_TUNNEL_VERIFIED)" ]] || die "off left the settings"
[[ ! -e "$STUB_DIR/keychain/com.katabrain.kbtunnel__tunnel-token" ]] || die "off left the token"
grep -q 'compose .*rm --stop --force tunnel' "$STUB_DIR/argv.log" || die "off did not remove the tunnel"
grep -q '^brain-url=http://localhost:3999 relay=gbrain:3999$' "$STUB_DIR/docker-env.log" || die "the brain did not move back"
[[ "$(client_env KATABRAIN_BRAIN_URL)" == http://localhost:3999 && "$(client_env KATABRAIN_BRAIN_CONTAINER)" == kbtunnel-gbrain-1 ]] ||
  die "the terminal did not move back"
ok "off removes the tunnel and its token, and moves the brain and its terminals back to localhost"

echo "all tunnel checks passed"

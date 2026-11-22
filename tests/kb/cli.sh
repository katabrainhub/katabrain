#!/usr/bin/env bash
#
# kb without Docker, a keychain or the network: stubs stand in for docker,
# security and curl (tests/kb/stubs) and record every command line, so these
# checks can prove that no secret ever reaches one. Runs on Linux and macOS.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

export STUB_DIR="$work/stub"
mkdir -p "$STUB_DIR"
stubs="$root/tests/kb/stubs"

readonly PAT="github_pat_TESTONLY0000000000000000000000"
readonly OPENAI="sk-proj-TESTONLY000000000000000000"
readonly ANTHROPIC="sk-ant-api03-TESTONLY000000000000000"

kb() {
  env NO_COLOR=1 \
    KATABRAIN_INSTANCE=kbtest \
    KATABRAIN_CONFIG_DIR="$work/config" \
    KATABRAIN_SECURITY_BIN="$stubs/security" \
    KATABRAIN_CURL_BIN="$stubs/curl" \
    KATABRAIN_DOCKER_BIN="$stubs/docker" \
    KATABRAIN_CLAUDE_SKILLS_DIR="$work/skills" \
    KATABRAIN_PORT=3999 \
    "$root/kb" "$@"
}

keychain() { cat "$STUB_DIR/keychain/com.katabrain.kbtest__$1"; }

# No secret may appear in any command line any stub saw.
assert_no_secret_in_argv() {
  local value
  for value in "$PAT" "$OPENAI" "$ANTHROPIC" "$@"; do
    if grep -Fq -- "$value" "$STUB_DIR/argv.log" 2>/dev/null; then
      die "a secret reached a command line: $(grep -F -- "$value" "$STUB_DIR/argv.log" | head -1 | cut -c1-60)..."
    fi
  done
}

# --- setup ---------------------------------------------------------------------

# A rejected OpenAI key first, then the good one.
out="$(printf '%s\n' you/knowledge main "$PAT" "sk-bad-key-000000000000000000" "$OPENAI" "$ANTHROPIC" |
  kb setup --brain-only 2>&1)" || die "setup failed: $out"
grep -q 'not accepted: the provider rejected it' <<<"$out" || die "a rejected key was not reported: $out"
grep -q 'Next: ./kb up' <<<"$out" || die "setup must end with the next step"
ok "setup checks each key with its provider and ends with the next step"

[[ "$(keychain github-pat)" == "$PAT" && "$(keychain openai-api-key)" == "$OPENAI" &&
   "$(keychain anthropic-api-key)" == "$ANTHROPIC" ]] || die "keys not stored in the keychain"
[[ "$(keychain admin-token)" =~ ^[0-9a-f]{64}$ ]] || die "admin token not generated"
[[ "$(keychain postgres-password)" =~ ^[0-9a-f]{48}$ ]] || die "database password not generated"
ok "keys are in the keychain; the admin token and database password are generated"

assert_no_secret_in_argv "$(keychain admin-token)" "$(keychain postgres-password)"
if grep -rqF -e "$PAT" -e "$OPENAI" -e "$ANTHROPIC" "$work/config"; then die "a secret was written to the config directory"; fi
ok "no secret on any command line or in any file kb wrote"

grep -qx 'KATABRAIN_KNOWLEDGE_REPO=https://github.com/you/knowledge.git' "$work/config/settings.env" ||
  die "repository not normalized: $(cat "$work/config/settings.env")"
grep -qx 'KATABRAIN_PORT=3999' "$work/config/settings.env" || die "port not recorded"

# The generated sources file must pass the brain's own validator, extracted
# from its entrypoint exactly as tests/gbrain/static.sh does.
sed -n '/# BEGIN sources validator/,/# END sources validator/p' "$root/images/gbrain/entrypoint.sh" \
  | sed -n "/jq -r '/,/' \"\$SOURCES_FILE\")\"/p" \
  | sed -e "1s/.*jq -r '//" -e "\$s/' \"\$SOURCES_FILE\")\"//" > "$work/validator.jq"
[[ -z "$(jq -r -f "$work/validator.jq" "$work/config/sources.json")" ]] ||
  die "the brain would reject the sources file: $(jq -r -f "$work/validator.jq" "$work/config/sources.json")"
ok "settings recorded; the sources file passes the brain's validator"

# Rerun: Enter keeps every stored key; generated secrets never change.
token_before="$(keychain admin-token)" password_before="$(keychain postgres-password)"
printf '\n\n\n\n\n' | kb setup --brain-only >/dev/null 2>&1 || die "rerunning setup failed"
[[ "$(keychain openai-api-key)" == "$OPENAI" && "$(keychain admin-token)" == "$token_before" &&
   "$(keychain postgres-password)" == "$password_before" ]] || die "rerunning setup changed stored secrets"
ok "rerunning setup keeps every stored value"

# A token whose owner cannot push is refused before anything is stored.
rm -rf "$work/config2"
out="$(printf '%s\n' you/no-push main "$PAT" | env KATABRAIN_CONFIG_DIR="$work/config2" NO_COLOR=1 \
  KATABRAIN_INSTANCE=kbtest2 KATABRAIN_SECURITY_BIN="$stubs/security" KATABRAIN_CURL_BIN="$stubs/curl" \
  KATABRAIN_DOCKER_BIN="$stubs/docker" "$root/kb" setup --brain-only 2>&1)" && die "setup accepted a token that cannot push"
grep -q 'cannot push to you/no-push' <<<"$out" || die "the push problem was not explained: $out"
ok "a token that cannot push is refused, with the reason"

# End of input during a prompt cancels instead of looping.
out="$(printf '%s\n' you/empty main | env KATABRAIN_CONFIG_DIR="$work/config3" NO_COLOR=1 \
  KATABRAIN_INSTANCE=kbtest3 KATABRAIN_SECURITY_BIN="$stubs/security" KATABRAIN_CURL_BIN="$stubs/curl" \
  KATABRAIN_DOCKER_BIN="$stubs/docker" "$root/kb" setup --brain-only 2>&1)" && die "setup succeeded without keys"
grep -q 'setup cancelled' <<<"$out" || die "end of input was not handled: $out"
ok "end of input cancels setup"

# --- compose: secrets only in the Compose process's environment ------------------

: > "$STUB_DIR/docker-env.log"
kb compose up --detach >/dev/null 2>&1 || die "kb compose up failed"
grep -qx 'KATABRAIN_SECRET_OPENAI_API_KEY' "$STUB_DIR/docker-env.log" &&
  grep -qx 'KATABRAIN_SECRET_ADMIN_TOKEN' "$STUB_DIR/docker-env.log" &&
  grep -qx 'COMPOSE_PROJECT_NAME' "$STUB_DIR/docker-env.log" || die "compose up did not get the secrets: $(cat "$STUB_DIR/docker-env.log")"
grep -qx 'database-url-shape ok' "$STUB_DIR/docker-env.log" || die "the database URL is malformed"
: > "$STUB_DIR/docker-env.log"
kb compose ps >/dev/null 2>&1 || die "kb compose ps failed"
if grep -q KATABRAIN_SECRET_ "$STUB_DIR/docker-env.log"; then die "compose ps received secrets it does not need"; fi
assert_no_secret_in_argv "$token_before" "$password_before"
ok "secrets reach only the Compose commands that create containers, and never a command line"

# --- the guard against someone else's deployment ----------------------------------

printf 'kbtest-gbrain-1 \n' > "$STUB_DIR/ps"
out="$(kb up 2>&1)" && die "kb up ignored a foreign deployment"
grep -q 'another deployment already uses the name "kbtest"' <<<"$out" || die "foreign deployment not explained: $out"
printf 'kbtest-gbrain-1 1\n' > "$STUB_DIR/ps"
printf 'kbtest_gbrain-data \n' > "$STUB_DIR/volumes"
out="$(kb compose up 2>&1)" && die "a foreign volume was ignored"
grep -q 'kbtest_gbrain-data' <<<"$out" || die "the foreign volume was not named: $out"
rm -f "$STUB_DIR/ps" "$STUB_DIR/volumes"
ok "a project or volume of the same name that kb did not create is refused"

# --- the client launcher ----------------------------------------------------------

client_dir="$work/config/clients/claude-code"
skill="$work/skills/katabrain-memory"
mkdir -p "$client_dir" "$skill/scripts"
cp "$root/clients/katabrain-memory/scripts/gbrain" "$skill/scripts/gbrain"
printf 'KATABRAIN_CLIENT_DIR=%s\n' "$client_dir" > "$skill/scripts/client.conf"
cat > "$client_dir/client.env" <<EOF
KATABRAIN_CLIENT_NAME=claude-code
KATABRAIN_CLIENT_ID=gbrain_cl_beef
KATABRAIN_BRAIN_URL=http://localhost:3999
KATABRAIN_BRAIN_CONTAINER=kbtest-gbrain-1
KATABRAIN_CLIENT_IMAGE=katabrain-local/gbrain:0.0.0
KATABRAIN_KEYCHAIN_SERVICE=com.katabrain.kbtest.clients
KATABRAIN_DOCKER=$stubs/docker
EOF
readonly CLIENT_SECRET="client-secret-TESTONLY-1234567890"
printf '%s' "$CLIENT_SECRET" > "$STUB_DIR/keychain/com.katabrain.kbtest.clients__claude-code"

: > "$STUB_DIR/docker-env.log"
KATABRAIN_SECURITY_BIN="$stubs/security" "$skill/scripts/gbrain" search "hello world" --json >/dev/null ||
  die "the launcher failed"
run_line="$(grep '^docker run' "$STUB_DIR/argv.log" | tail -1)"
for want in "--network container:kbtest-gbrain-1" "--volume $client_dir/home:/profile" \
    "GBRAIN_REMOTE_ISSUER_URL=http://localhost:3999/" "GBRAIN_REMOTE_CLIENT_ID=gbrain_cl_beef" \
    "--env GBRAIN_REMOTE_CLIENT_SECRET --entrypoint" "katabrain-local/gbrain:0.0.0 search hello world --json"; do
  [[ "$run_line" == *"$want"* ]] || die "launcher command lacks '$want': $run_line"
done
grep -qx 'GBRAIN_REMOTE_CLIENT_SECRET' "$STUB_DIR/docker-env.log" || die "the secret did not reach docker's environment"
assert_no_secret_in_argv "$CLIENT_SECRET"
ok "the launcher runs the brain's image on the brain's network; the secret goes by name only"

out="$(STUB_RUNNING=false KATABRAIN_SECURITY_BIN="$stubs/security" "$skill/scripts/gbrain" search x 2>&1)" &&
  die "the launcher ran against a stopped brain"
grep -q 'start it with ./kb up' <<<"$out" || die "a stopped brain was not explained: $out"
sed -i.bak 's/^KATABRAIN_CLIENT_ID=.*/KATABRAIN_CLIENT_ID=gbrain_cl_beef; touch pwned/' "$client_dir/client.env"
out="$(KATABRAIN_SECURITY_BIN="$stubs/security" "$skill/scripts/gbrain" search x 2>&1)" && die "a tampered client.env was accepted"
ok "the launcher explains a stopped brain and refuses a tampered client file"

echo "all kb checks passed"

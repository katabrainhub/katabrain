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

# kb with every external program stubbed. The keychain store is chosen
# explicitly so the same checks run on Linux CI and on a Mac.
kb() {
  env NO_COLOR=1 \
    KATABRAIN_INSTANCE=kbtest \
    KATABRAIN_CONFIG_DIR="$work/config" \
    KATABRAIN_KEYSTORE=keychain \
    KATABRAIN_SECURITY_BIN="$stubs/security" \
    KATABRAIN_CURL_BIN="$stubs/curl" \
    KATABRAIN_DOCKER_BIN="$stubs/docker" \
    KATABRAIN_CLAUDE_SKILLS_DIR="$work/skills/claude" \
    KATABRAIN_CODEX_SKILLS_DIR="$work/skills/agents" \
    KATABRAIN_COPILOT_SKILLS_DIR="$work/skills/copilot" \
    KATABRAIN_CLAUDE_DESKTOP_CONFIG="$work/desktop/claude_desktop_config.json" \
    KATABRAIN_PGREP_BIN="$stubs/pgrep" \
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
out="$(printf '%s\n' you/knowledge main "$PAT" "sk-bad-key-000000000000000000" "sk-proj-noembed-000000000000000000" \
  "sk-proj-noquota-000000000000000000" "$OPENAI" "sk-ant-api03-nocredit-00000000000" "$ANTHROPIC" |
  kb setup --brain-only 2>&1)" || die "setup failed: $out"
grep -q 'not accepted: the provider rejected it' <<<"$out" || die "a rejected key was not reported: $out"
grep -q 'not accepted: this key cannot use text-embedding-3-large' <<<"$out" ||
  die "a key that cannot embed was not refused: $out"
grep -q 'not accepted: the key.s OpenAI account has no credit left' <<<"$out" || die "a key without credit was not refused: $out"
grep -q 'not accepted: the key.s Anthropic organization has no credit left' <<<"$out" ||
  die "an Anthropic key without credit was not refused: $out"
grep -qx '{"model":"text-embedding-3-large","input":"katabrain","dimensions":1536}' "$STUB_DIR/openai-embeddings" ||
  die "the embedding check did not ask for the brain's model: $(head -1 "$STUB_DIR/openai-embeddings")"
# The check must ask for what the brain is set up with.
grep -q -- '--embedding-model openai:text-embedding-3-large' "$root/images/gbrain/entrypoint.sh" &&
  grep -q -- '--embedding-dimensions 1536' "$root/images/gbrain/entrypoint.sh" ||
  die "the brain's embedding model changed; update KB_EMBEDDING_MODEL and KB_EMBEDDING_DIMENSIONS in lib/secrets.sh"
grep -q 'Next: ./kb up' <<<"$out" || die "setup must end with the next step"
ok "setup checks each key with its provider (OpenAI by embedding with the brain's model) and ends with the next step"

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
out="$(printf '%s\n' you/no-push main "$PAT" | env KATABRAIN_CONFIG_DIR="$work/config2" NO_COLOR=1 KATABRAIN_KEYSTORE=keychain \
  KATABRAIN_INSTANCE=kbtest2 KATABRAIN_SECURITY_BIN="$stubs/security" KATABRAIN_CURL_BIN="$stubs/curl" \
  KATABRAIN_DOCKER_BIN="$stubs/docker" "$root/kb" setup --brain-only 2>&1)" && die "setup accepted a token that cannot push"
grep -q 'cannot push to you/no-push' <<<"$out" || die "the push problem was not explained: $out"
ok "a token that cannot push is refused, with the reason"

# End of input during a prompt cancels instead of looping.
out="$(printf '%s\n' you/empty main | env KATABRAIN_CONFIG_DIR="$work/config3" NO_COLOR=1 KATABRAIN_KEYSTORE=keychain \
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

printf 'kbtest-gbrain-1||False\n' > "$STUB_DIR/ps"
out="$(kb up 2>&1)" && die "kb up ignored a foreign deployment"
grep -q 'another deployment already uses the name "kbtest"' <<<"$out" || die "foreign deployment not explained: $out"
printf 'kbtest-gbrain-1|1|False\n' > "$STUB_DIR/ps"
printf 'kbtest_gbrain-data||volume\n' > "$STUB_DIR/volumes"
out="$(kb compose up 2>&1)" && die "a foreign volume was ignored"
grep -q 'kbtest_gbrain-data' <<<"$out" || die "the foreign volume was not named: $out"
rm -f "$STUB_DIR/volumes"
printf 'kbtest-gbrain-1|1|False\nsweet_wu||\n' > "$STUB_DIR/ps"
out="$(kb compose up -d 2>&1)" || die "a thin client run from the brain's image was taken for a foreign deployment: $out"
rm -f "$STUB_DIR/ps"
ok "a project or volume of the same name that kb did not create is refused; a thin client from the brain's image is not"

# --- the client launcher ----------------------------------------------------------

client_dir="$work/config/clients/fixture"
skill="$work/fixture-skill/katabrain-memory"
mkdir -p "$client_dir" "$skill/scripts"
cp "$root/clients/katabrain-memory/scripts/gbrain" "$skill/scripts/gbrain"
printf 'KATABRAIN_CLIENT_DIR=%s\n' "$client_dir" > "$skill/scripts/client.conf"
cat > "$client_dir/client.env" <<EOF
KATABRAIN_CLIENT_NAME=fixture
KATABRAIN_CLIENT_TARGET=claude-code
KATABRAIN_CLIENT_ID=gbrain_cl_beef
KATABRAIN_SKILL_DIR=$skill
KATABRAIN_BRAIN_URL=http://localhost:3999
KATABRAIN_BRAIN_CONTAINER=kbtest-gbrain-1
KATABRAIN_CLIENT_IMAGE=katabrain-local/gbrain:0.0.0
KATABRAIN_KEYSTORE=keychain
KATABRAIN_SECRET_SERVICE=com.katabrain.kbtest.clients
KATABRAIN_SECRET_FILE_DIR=$work/config/secrets
KATABRAIN_DOCKER=$stubs/docker
EOF
readonly CLIENT_SECRET="client-secret-TESTONLY-1234567890"
printf '%s' "$CLIENT_SECRET" > "$STUB_DIR/keychain/com.katabrain.kbtest.clients__fixture"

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

# --- clients: one credential per terminal, and revocation -------------------------

rm -rf "$work/config/clients/fixture"
for target in claude-code codex copilot; do
  out="$(kb client add "$target" 2>&1)" || die "client add $target failed: $out"
done
for pair in claude-code:claude codex:agents copilot:copilot; do
  target="${pair%%:*}" dir="$work/skills/${pair#*:}/katabrain-memory"
  [[ -x "$dir/scripts/gbrain" ]] || die "$target: launcher not installed in $dir"
  grep -Fq "\"$dir/scripts/gbrain\"" "$dir/SKILL.md" || die "$target: SKILL.md does not call its own launcher"
  if grep -q '{{' "$dir/SKILL.md"; then die "$target: SKILL.md has an unrendered placeholder"; fi
  grep -qx "client=$target instance=kbtest" "$dir/.katabrain" || die "$target: skill not marked as $target's"
  grep -qx "KATABRAIN_CLIENT_TARGET=$target" "$work/config/clients/$target/client.env" || die "$target: target not recorded"
  [[ "$(cat "$STUB_DIR/keychain/com.katabrain.kbtest.clients__$target")" == "client-secret-TESTONLY-$target" ]] ||
    die "$target: its secret is not in the store"
done
assert_no_secret_in_argv client-secret-TESTONLY-claude-code client-secret-TESTONLY-codex client-secret-TESTONLY-copilot
ok "Claude Code, Codex and Copilot each get their own client, secret and skill, in their own folder"
grep 'init --mcp-only' "$STUB_DIR/argv.log" | grep -q -- '--label com.docker.compose.project= --label com.docker.compose.service= ' ||
  die "the launcher runs the brain's image with the image's Compose labels"
grep 'init --mcp-only' "$STUB_DIR/argv.log" | grep -q -- '--label io.katabrain.client=codex ' || die "the launcher's container is not marked as its client's"
ok "the launcher clears the Compose labels the brain's image carries"

out="$(kb client add codex 2>&1)" && die "a second codex client was accepted"
grep -q 'already exists' <<<"$out" || die "duplicate client not explained: $out"
out="$(kb client add codex --name codex-work 2>&1)" && die "a second client took over another client's skill"
grep -q 'belongs to another KataBrain client' <<<"$out" || die "skill ownership not explained: $out"
ok "a client never takes over another client's skill"

out="$(kb client list 2>&1)"
for target in claude-code codex copilot; do
  grep -q "^  $target  (.*, active)" <<<"$out" || die "list does not show $target as active: $out"
done
ok "client list shows each terminal and what the brain says about it"

out="$(kb client revoke codex 2>&1)" || die "revoke failed: $out"
if grep -q 'no longer knew' <<<"$out"; then die "the brain was not asked to revoke the right client: $out"; fi
[[ ! -e "$work/skills/agents/katabrain-memory" ]] || die "the revoked client's skill was left installed"
[[ ! -e "$STUB_DIR/keychain/com.katabrain.kbtest.clients__codex" ]] || die "the revoked client's secret was left in the store"
[[ ! -e "$work/config/clients/codex" ]] || die "the revoked client's directory was left"
grep -q 'auth revoke-client gbrain_cl_' "$STUB_DIR/argv.log" || die "the brain was not asked to revoke the client"
[[ -x "$work/skills/claude/katabrain-memory/scripts/gbrain" && -x "$work/skills/copilot/katabrain-memory/scripts/gbrain" ]] ||
  die "revoking codex touched another client"
if grep -q '^  codex  ' <<<"$(kb client list 2>&1)"; then die "a revoked client is still listed"; fi
ok "revoke cuts the client off in the brain first, then removes its secret and skill, and only its own"

# --- an OpenClaw in its own container -----------------------------------------------

: > "$STUB_DIR/argv.log"
out="$(kb client add openclaw --name home-agent 2>&1)" || die "client add openclaw failed: $out"
for want in "GBRAIN_REMOTE_ISSUER_URL=http://localhost:3999/" "GBRAIN_REMOTE_MCP_URL=http://localhost:3999/mcp" \
    "GBRAIN_REMOTE_CLIENT_ID=gbrain_cl_" "KATABRAIN_BRAIN_RELAY=gbrain:3999" "the brain's, kbtest_default" \
    "./kb client secret home-agent"; do
  grep -qF "$want" <<<"$out" || die "the OpenClaw instructions lack '$want': $out"
done
if grep -q 'client-secret-TESTONLY-home-agent' <<<"$out"; then die "client add printed the secret unasked"; fi
grep -qx 'KATABRAIN_CLIENT_TARGET=openclaw' "$work/config/clients/home-agent/client.env" || die "the target was not recorded"
[[ "$(kb client secret home-agent 2>/dev/null)" == client-secret-TESTONLY-home-agent ]] ||
  die "client secret did not print the OpenClaw client's secret"
out="$(kb client secret claude-code 2>&1)" && die "client secret revealed a terminal's secret"
grep -q 'nothing to copy' <<<"$out" || die "refusing a terminal's secret was not explained: $out"
assert_no_secret_in_argv client-secret-TESTONLY-home-agent
grep -q '^  home-agent  (OpenClaw, in its own container, active)' <<<"$(kb client list 2>&1)" ||
  die "list does not show the OpenClaw client"
kb client revoke home-agent >/dev/null 2>&1 || die "revoking the OpenClaw client failed"
[[ ! -e "$work/config/clients/home-agent" && ! -e "$STUB_DIR/keychain/com.katabrain.kbtest.clients__home-agent" ]] ||
  die "revoke left the OpenClaw client behind"
ok "an OpenClaw client gets its own credential and instructions; its secret prints only on request; revoke removes it"

# --- Claude Desktop and Cowork ------------------------------------------------------

desktop="$work/desktop/claude_desktop_config.json"
mkdir -p "${desktop%/*}"
printf '%s\n' '{"preferences":{"keep":true},"mcpServers":{"other":{"command":"/usr/bin/true"}}}' > "$desktop"
cp "$desktop" "$work/desktop-original.json"
: > "$STUB_DIR/argv.log"
touch "$STUB_DIR/desktop-running"
out="$(kb client add claude-desktop 2>&1)" && die "client add claude-desktop ran while Claude Desktop was running"
grep -q 'quit it' <<<"$out" || die "a running Claude Desktop was not explained: $out"
if grep -q 'register-client claude-desktop' "$STUB_DIR/argv.log"; then die "a client was registered before Claude Desktop was checked"; fi
[[ ! -e "$work/config/clients/claude-desktop" ]] || die "a refused client add left a client behind"
rm "$STUB_DIR/desktop-running"

out="$(kb client add claude-desktop 2>&1)" || die "client add claude-desktop failed: $out"
launcher="$work/config/clients/claude-desktop/desktop/scripts/gbrain"
[[ -x "$launcher" ]] || die "the Desktop launcher was not installed"
[[ ! -e "${launcher%/scripts/gbrain}/SKILL.md" ]] || die "Claude Desktop got a SKILL.md it does not read"
jq -e --arg l "$launcher" '.mcpServers["katabrain-kbtest"] == {command: $l, args: ["serve","--surface","starter"]}' \
  "$desktop" >/dev/null || die "Claude Desktop's entry is not the launcher's stdio bridge: $(cat "$desktop")"
jq -e '.preferences.keep == true and .mcpServers.other.command == "/usr/bin/true"' "$desktop" >/dev/null ||
  die "the rest of Claude Desktop's config was not kept: $(cat "$desktop")"
cmp -s "$desktop.katabrain-backup" "$work/desktop-original.json" || die "the config as it was is not kept beside it"
[[ "$(cat "$STUB_DIR/keychain/com.katabrain.kbtest.clients__claude-desktop")" == client-secret-TESTONLY-claude-desktop ]] ||
  die "the Desktop client's secret is not in the store"
grep -q "serve --surface starter$" "$STUB_DIR/argv.log" || die "the MCP server was not checked"
assert_no_secret_in_argv client-secret-TESTONLY-claude-desktop
grep -q '^  claude-desktop  (Claude Desktop and Cowork, active)' <<<"$(kb client list 2>&1)" ||
  die "list does not show the Desktop client"
ok "Claude Desktop gets its own client and a stdio entry, added only while it is closed, and the rest of its config stays"

jq 'del(.mcpServers["katabrain-kbtest"])' "$desktop" > "$desktop.new" && mv "$desktop.new" "$desktop"
out="$(kb client refresh 2>&1)" || die "refresh failed: $out"
grep -q 'Claude Desktop entry written' <<<"$out" || die "refresh did not put the entry back: $out"
jq -e --arg l "$launcher" '.mcpServers["katabrain-kbtest"].command == $l' "$desktop" >/dev/null ||
  die "the entry is not back after refresh"
jq --arg l "$launcher" '.mcpServers["katabrain-kbtest"] = {command: $l, args: ["serve","--surface","starter","--advertise","verbs"]}' \
  "$desktop" > "$desktop.new" && mv "$desktop.new" "$desktop"
touch "$STUB_DIR/desktop-running"
out="$(kb client refresh 2>&1)" || die "refresh failed: $out"
grep -q 'missing or out of date; quit Claude Desktop' <<<"$out" || die "an outdated entry was rewritten while Claude Desktop ran: $out"
rm "$STUB_DIR/desktop-running"
kb client refresh >/dev/null 2>&1 || die "refresh failed"
jq -e '.mcpServers["katabrain-kbtest"].args == ["serve","--surface","starter"]' "$desktop" >/dev/null ||
  die "refresh did not bring an outdated entry up to date: $(cat "$desktop")"
ok "refresh puts back an entry Claude Desktop's config lost, and updates an outdated one once Desktop is closed"

out="$(kb client revoke claude-desktop 2>&1)" || die "revoking the Desktop client failed: $out"
jq -e '(.mcpServers | has("katabrain-kbtest") | not) and .mcpServers.other.command == "/usr/bin/true" and .preferences.keep' \
  "$desktop" >/dev/null || die "revoke did not remove exactly kb's entry: $(cat "$desktop")"
[[ ! -e "$work/config/clients/claude-desktop" && ! -e "$STUB_DIR/keychain/com.katabrain.kbtest.clients__claude-desktop" ]] ||
  die "revoke left the Desktop client behind"
ok "revoke removes the Desktop client and its entry, and nothing else"

jq '.mcpServers["katabrain-kbtest"] = {command: "/opt/mine/server"}' "$desktop" > "$desktop.new" && mv "$desktop.new" "$desktop"
: > "$STUB_DIR/argv.log"
out="$(kb client add claude-desktop 2>&1)" && die "client add replaced a server kb did not add"
grep -q 'kb did not add' <<<"$out" || die "a foreign server was not explained: $out"
if grep -q 'register-client' "$STUB_DIR/argv.log"; then die "a client was registered over a foreign server"; fi
out="$(kb client add claude-desktop --force 2>&1)" || die "client add --force failed: $out"
jq -e --arg l "$launcher" '.mcpServers["katabrain-kbtest"].command == $l' "$desktop" >/dev/null ||
  die "--force did not replace the foreign server"
kb client revoke claude-desktop >/dev/null 2>&1 || die "cleaning up the Desktop client failed"
ok "a server kb did not add is replaced only with --force"

# --- other secret stores ------------------------------------------------------------

answers() { printf '%s\n' you/knowledge main "$PAT" "$OPENAI" "$ANTHROPIC"; }

# file: a server without a keyring. Every secret in its own 0600 file.
out="$(answers | env KATABRAIN_INSTANCE=kbfile KATABRAIN_CONFIG_DIR="$work/config-file" NO_COLOR=1 \
  KATABRAIN_KEYSTORE=file KATABRAIN_CURL_BIN="$stubs/curl" KATABRAIN_DOCKER_BIN="$stubs/docker" KATABRAIN_PORT=3998 \
  "$root/kb" setup --brain-only 2>&1)" || die "setup with the file store failed: $out"
grep -q 'secrets are kept in files readable only by you' <<<"$out" || die "the file store was not explained: $out"
secret_dir="$work/config-file/secrets/com.katabrain.kbfile"
[[ "$(cat "$secret_dir/openai-api-key")" == "$OPENAI" ]] || die "file store: key not stored"
perms="$(ls -l "$secret_dir/openai-api-key" | cut -c1-10)$(ls -ld "$secret_dir" | cut -c1-10)"
[[ "$perms" == "-rw-------drwx------" ]] || die "file store permissions are $perms"
grep -qx 'KATABRAIN_KEYSTORE=file' "$work/config-file/settings.env" || die "the store choice was not recorded"
ok "without a keyring, secrets go to files only you can read, and the choice is recorded"

# Uninstalling it keeps the passphrase for the backups it keeps, and `kb backup
# key` still prints it with the settings gone (no store named: kb finds it).
mkdir -p "$work/config-file/backups"
printf 'a backup\n' > "$work/config-file/backups/katabrain-kbfile-20260101T000000Z.kbbackup"
printf 'passphrase-TESTONLY' > "$secret_dir/backup-passphrase"
chmod 0600 "$secret_dir/backup-passphrase"
out="$(printf 'kbfile\n' | env KATABRAIN_INSTANCE=kbfile KATABRAIN_CONFIG_DIR="$work/config-file" NO_COLOR=1 \
  KATABRAIN_KEYSTORE=file KATABRAIN_CURL_BIN="$stubs/curl" KATABRAIN_DOCKER_BIN="$stubs/docker" KATABRAIN_PORT=3998 \
  "$root/kb" uninstall 2>&1)" || die "uninstall with the file store failed: $out"
[[ "$(ls "$secret_dir")" == backup-passphrase ]] || die "the file store after uninstall holds: $(ls "$secret_dir" | tr '\n' ' ')"
[[ ! -e "$work/config-file/settings.env" ]] || die "uninstall left the file store instance's settings"
key="$(env KATABRAIN_INSTANCE=kbfile KATABRAIN_CONFIG_DIR="$work/config-file" NO_COLOR=1 "$root/kb" backup key 2>&1)" ||
  die "kb backup key failed after uninstall: $key"
[[ "$key" == passphrase-TESTONLY ]] || die "kb backup key after uninstall printed something else"
ok "uninstall keeps the file store's passphrase for the kept backups, and kb backup key still prints it"

# libsecret: a Linux desktop. Values reach secret-tool on stdin only.
: > "$STUB_DIR/argv.log"
out="$(answers | env KATABRAIN_INSTANCE=kblib KATABRAIN_CONFIG_DIR="$work/config-lib" NO_COLOR=1 \
  KATABRAIN_KEYSTORE=libsecret KATABRAIN_SECRET_TOOL_BIN="$stubs/secret-tool" KATABRAIN_CURL_BIN="$stubs/curl" \
  KATABRAIN_DOCKER_BIN="$stubs/docker" KATABRAIN_PORT=3997 "$root/kb" setup --brain-only 2>&1)" ||
  die "setup with libsecret failed: $out"
[[ "$(cat "$STUB_DIR/keyring/com.katabrain.kblib__anthropic-api-key")" == "$ANTHROPIC" ]] || die "libsecret: key not stored"
grep -Fqx 'secret-tool store --label=KataBrain (kblib) github-pat service com.katabrain.kblib account github-pat' "$STUB_DIR/argv.log" ||
  die "libsecret: unexpected secret-tool call: $(grep '^secret-tool store' "$STUB_DIR/argv.log" | head -1)"
assert_no_secret_in_argv
ok "on a Linux desktop, secrets go to the keyring through secret-tool's stdin"

if [[ "$(uname -s)" == Linux ]]; then
  out="$(answers | env KATABRAIN_INSTANCE=kbauto KATABRAIN_CONFIG_DIR="$work/config-auto" NO_COLOR=1 \
    KATABRAIN_SECRET_TOOL_BIN="$stubs/secret-tool" KATABRAIN_CURL_BIN="$stubs/curl" KATABRAIN_DOCKER_BIN="$stubs/docker" \
    KATABRAIN_PORT=3996 "$root/kb" setup --brain-only 2>&1)" || die "auto store setup failed: $out"
  grep -qx 'KATABRAIN_KEYSTORE=libsecret' "$work/config-auto/settings.env" || die "a working keyring was not chosen"
  out="$(answers | env STUB_NO_KEYRING=1 KATABRAIN_INSTANCE=kbauto2 KATABRAIN_CONFIG_DIR="$work/config-auto2" NO_COLOR=1 \
    KATABRAIN_SECRET_TOOL_BIN="$stubs/secret-tool" KATABRAIN_CURL_BIN="$stubs/curl" KATABRAIN_DOCKER_BIN="$stubs/docker" \
    KATABRAIN_PORT=3995 "$root/kb" setup --brain-only 2>&1)" || die "no-keyring setup failed: $out"
  grep -qx 'KATABRAIN_KEYSTORE=file' "$work/config-auto2/settings.env" || die "an unreachable keyring was not detected"
  ok "on Linux, kb picks the keyring when one answers and files when none does"
fi

# --- shortcuts ------------------------------------------------------------------------------

: > "$STUB_DIR/argv.log"
kb gbrain sources list >/dev/null 2>&1 || die "kb gbrain failed"
grep -q '^docker compose .* exec -T -u bun gbrain gbrain sources list$' "$STUB_DIR/argv.log" ||
  die "kb gbrain did not run Gbrain's CLI in the brain as bun: $(grep exec "$STUB_DIR/argv.log" | tail -1)"
out="$(kb openclaw status 2>&1)" && die "kb openclaw ran on a brain without an agent"
grep -q 'has no agent' <<<"$out" || die "kb openclaw did not explain: $out"
ok "kb gbrain runs Gbrain's CLI in the brain; kb openclaw needs an agent"

# --- uninstall ------------------------------------------------------------------------------

(( $(find "$work/skills" -name .katabrain | wc -l) > 0 )) || die "the uninstall test needs a skill kb installed"
mkdir -p "$work/config/backups" "$work/config/agent-tools" "$work/home"
printf 'a backup\n' > "$work/config/backups/katabrain-kbtest-20260101T000000Z.kbbackup"
printf '#!/bin/sh\n' > "$work/config/agent-tools/my-tool"
printf 'passphrase-TESTONLY' > "$STUB_DIR/keychain/com.katabrain.kbtest__backup-passphrase"
out="$(printf 'wrong\n' | HOME="$work/home" kb uninstall 2>&1)" && die "uninstall went ahead without the instance name: $out"
[[ -f "$work/config/settings.env" ]] || die "a refused uninstall removed the settings"
: > "$STUB_DIR/argv.log"
out="$(printf 'kbtest\n' | HOME="$work/home" kb uninstall 2>&1)" || die "uninstall failed: $out"
grep -q 'compose .*down --volumes --remove-orphans' "$STUB_DIR/argv.log" || die "the containers and volumes were not removed"
# Every client kb has a record of goes; the fixture above was only put in the
# keychain, so kb never knew its name (a store cannot be listed).
left=""
for f in "$STUB_DIR"/keychain/com.katabrain.kbtest*; do
  [[ -e "$f" && "$f" != *.clients__fixture ]] && left+="${f##*/}"
done
[[ "$left" == "com.katabrain.kbtest__backup-passphrase" ]] || die "secrets left other than the passphrase for the kept backups: $left"
[[ "$(find "$work/skills" -name .katabrain | wc -l | tr -d ' ')" == 0 ]] || die "a skill kb installed was left"
[[ ! -e "$work/config/settings.env" && ! -e "$work/config/clients" ]] || die "the settings were left"
[[ -f "$work/config/backups/katabrain-kbtest-20260101T000000Z.kbbackup" && -f "$work/config/agent-tools/my-tool" ]] ||
  die "uninstall removed the backups or the agent's tools"
grep -q 'backup passphrase stays' <<<"$out" || die "keeping the passphrase was not explained: $out"
ok "uninstall asks for the instance's name, then removes its volumes, secrets, skills and settings, keeping backups and tools"

echo "all kb checks passed"

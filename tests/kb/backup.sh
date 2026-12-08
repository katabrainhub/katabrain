#!/usr/bin/env bash
#
# kb backup and kb restore against the stubs: the file is encrypted and holds
# the database, the volumes, the settings and the secrets; tampering and a
# wrong passphrase are caught; --test restores into a throwaway project and
# removes it; a real restore replaces the volumes, puts back secrets that are
# missing and keeps the rest; retention keeps the newest N. No secret and no
# passphrase reaches a command line.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
stubs="$root/tests/kb/stubs"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

export STUB_DIR="$work/stub"
mkdir -p "$STUB_DIR"

readonly PAT="github_pat_TESTONLY0000000000000000000000"
readonly OPENAI="sk-proj-TESTONLY000000000000000000"
readonly ANTHROPIC="sk-ant-api03-TESTONLY000000000000000"

kb() {
  env NO_COLOR=1 KATABRAIN_INSTANCE=kbbackup KATABRAIN_CONFIG_DIR="$work/config" \
    KATABRAIN_KEYSTORE=keychain KATABRAIN_SECURITY_BIN="$stubs/security" \
    KATABRAIN_CURL_BIN="$stubs/curl" KATABRAIN_DOCKER_BIN="$stubs/docker" KATABRAIN_PORT=3999 \
    "$root/kb" "$@"
}
keychain() { cat "$STUB_DIR/keychain/com.katabrain.kbbackup__$1"; }
assert_no_secret_in_argv() {
  local value
  for value in "$PAT" "$OPENAI" "$ANTHROPIC" "$@"; do
    if grep -Fq -- "$value" "$STUB_DIR/argv.log" 2>/dev/null; then
      die "a secret reached a command line: $(grep -F -- "$value" "$STUB_DIR/argv.log" | head -1 | cut -c1-60)..."
    fi
  done
}
decrypt() { # decrypt <file> <dir>
  mkdir -p "$2"
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 600000 -pass fd:3 -in "$1" 3< <(keychain backup-passphrase) | tar -xzf - -C "$2"
}

printf '%s\n' you/knowledge main "$PAT" "$OPENAI" "$ANTHROPIC" | kb setup --brain-only >/dev/null 2>&1 || die "setup failed"
# The brain's volume, as the tar containers see it.
mkdir -p "$STUB_DIR/vol/kbbackup_gbrain-data/brain-knowledge/.git" "$STUB_DIR/vol/kbbackup_gbrain-data/.gbrain"
printf 'a page\n' > "$STUB_DIR/vol/kbbackup_gbrain-data/brain-knowledge/page.md"
printf '{"engine":"postgres"}\n' > "$STUB_DIR/vol/kbbackup_gbrain-data/.gbrain/config.json"
mkdir -p "$STUB_DIR/vol/kbbackup_postgres-data"

# --- backup ---------------------------------------------------------------------------

# A program written for the agent lives only on this machine; a large one
# that can be downloaded again is named in .backupignore.
mkdir -p "$work/config/agent-tools/renderer-licenses"
printf '#!/bin/sh\necho collected\n' > "$work/config/agent-tools/market-collect"
chmod 0755 "$work/config/agent-tools/market-collect"
printf 'big binary\n' > "$work/config/agent-tools/renderer"
printf 'license\n' > "$work/config/agent-tools/renderer-licenses/LICENSE"
printf '# downloaded again by its installer\nrenderer   \nrenderer-licenses\n*.d\n' > "$work/config/agent-tools/.backupignore"
mkdir -p "$work/config/agent-tools/tool.d" && printf 'sdk\n' > "$work/config/agent-tools/tool.d/sdk.py"
: > "$STUB_DIR/argv.log"
out="$(kb backup 2>&1)" || die "backup failed: $out"
file="$(find "$work/config/backups" -name 'katabrain-kbbackup-*.kbbackup' | head -1)"
[[ -f "$file" ]] || die "no backup file: $out"
[[ "$(ls -l "$file" | cut -c1-10)" == "-rw-------" ]] || die "the backup file is readable by others"
if grep -aqF -e 'PGDMP' -e "$OPENAI" -e 'a page' "$file"; then die "the backup file is not encrypted"; fi
grep -q 'first backup: the recovery passphrase' <<<"$out" || die "the first backup did not mention the passphrase"
grep -q "Next: ./kb restore --test $file" <<<"$out" || die "backup must point at restore --test"
grep -q '^docker pause kbbackup-gbrain-1$' "$STUB_DIR/argv.log" && grep -q '^docker unpause kbbackup-gbrain-1$' "$STUB_DIR/argv.log" ||
  die "the brain was not paused around its volume archive"
assert_no_secret_in_argv "$(keychain backup-passphrase)"
ok "backup writes one encrypted, private file, pausing the brain only around its volume"

decrypt "$file" "$work/open"
for f in manifest.env SHA256SUMS postgres.dump gbrain-data.tar secrets.env config/settings.env config/sources.json \
    config/agent-tools/market-collect config/agent-tools/.backupignore; do
  [[ -f "$work/open/$f" ]] || die "the backup lacks $f"
done
for f in renderer renderer-licenses tool.d; do
  [[ ! -e "$work/open/config/agent-tools/$f" ]] || die "the backup holds $f, which .backupignore names"
done
grep -q "left out of the backup, as the agent's .backupignore asks: renderer, renderer-licenses, tool.d" <<<"$out" ||
  die "what .backupignore left out was not said: $out"
grep -qx 'PAGES=12' "$work/open/manifest.env" && grep -qx 'CLIENTS=3' "$work/open/manifest.env" || die "the manifest lacks the counts"
grep -qx "openai-api-key=$OPENAI" "$work/open/secrets.env" || die "the backup lacks the secrets"
if grep -q '^backup-passphrase=' "$work/open/secrets.env"; then die "the backup holds its own passphrase"; fi
# Listed first: grep -q stops reading early, and under pipefail tar's write
# error would fail the check.
listing="$(tar -tf "$work/open/gbrain-data.tar")"
grep -q 'brain-knowledge/page.md' <<<"$listing" || die "the brain's volume is not in the backup"
( cd "$work/open" && { sha256sum -c SHA256SUMS 2>/dev/null || shasum -a 256 -c SHA256SUMS; } >/dev/null ) || die "the checksums do not match"
ok "the file holds the database, the brain's volume, the settings and the secrets (not its own passphrase), with checksums"

[[ "$(kb backup key 2>/dev/null)" == "$(keychain backup-passphrase)" ]] || die "backup key does not print the passphrase"
out="$(kb secrets rotate backup-passphrase 2>&1)" && die "the passphrase was rotated"
grep -q 'not rotated' <<<"$out" || die "refusing to rotate the passphrase was not explained"
ok "backup key prints the passphrase; it is never rotated"

# --- damaged files and wrong passphrases -------------------------------------------------

cp "$file" "$work/tampered.kbbackup"
# A byte that differs from the one there (encrypted, it may already be an X).
byte="$(dd if="$work/tampered.kbbackup" bs=1 skip=200 count=1 2>/dev/null)"
if [[ "$byte" == X ]]; then printf 'Y'; else printf 'X'; fi | dd of="$work/tampered.kbbackup" bs=1 seek=200 conv=notrunc 2>/dev/null
cmp -s "$file" "$work/tampered.kbbackup" && die "the tampering changed nothing"
out="$(kb restore --test "$work/tampered.kbbackup" 2>&1)" && die "a tampered backup was accepted"
grep -q 'cannot open\|damaged' <<<"$out" || die "tampering was not reported: $out"
mv "$STUB_DIR/keychain/com.katabrain.kbbackup__backup-passphrase" "$work/passphrase.saved"
out="$(printf 'wrong-passphrase\n' | kb restore --test "$file" 2>&1)" && die "a wrong passphrase was accepted"
grep -q 'wrong passphrase' <<<"$out" || die "a wrong passphrase was not reported: $out"
mv "$work/passphrase.saved" "$STUB_DIR/keychain/com.katabrain.kbbackup__backup-passphrase"
ok "a damaged file and a wrong passphrase are refused"

# --- restore --test --------------------------------------------------------------------------

: > "$STUB_DIR/argv.log"; : > "$STUB_DIR/docker-env.log"
out="$(kb restore --test "$file" 2>&1)" || die "restore --test failed: $out"
grep -q 'this backup restores' <<<"$out" || die "restore --test did not conclude: $out"
grep -q 'compose .*up --detach --wait --wait-timeout 600 gbrain' "$STUB_DIR/argv.log" || die "the throwaway brain was not started"
grep -q 'compose .*down --volumes' "$STUB_DIR/argv.log" || die "the throwaway brain was not removed"
grep -q '^profiles=$' "$STUB_DIR/docker-env.log" || true
[[ -f "$STUB_DIR/vol/kbbackup-restoretest_gbrain-data/brain-knowledge/page.md" ]] || die "the brain's volume was not restored"
[[ "$(cat "$STUB_DIR/restored-db")" == "PGDMP stub dump" ]] || die "the dump did not reach pg_restore"
grep -q 'KATABRAIN_SECRET_GITHUB_PAT' "$STUB_DIR/docker-env.log" || die "the throwaway brain got no token"
grep -q 'compose .*exec -T -u bun gbrain gbrain-restamp$' "$STUB_DIR/argv.log" || die "the restored checkout was not re-stamped"
# One database password for the whole test, matching the URL's: Postgres keeps
# the one it was first started with.
pw_lines="$(grep '^db-password ' "$STUB_DIR/docker-env.log" | sort -u || true)"
[[ -n "$pw_lines" && "$(wc -l <<<"$pw_lines" | tr -d ' ')" == 1 ]] ||
  die "the throwaway brain got more than one database password across its commands: $pw_lines"
read -r _ pw _ url_pw <<<"$pw_lines"
[[ "$pw" == "$url_pw" ]] || die "the throwaway database URL does not carry the throwaway password"
assert_no_secret_in_argv "$(keychain backup-passphrase)"
printf '11 3 true' > "$STUB_DIR/facts"
out="$(kb restore --test "$file" 2>&1)" && die "a restore with a missing page passed"
grep -q '11 pages, but the backup recorded 12' <<<"$out" || die "the page mismatch was not reported: $out"
rm -f "$STUB_DIR/facts"
ok "restore --test restores into a throwaway brain, re-stamps it, compares it with the backup, and removes it"

# --- the backup directory, only through a container -----------------------------------
#
# macOS refuses a job launchd starts on an external drive; Docker Desktop is
# allowed. With the container's mount mapped elsewhere, any read or write kb
# made of the directory itself would miss.
touch "$STUB_DIR/store-elsewhere"
dir="$work/config/backups"
on_host="$(find "$dir" -name '*.kbbackup' | wc -l | tr -d ' ')"
out="$(kb backup 2>&1)" || die "a backup through the container failed: $out"
[[ "$(find "$dir" -name '*.kbbackup' | wc -l | tr -d ' ')" == "$on_host" ]] || die "kb wrote the backup itself"
stored="$(find "$STUB_DIR/store$dir" -name 'katabrain-kbbackup-*.kbbackup')"
[[ -n "$stored" && -z "$(find "$STUB_DIR/store$dir" -name '*.partial')" ]] ||
  die "the container did not write and rename the backup: $out"
[[ "$(ls -l "$stored" | cut -c1-10)" == "-rw-------" ]] || die "the container left the backup readable by others"
out="$(kb backup list 2>&1)"
grep -q "$(basename "$stored")" <<<"$out" || die "list did not read the directory through the container: $out"
out="$(kb restore --test "$dir/$(basename "$stored")" 2>&1)" || die "restore did not read the backup through the container: $out"
rm -f "$STUB_DIR/store-elsewhere"
rm -rf "$STUB_DIR/store"
ok "backups are written, renamed, listed and read only through a container"

touch "$STUB_DIR/store-denied"
out="$(kb backup 2>&1)" && die "a backup the directory refused was reported as done: $out"
grep -q 'cannot write backups to' <<<"$out" || die "the refusal was not named: $out"
[[ -f "$work/config/backup.failed" ]] || die "the failed backup was not recorded"
out="$(kb notify summary --print 2>&1)" || true
grep -q 'The backup at .* failed' <<<"$out" || die "a failed backup raised no alert: $out"
rm -f "$STUB_DIR/store-denied"
out="$(kb backup 2>&1)" || die "the backup after the refusal failed: $out"
[[ ! -f "$work/config/backup.failed" ]] || die "a backup that succeeded left the failure recorded"
out="$(kb notify summary --print 2>&1)" || true
if grep -q 'The backup at .* failed' <<<"$out"; then die "the alert outlived the next good backup: $out"; fi
ok "a failed backup is recorded and raised until one succeeds"

# --- restore -----------------------------------------------------------------------------------

printf 'sk-proj-TESTONLY-ROTATED00000000000000' > "$STUB_DIR/keychain/com.katabrain.kbbackup__openai-api-key"
rm -f "$STUB_DIR/keychain/com.katabrain.kbbackup__anthropic-api-key"
rm -rf "$STUB_DIR/vol/kbbackup_gbrain-data"
mkdir -p "$STUB_DIR/vol/kbbackup_gbrain-data" && printf 'newer state\n' > "$STUB_DIR/vol/kbbackup_gbrain-data/marker"
before="$(find "$work/config/backups" -name '*.kbbackup' | wc -l | tr -d ' ')"
rm -rf "$work/config/agent-tools"
out="$(kb restore --yes "$file" 2>&1)" || die "restore failed: $out"
[[ -x "$work/config/agent-tools/market-collect" ]] || die "the agent's tools were not restored where there were none: $out"
[[ -f "$STUB_DIR/vol/kbbackup_gbrain-data/brain-knowledge/page.md" && ! -e "$STUB_DIR/vol/kbbackup_gbrain-data/marker" ]] ||
  die "the brain's volume was not replaced"
[[ "$(keychain anthropic-api-key)" == "$ANTHROPIC" ]] || die "a missing secret was not restored"
[[ "$(cat "$work/config/restamp.pending" 2>/dev/null)" == "$file" ]] || die "the restore left kb up no re-stamp to do"
[[ "$(keychain openai-api-key)" == "sk-proj-TESTONLY-ROTATED00000000000000" ]] || die "a newer secret was overwritten"
(( $(find "$work/config/backups" -name '*.kbbackup' | wc -l | tr -d ' ') == before + 1 )) ||
  die "no safety backup was taken before replacing the data"
grep -q 'Next: ./kb up' <<<"$out" || die "restore must point at kb up"
ok "restore replaces the volumes, takes a safety backup first, restores missing secrets and keeps newer ones"

# --- a crafted backup ---------------------------------------------------------------------------

# A backup from somewhere else, opened with its passphrase: entries kb did not
# write must not reach the secret store, whatever their names.
rm -rf "$work/craft" && decrypt "$file" "$work/craft"
{
  printf '%s\n' 'evil" -A -s "com.katabrain.kbbackup=abc123' '../../escape=abc123'
  grep -v '^anthropic-api-key=' "$work/craft/secrets.env"
  printf 'anthropic-api-key=not-an-anthropic-key\n'
} > "$work/craft/secrets.env.new" && mv "$work/craft/secrets.env.new" "$work/craft/secrets.env"
( cd "$work/craft" && find . -type f ! -name SHA256SUMS | sort | sed 's#^\./##' | while IFS= read -r f; do
    if command -v sha256sum >/dev/null; then sha256sum "$f"; else shasum -a 256 "$f"; fi
  done > SHA256SUMS )
tar -C "$work/craft" -czf - . | openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -salt -pass fd:3 \
  -out "$work/crafted.kbbackup" 3< <(keychain backup-passphrase)
rm -f "$STUB_DIR/keychain/com.katabrain.kbbackup__anthropic-api-key"
printf 'still here\n' > "$STUB_DIR/vol/kbbackup_gbrain-data/marker"
out="$(kb restore --yes "$work/crafted.kbbackup" 2>&1)" && die "a restore without a usable Anthropic key went ahead: $out"
grep -q 'nothing was replaced: no usable anthropic-api-key' <<<"$out" || die "the missing key was not named: $out"
[[ -f "$STUB_DIR/vol/kbbackup_gbrain-data/marker" ]] || die "the data was replaced before the missing key was found"
[[ "$(grep -c 'ignored an entry the backup should not hold' <<<"$out")" == 2 ]] ||
  die "the foreign entries were not reported: $out"
grep -q "ignored the backup's anthropic-api-key" <<<"$out" || die "the malformed key was not reported: $out"
[[ ! -e "$STUB_DIR/keychain/com.katabrain.kbbackup__anthropic-api-key" ]] || die "a malformed key reached the store"
if [[ -n "$(find "$work" \( -name '*escape*' -o -name '*"*' \) -print -quit)" ]]; then
  die "a crafted name reached the secret store"
fi
printf '%s' "$ANTHROPIC" > "$STUB_DIR/keychain/com.katabrain.kbbackup__anthropic-api-key"
ok "a crafted backup's foreign or malformed secrets are ignored, and a restore missing a key stops before replacing anything"

# --- a backup from before v0.3.0 ----------------------------------------------------------------

# Its agent ran on AlphaClaw: the brain comes back, the agent's volume does
# not, AlphaClaw's own secrets are dropped quietly, and an agent key comes back
# under the store's name for it.
rm -rf "$work/craft" && decrypt "$file" "$work/craft"
printf 'ALPHACLAW_VERSION=0.9.37\nAGENT=yes\n' >> "$work/craft/manifest.env"
mkdir -p "$work/craft-agent/.alphaclaw" && tar -C "$work/craft-agent" -cf "$work/craft/agent-data.tar" .
printf 'setup-password=%s\nwebhook-token=%s\nagent-key-TAVILY_API_KEY=tvly-TESTONLY-0000000\n' \
  "$(printf 'a%.0s' {1..48})" "$(printf 'b%.0s' {1..64})" >> "$work/craft/secrets.env"
( cd "$work/craft" && find . -type f ! -name SHA256SUMS | sort | sed 's#^\./##' | while IFS= read -r f; do
    if command -v sha256sum >/dev/null; then sha256sum "$f"; else shasum -a 256 "$f"; fi
  done > SHA256SUMS )
tar -C "$work/craft" -czf - . | openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -salt -pass fd:3 \
  -out "$work/alphaclaw.kbbackup" 3< <(keychain backup-passphrase)
mkdir -p "$STUB_DIR/vol/kbbackup_agent-data/.openclaw"
out="$(kb restore --yes "$work/alphaclaw.kbbackup" 2>&1)" || die "restoring a backup from before v0.3.0 failed: $out"
grep -q "the backup's agent ran on AlphaClaw" <<<"$out" || die "the skipped agent was not explained: $out"
[[ ! -d "$STUB_DIR/vol/kbbackup_agent-data/.alphaclaw" ]] || die "AlphaClaw's volume was restored"
[[ -f "$STUB_DIR/vol/kbbackup_gbrain-data/brain-knowledge/page.md" ]] || die "the brain was not restored"
if grep -q 'ignored an entry' <<<"$out"; then die "AlphaClaw's secrets were reported as foreign: $out"; fi
[[ ! -e "$STUB_DIR/keychain/com.katabrain.kbbackup__setup-password" ]] || die "AlphaClaw's dashboard password reached the store"
[[ "$(keychain agent-key-tavily-api-key)" == tvly-TESTONLY-0000000 ]] || die "the agent key was not restored"
grep -qx 'KATABRAIN_AGENT_KEYS=TAVILY_API_KEY' "$work/config/settings.env" || die "the agent key's name was not recorded"
assert_no_secret_in_argv tvly-TESTONLY-0000000
ok "a backup from before v0.3.0 restores the brain and the agent's keys, and leaves AlphaClaw's agent behind"

# --- retention ----------------------------------------------------------------------------------

rm -f "$work/config/backups"/*.kbbackup
printf 'KATABRAIN_BACKUP_KEEP=2\n' >> "$work/config/settings.env"
for _ in 1 2 3; do kb backup >/dev/null 2>&1 || die "backup failed"; done
[[ "$(find "$work/config/backups" -name '*.kbbackup' | wc -l | tr -d ' ')" == 2 ]] || die "retention did not keep 2"
ok "retention keeps the newest backups"

# --- schedule ------------------------------------------------------------------------------------

mkdir -p "$work/bin" "$work/home"
for tool in launchctl systemctl; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/scheduler.log"\n' "$tool" "$STUB_DIR" > "$work/bin/$tool"
  chmod +x "$work/bin/$tool"
done
sched() { PATH="$work/bin:$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" kb "$@"; }
out="$(sched backup schedule 02:15 2>&1)" || die "backup schedule failed: $out"
grep -q 'a backup every day at 02:15' <<<"$out" || die "schedule did not confirm: $out"
if [[ "$(uname -s)" == Darwin ]]; then
  plist="$work/home/Library/LaunchAgents/com.katabrain.kbbackup.backup.plist"
  plutil -lint "$plist" >/dev/null || die "the backup plist is not valid"
  grep -q "<string>$root/kb</string><string>backup</string>" "$plist" || die "the job does not run kb backup"
else
  grep -qx 'OnCalendar=\*-\*-\* 02:15:00' "$work/home/.config/systemd/user/katabrain-kbbackup-backup.timer" ||
    die "the backup timer is wrong"
fi
sched backup unschedule >/dev/null 2>&1 || die "unschedule failed"
if [[ -n "$(find "$work/home" -name '*kbbackup*' -print -quit)" ]]; then die "unschedule left the job behind"; fi
ok "backup schedule installs a daily job; unschedule removes it"

echo "all backup checks passed"

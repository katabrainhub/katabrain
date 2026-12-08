#!/usr/bin/env bash
#
# kb update against the stubs and a throwaway git origin holding releases of
# this checkout: --check changes nothing; a routine release is applied
# unattended, after a backup, by the target release's own kb; an attention
# release waits for you; a release that fails to start is rolled back to the
# previous one with the pre-update backup; a pin older than the running one
# is refused; a checkout ahead of the newest release stays put.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
stubs="$root/tests/kb/stubs"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

export STUB_DIR="$work/stub"
mkdir -p "$STUB_DIR" "$work/bin" "$work/home"
for tool in launchctl systemctl; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/scheduler.log"\n' "$tool" "$STUB_DIR" > "$work/bin/$tool"
  chmod +x "$work/bin/$tool"
done

readonly PAT="github_pat_TESTONLY0000000000000000000000"
readonly OPENAI="sk-proj-TESTONLY000000000000000000"
readonly ANTHROPIC="sk-ant-api03-TESTONLY000000000000000"

g() { git -C "$1" -c user.name=test -c user.email=test@example.invalid -c advice.detachedHead=false "${@:2}"; }
# release <repo> <tag> <label> <note>: commit what is there as that release.
release() {
  printf 'KB_RELEASE=%s\nKB_RELEASE_LABEL=%s\nKB_RELEASE_NOTE=%s\n' "$2" "$3" "$4" > "$1/release.env"
  g "$1" add -A && g "$1" commit -qm "$2" && g "$1" tag "$2"
}
publish() { release "$work/maint" "$@" && g "$work/maint" push -q origin main --tags; }

# This working tree as release v0.1.0 of a repository only this test sees;
# the installed checkout is a clone of it, as a user's would be.
mkdir -p "$work/src"
tar -C "$root" --exclude=.git -cf - . | tar -xf - -C "$work/src"
git init -q "$work/src" && g "$work/src" symbolic-ref HEAD refs/heads/main
release "$work/src" v0.1.0 routine "First release."
git clone -q --bare "$work/src" "$work/origin.git"
git clone -q "$work/origin.git" "$work/kb" && g "$work/kb" switch -q --detach v0.1.0
git clone -q "$work/origin.git" "$work/maint"

kb() {
  env NO_COLOR=1 PATH="$work/bin:$PATH" HOME="$work/home" XDG_CONFIG_HOME="$work/home/.config" \
    KATABRAIN_INSTANCE=kbupdate KATABRAIN_CONFIG_DIR="$work/config" \
    KATABRAIN_KEYSTORE=keychain KATABRAIN_SECURITY_BIN="$stubs/security" \
    KATABRAIN_CURL_BIN="$stubs/curl" KATABRAIN_DOCKER_BIN="$stubs/docker" KATABRAIN_PORT=3999 \
    "$work/kb/kb" "$@"
}
at() { g "$work/kb" describe --tags --exact-match HEAD 2>/dev/null || g "$work/kb" rev-parse --short HEAD; }
backups() { find "$work/config/backups" -name '*.kbbackup' 2>/dev/null | wc -l | tr -d ' '; }

printf '%s\n' you/knowledge main "$PAT" "$OPENAI" "$ANTHROPIC" | kb setup --brain-only >/dev/null 2>&1 || die "setup failed"
mkdir -p "$STUB_DIR/vol/kbupdate_gbrain-data/brain-knowledge"
printf 'a page\n' > "$STUB_DIR/vol/kbupdate_gbrain-data/brain-knowledge/page.md"

# --- a routine release ---------------------------------------------------------------------

out="$(kb update 2>&1)" || die "update with nothing new failed: $out"
grep -q 'already on v0.1.0\|not behind' <<<"$out" || die "nothing new was not said: $out"

publish v0.2.0 routine "Fixes only; nothing to do."
out="$(kb update --check 2>&1)" || die "update --check failed: $out"
grep -q 'Release v0.2.0 (routine), from v0.1.0' <<<"$out" && grep -q 'Fixes only; nothing to do.' <<<"$out" ||
  die "--check did not show the release and its note: $out"
[[ "$(at)" == v0.1.0 && "$(backups)" == 0 ]] || die "--check changed something"
grep -qx 'v0.2.0 routine' "$work/config/update.available" || die "--check did not record the release"
ok "update --check shows the release, its label and note, and changes nothing"

: > "$STUB_DIR/argv.log"
out="$(kb update --routine-only 2>&1)" || die "the routine update failed: $out"
[[ "$(at)" == v0.2.0 ]] || die "the checkout is at $(at), not v0.2.0: $out"
[[ "$(backups)" == 1 ]] || die "no backup was taken before the update"
grep -q 'compose .*up --detach --wait' "$STUB_DIR/argv.log" || die "the release was not started"
grep -q 'compose .* build gbrain$' "$STUB_DIR/argv.log" || die "a brain-only kb up built more than the brain"
grep -q 'updated to v0.2.0' <<<"$out" && grep -q 'Next: ./kb status' <<<"$out" || die "the update did not conclude: $out"
[[ "$(grep -c '^Next:' <<<"$out")" == 1 ]] || die "nested commands printed their own next steps: $out"
[[ ! -e "$work/config/update.state" && ! -e "$work/config/update.available" ]] || die "the update left its state behind"
out="$(kb update 2>&1)" && grep -q 'already on v0.2.0' <<<"$out" || die "a second update did not see it is current: $out"
ok "a routine release is applied unattended, after a backup, and started by its own kb"

# --- an attention release that does not start ------------------------------------------------

# It writes a setting the previous release does not know, as a release that
# adds one does, before it fails: the rollback must still read the settings.
awk '{ print } /^kb_cmd_up\(\) \{$/ { print "  printf %s\\n KATABRAIN_NEW_SETTING=x >> \"$KB_SETTINGS\""; print "  die \"this release cannot start\"" }' "$work/maint/lib/brain.sh" \
  > "$work/brain.sh" && mv "$work/brain.sh" "$work/maint/lib/brain.sh"
publish v0.3.0 attention "Read this first: a new setting."
out="$(kb update --routine-only 2>&1)" || die "the nightly run failed on an attention release: $out"
grep -q 'needs your attention' <<<"$out" && [[ "$(at)" == v0.2.0 ]] || die "an attention release was applied unattended: $out"
out="$(kb notify summary --print 2>&1)" || true
grep -q 'Release v0.3.0 (attention) is available: ./kb update' <<<"$out" || die "the summary does not mention the release: $out"
ok "an attention release waits for you, and the morning summary says so"

printf 'local edit\n' >> "$work/kb/README.md"
out="$(kb update --yes 2>&1)" && die "an update ran over local changes"
grep -q 'local changes' <<<"$out" && [[ "$(at)" == v0.2.0 ]] || die "local changes were not explained: $out"
g "$work/kb" checkout -q -- README.md
ok "an update refuses to run over local changes"

before="$(backups)"
: > "$STUB_DIR/argv.log"; rm -f "$STUB_DIR/restored-db"
out="$(kb update --yes 2>&1)" && die "a release that does not start was reported as a success: $out"
[[ "$(at)" == v0.2.0 ]] || die "the checkout was left at $(at): $out"
grep -q 'this release cannot start' <<<"$out" && grep -q 'rolled back to v0.2.0' <<<"$out" || die "the rollback was not reported: $out"
[[ "$(cat "$STUB_DIR/restored-db" 2>/dev/null)" == "PGDMP stub dump" ]] || die "the pre-update backup was not restored"
grep -q 'exec -T -u bun gbrain gbrain-restamp$' "$STUB_DIR/argv.log" && [[ ! -f "$work/config/restamp.pending" ]] ||
  die "the rollback's kb up did not re-stamp the restored checkout: $out"
(( $(backups) == before + 2 )) || die "expected the pre-update and the pre-restore backups, have $(( $(backups) - before ))"
grep -q '^[0-9]* v0.3.0$' "$work/config/update.failed" || die "the failure was not recorded"
out="$(kb notify summary --print 2>&1)" || true
grep -q 'The update to v0.3.0 failed and was rolled back' <<<"$out" || die "the summary does not raise the failure: $out"
if grep -q KATABRAIN_NEW_SETTING "$work/config/settings.env"; then die "the failed release's setting survived the rollback"; fi
ok "a release that does not start is rolled back to the previous one with the pre-update backup, re-stamped, and raised"

# --- pins and history --------------------------------------------------------------------------

sed -i.bak 's/^GBRAIN_VERSION=.*/GBRAIN_VERSION=0.50.0.0/' "$work/maint/versions.env" && rm -f "$work/maint/versions.env.bak"
publish v0.3.1 routine "Older Gbrain."
out="$(kb update --to v0.3.1 --yes 2>&1)" && die "an older Gbrain pin was accepted"
grep -q 'pins GBRAIN_VERSION=0.50.0.0, older than' <<<"$out" && [[ "$(at)" == v0.2.0 ]] ||
  die "the older pin was not explained: $out"
ok "a release pinning an older Gbrain is refused, even with --to"

g "$work/maint" commit -q --allow-empty -m "development past the release" && g "$work/maint" push -q origin main
g "$work/kb" fetch -q origin && g "$work/kb" switch -q --detach origin/main
out="$(kb update --yes 2>&1)" || die "a checkout ahead of the release failed: $out"
grep -q 'is not behind v0.3.1' <<<"$out" || die "a newer checkout was moved: $out"
g "$work/kb" switch -q --detach v0.2.0
ok "a checkout ahead of the newest release stays where it is"

# --- schedule ------------------------------------------------------------------------------------

out="$(kb update schedule 04:45 2>&1)" || die "update schedule failed: $out"
grep -q 'attention releases wait for you' <<<"$out" || die "schedule did not confirm: $out"
if [[ "$(uname -s)" == Darwin ]]; then
  grep -q "<string>$work/kb/kb</string><string>update</string><string>--routine-only</string>" \
    "$work/home/Library/LaunchAgents/com.katabrain.kbupdate.update.plist" || die "the job does not run update --routine-only"
else
  grep -q 'kb" update --routine-only$' "$work/home/.config/systemd/user/katabrain-kbupdate-update.service" ||
    die "the service does not run update --routine-only"
fi
kb update unschedule >/dev/null 2>&1 || die "unschedule failed"
if [[ -n "$(find "$work/home" -name '*kbupdate*' -print -quit)" ]]; then die "unschedule left the job behind"; fi
ok "update schedule installs a nightly routine-only job; unschedule removes it"

echo "all update checks passed"

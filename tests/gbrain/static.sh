#!/usr/bin/env bash
#
# Brain image tests that need no image: script syntax, the sources-file
# validator, selfcheck coverage of every source, and the supervisor's autopilot
# hold. Runs on any machine with bash, git and jq.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dir="$root/images/gbrain"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

# --- Syntax -------------------------------------------------------------------

for f in entrypoint.sh supervisor.sh selfcheck.sh gbrain-wrapper.sh activate-persistence.sh restamp.sh ../shared/secrets.sh; do
  bash -n "$dir/$f" || die "$f does not parse"
done
ok "scripts parse"

# --- Secrets loader -------------------------------------------------------------

mkdir -p "$work/secrets"
printf 'sk-test-value' > "$work/secrets/OPENAI_API_KEY"
printf 'postgresql://u:p$w@db:5432/x?sslmode=disable' > "$work/secrets/DATABASE_URL"
printf 'evil' > "$work/secrets/LD_PRELOAD"
printf 'evil' > "$work/secrets/PATH"
printf 'not-a-credential' > "$work/secrets/GBRAIN_PUBLIC_URL"
load() {
  env -i PATH="$PATH" KATABRAIN_SECRETS_DIR="$work/secrets" "$@" bash -c '
    source "$1"; katabrain_load_secrets || exit $?
    printf "%s|%s|%s|%s|%s\n" "${OPENAI_API_KEY:-}" "${GBRAIN_DATABASE_URL:-}" "${LD_PRELOAD:-}" "${GBRAIN_PUBLIC_URL:-}" "$PATH"' _ "$root/images/shared/secrets.sh"
}
out="$(load)"
[[ "$out" == "sk-test-value|postgresql://u:p\$w@db:5432/x?sslmode=disable|||$PATH" ]] ||
  die "secrets loader: unexpected environment: $out"
ok "secrets load as credentials only, literally, and set GBRAIN_DATABASE_URL"
[[ "$(load OPENAI_API_KEY=sk-test-value)" == sk-test-value* ]] || die "an identical value in the environment must be accepted"
if load OPENAI_API_KEY=other >/dev/null 2>&1; then die "a conflicting environment value must be refused"; fi
ok "a secret that conflicts with the environment is refused"

# --- Sources-file validator ---------------------------------------------------
#
# The jq program is extracted from the entrypoint rather than copied: a copy
# would drift, and a drifted allowlist check is worse than none.

sed -n '/# BEGIN sources validator/,/# END sources validator/p' "$dir/entrypoint.sh" \
  | sed -n "/jq -r '/,/' \"\$SOURCES_FILE\")\"/p" \
  | sed -e "1s/.*jq -r '//" -e "\$s/' \"\$SOURCES_FILE\")\"//" > "$work/validator.jq"
[[ -s "$work/validator.jq" ]] || die "could not extract the validator from entrypoint.sh"

validate() { jq -r -f "$work/validator.jq" "$1"; }

[[ -z "$(validate "$root/config/sources.example.json")" ]] || \
  die "the example sources file is rejected: $(validate "$root/config/sources.example.json")"
ok "example sources file is valid"

reject() {
  local label="$1" filter="$2" expect="$3" err
  jq "$filter" "$root/config/sources.example.json" > "$work/bad.json"
  err="$(validate "$work/bad.json")"
  [[ "$err" == *"$expect"* ]] || die "$label: expected '$expect', got '${err:-accepted}'"
  ok "rejects $label"
}
reject "a non-GitHub repository" '.sources[0].repository = "https://gitlab.com/a/b.git"' "github.com"
reject "a path outside /data" '.sources[0].path = "/tmp/x"' "/data/"
reject "a credential value instead of a name" '.sources[0].credential_env = "ghp_abc"' "NAME"
reject "an unknown default source" '.default_source = "other"' "default_source"
reject "a duplicate source" '.sources += [.sources[0]]' "duplicate"

# --- Selfcheck covers every source ---------------------------------------------
#
# Two real repositories with real remotes, so ahead/behind/dirty are genuine.

mk() {
  git init -q --bare "$work/$1.git" -b main
  git clone -q "$work/$1.git" "$work/data/$1" 2>/dev/null
  echo hello > "$work/data/$1/README.md"
  git -C "$work/data/$1" add -A
  git -C "$work/data/$1" -c user.email=ci@example.test -c user.name=ci commit -qm init
  git -C "$work/data/$1" push -q origin main
}
mkdir -p "$work/data"
mk personal
mk team
cat > "$work/sources.json" <<EOF
{"version":1,"default_source":"personal","sources":[
 {"id":"personal","name":"P","repository":"https://github.com/example/p.git","branch":"main","path":"$work/data/personal","credential_env":"A"},
 {"id":"team","name":"T","repository":"https://github.com/example/t.git","branch":"main","path":"$work/data/team","credential_env":"B"}]}
EOF
selfcheck() { KATABRAIN_LIB_DIR="$root/images/shared" GBRAIN_SOURCES_FILE="$work/sources.json" bash "$dir/selfcheck.sh" 2>&1 || true; }

out="$(selfcheck)"
grep -q 'checking personal' <<<"$out" && grep -q 'checking team' <<<"$out" || \
  die "selfcheck did not visit both sources: $out"
ok "selfcheck visits every source"

echo drift > "$work/data/team/untracked.md"
grep -q 'DEGRADED: source team: working tree is dirty' <<<"$(selfcheck)" || \
  die "a dirty second source was not reported"
ok "selfcheck reports a dirty second source"

# Managed persistence stamps a checkout with its directory's identity; a
# restore re-creates the directory. GNU stat only, as in the image.
if stat -c '%d %i' "$work" >/dev/null 2>&1; then
  restamp_check() { KATABRAIN_LIB_DIR="$root/images/shared" GBRAIN_SOURCES_FILE="$work/sources.json" bash "$dir/restamp.sh" --check 2>&1; }
  out="$(restamp_check)" || die "a checkout without a stamp was reported: $out"
  read -r device inode < <(stat -c '%d %i' "$work/data/personal")
  printf '{"version":1,"device":"%s","inode":"%s"}' "$device" "$inode" > "$work/data/personal/.gbrain-owner.json"
  out="$(restamp_check)" || die "a checkout matching its stamp was reported: $out"
  if grep -q 're-created' <<<"$(selfcheck)"; then die "selfcheck reported a checkout that matches its stamp"; fi
  mv "$work/data/personal" "$work/data/personal.old" && cp -a "$work/data/personal.old" "$work/data/personal"
  rc=0; out="$(restamp_check)" || rc=$?
  (( rc == 3 )) && grep -q 're-created checkout: source personal' <<<"$out" ||
    die "a re-created checkout was not reported (exit $rc): $out"
  grep -q 'DEGRADED: source personal: its checkout was re-created' <<<"$(selfcheck)" ||
    die "selfcheck did not report the re-created checkout"
  rm -rf "$work/data/personal" && mv "$work/data/personal.old" "$work/data/personal"
  rm -f "$work/data/personal/.gbrain-owner.json"
  ok "a re-created checkout is told apart from one that matches its stamp"
fi

rm -rf "$work/data/team"
out="$(selfcheck)"
grep -q 'DEGRADED: source team has no git checkout' <<<"$out" || die "a missing checkout was not reported"
grep -q 'checking personal' <<<"$out" || die "one broken source silenced the others"
ok "a missing source degrades without silencing the rest"

# --- Wiring that must not regress ------------------------------------------------

grep -Fq 'exec gosu bun /usr/bin/tini -- "$0" "$@"' "$dir/entrypoint.sh" || die "privilege drop missing"
grep -Fq '/usr/local/bin/gbrain-selfcheck || true' "$dir/entrypoint.sh" || die "boot selfcheck must stay non-fatal"
grep -Fq 'wait -n -p exited_pid' "$dir/supervisor.sh" || die "supervisor no longer waits on both children"
grep -Eq '^readonly GRACEFUL_STOP_SECONDS=(1[0-9]|2[0-5])$' "$dir/supervisor.sh" || \
  die "GRACEFUL_STOP_SECONDS must stay under the 30s stop window"
ok "boot and supervisor wiring intact"

# --- Supervisor: the autopilot hold, and shutdown during it ---------------------

mkdir -p "$work/bin" "$work/repo/.git"
cat > "$work/bin/bun" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *serve*)     echo "[stub] http up";      while :; do sleep 1; done ;;
  *autopilot*) echo "[stub] autopilot up"; while :; do sleep 1; done ;;
esac
STUB
chmod +x "$work/bin/bun"
export PATH="$work/bin:$PATH" GBRAIN_KNOWLEDGE_DIR="$work/repo" PORT=3131 \
       GBRAIN_PUBLIC_URL=http://localhost:3131 GBRAIN_AUTOPILOT_INTERVAL_SECONDS=3600

GBRAIN_AUTOPILOT_START_DELAY_SECONDS=4 bash "$dir/supervisor.sh" > "$work/a.log" 2>&1 &
sup=$!; sleep 1
if grep -q 'starting autopilot' "$work/a.log"; then die "autopilot started during the hold"; fi
sleep 5
grep -q 'starting autopilot' "$work/a.log" || die "autopilot never started after the hold"
kill -TERM "$sup" 2>/dev/null || true; wait "$sup" 2>/dev/null || true
ok "autopilot is held, then starts"

GBRAIN_AUTOPILOT_START_DELAY_SECONDS=30 bash "$dir/supervisor.sh" > "$work/b.log" 2>&1 &
sup=$!; sleep 2
start=$(date +%s); kill -TERM "$sup" 2>/dev/null || true; wait "$sup" 2>/dev/null || true
elapsed=$(( $(date +%s) - start ))
(( elapsed <= 5 )) || die "shutdown during the hold took ${elapsed}s; a trap is being blocked"
ok "shutdown during the hold took ${elapsed}s"

echo "all static brain checks passed"

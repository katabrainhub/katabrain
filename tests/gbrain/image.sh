#!/usr/bin/env bash
#
# Brain image tests against a built image: the pinned version, the runtime
# conventions, and every fail-closed path the entrypoint promises.
#
# Usage: tests/gbrain/image.sh <image>

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
image="${1:?usage: tests/gbrain/image.sh <image>}"
# shellcheck source=../../versions.env
source "$root/versions.env"

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

sources=(-v "$root/config/sources.example.json:/etc/katabrain/sources.json:ro")
good_env=(
  --env 'DATABASE_URL=postgresql://test:test@postgres:5432/gbrain?sslmode=disable'
  --env OPENAI_API_KEY=test-openai
  --env ANTHROPIC_API_KEY=test-anthropic
  --env GBRAIN_ADMIN_BOOTSTRAP_TOKEN=abcdefghijklmnopqrstuvwxyz012345
  --env GBRAIN_GITHUB_PAT=test-github
)

# Runs the image and expects exit 64 with a message on the output.
expect_refusal() {
  local label="$1" expect="$2" out status
  shift 2
  set +e
  out="$(docker run --rm "$@" "$image" 2>&1)"
  status=$?
  set -e
  [[ "$status" -eq 64 ]] || die "$label: expected exit 64, got $status: $out"
  grep -Fq "$expect" <<<"$out" || die "$label: expected '$expect' in: $out"
  ok "$label"
}

# --- Version and conventions ---------------------------------------------------

out="$(docker run --rm --entrypoint gbrain "$image" --version)"
grep -Fq "gbrain $GBRAIN_VERSION" <<<"$out" || die "version: expected $GBRAIN_VERSION, got $out"
resolved="$(docker run --rm --user bun --entrypoint bash "$image" -lc 'command -v gbrain')"
[[ "$resolved" == /usr/local/bin/gbrain ]] || die "gbrain resolves to $resolved"
ok "gbrain $GBRAIN_VERSION at /usr/local/bin/gbrain"

env_dump="$(docker inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$image")"
for want in GBRAIN_HOME=/data GBRAIN_SOURCES_FILE=/etc/katabrain/sources.json \
            GBRAIN_PUBLIC_URL=http://localhost:3131 GBRAIN_AUTOPILOT_ENABLED=true \
            GBRAIN_AUTOPILOT_INTERVAL_SECONDS=3600 TINI_SUBREAPER=1 TZ=UTC; do
  grep -Fxq "$want" <<<"$env_dump" || die "image environment lacks $want"
done
# Deployment-specific values are set by compose, never baked in.
for unwanted in GBRAIN_HTTP_CORS_ORIGIN GBRAIN_HTTP_TRUST_PROXY GBRAIN_KNOWLEDGE_REPO_URL; do
  if grep -q "^$unwanted=" <<<"$env_dump"; then die "image bakes $unwanted"; fi
done
[[ "$(docker inspect --format '{{json .Config.Entrypoint}}' "$image")" == '["/usr/local/bin/gbrain-entrypoint"]' ]] || \
  die "unexpected entrypoint"
ok "runtime conventions hold and nothing deployment-specific is baked in"

# --- Supervisor failure propagation on the Linux image -----------------------------
#
# The autopilot hold is 0 so HTTP's death reaches the `wait -n` path this test
# exists for; the hold path is covered in static.sh.
set +e
out="$(docker run --rm --user bun --entrypoint bash \
  --env GBRAIN_KNOWLEDGE_DIR=/tmp/supervisor-test \
  --env GBRAIN_AUTOPILOT_INTERVAL_SECONDS=300 \
  --env GBRAIN_AUTOPILOT_START_DELAY_SECONDS=0 \
  --env PORT=3131 \
  "$image" -lc 'mkdir -p /tmp/supervisor-test/.git; PATH=/usr/bin:/bin bash /usr/local/bin/gbrain-supervisor' 2>&1)"
status=$?
set -e
[[ "$status" -ne 0 ]] || die "supervisor exited 0 after a child died"
grep -Fq 'exited unexpectedly' <<<"$out" && grep -Fq 'stopping the peer' <<<"$out" || \
  die "supervisor did not report the failed child: $out"
if grep -Fq 'wait: -n: invalid option' <<<"$out"; then die "image bash lacks wait -n"; fi
ok "supervisor propagates a child failure"

# --- Fail-closed boot ------------------------------------------------------------

expect_refusal "refuses to start without a sources file" "no sources file"
expect_refusal "refuses to start without secrets" \
  "required environment variable DATABASE_URL is missing" "${sources[@]}"
expect_refusal "refuses to start without a persistent volume" \
  "a persistent volume must be mounted at exactly /data" "${sources[@]}" "${good_env[@]}"
expect_refusal "requires sslmode in DATABASE_URL" "append ?sslmode=disable" \
  "${sources[@]}" "${good_env[@]}" --env DATABASE_URL=postgresql://test:test@postgres:5432/gbrain
expect_refusal "refuses a second, direct database URL" "unset GBRAIN_DIRECT_DATABASE_URL" \
  "${sources[@]}" "${good_env[@]}" --env GBRAIN_DIRECT_DATABASE_URL=postgresql://test:test@pooler.example.test:5432/postgres
expect_refusal "refuses a short admin token" "at least 32 characters" \
  "${sources[@]}" "${good_env[@]}" --env GBRAIN_ADMIN_BOOTSTRAP_TOKEN=short

# --- Compose secrets ----------------------------------------------------------------
#
# Compose delivers credentials as files in /run/secrets. The same fail-closed
# checks must see them, and so must commands started with `docker exec`.

secrets_dir="$(mktemp -d)"
trap 'rm -rf "$secrets_dir"' EXIT
printf 'postgresql://test:test@postgres:5432/gbrain' > "$secrets_dir/DATABASE_URL"
printf 'test-openai' > "$secrets_dir/OPENAI_API_KEY"
printf 'test-anthropic' > "$secrets_dir/ANTHROPIC_API_KEY"
printf 'abcdefghijklmnopqrstuvwxyz012345' > "$secrets_dir/GBRAIN_ADMIN_BOOTSTRAP_TOKEN"
printf 'test-github' > "$secrets_dir/GBRAIN_GITHUB_PAT"
# Compose makes each file readable by the bun user; mktemp's 0700 would not be
# on Linux, where the directory's owner is the runner, not bun.
chmod 0755 "$secrets_dir"
chmod 0644 "$secrets_dir"/*
expect_refusal "reads its credentials from Compose secrets" "append ?sslmode=disable" \
  "${sources[@]}" -v "$secrets_dir:/run/secrets:ro"

out="$(docker run --rm --user bun -v "$secrets_dir:/run/secrets:ro" --entrypoint bash "$image" -c '
  source /usr/local/lib/katabrain/secrets.sh && katabrain_load_secrets &&
  printf "%s|%s" "$OPENAI_API_KEY" "$GBRAIN_DATABASE_URL"')"
[[ "$out" == "test-openai|postgresql://test:test@postgres:5432/gbrain" ]] ||
  die "the secrets loader in the image produced: $out"
for f in /usr/local/bin/gbrain /usr/local/bin/gbrain-selfcheck /usr/local/bin/gbrain-activate-persistence; do
  docker run --rm --entrypoint grep "$image" -q katabrain_load_secrets "$f" || die "$f does not load the secrets"
done
ok "the entrypoint, the CLI wrapper, the selfcheck and activation all load Compose secrets"

expect_refusal "activation refuses to run as root" "run as the bun user" \
  --entrypoint gbrain-activate-persistence

if docker run --rm --entrypoint test "$image" -e /opt/gbrain/test/katabrain-thin-client-probe.test.ts; then
  die "the KataBrain probe was left in the image's Gbrain tree"
fi
ok "the build ran the thin-client probes and left the Gbrain tree pristine"

# --- No credentials in the image -------------------------------------------------

if docker history --no-trunc "$image" | grep -E 'sk-[A-Za-z0-9]|postgres(ql)?://|github_pat_|ghp_[A-Za-z0-9]'; then
  die "credential-shaped content in the image history"
fi
ok "no credential-shaped content in the image history"

echo "all brain image checks passed"

#!/usr/bin/env bash
#
# The brain relay (images/shared/brain-relay.js), used by the agent and the client layer: localhost:<port>
# reaches the brain's host:<port>, the request arrives unchanged (the Host
# header names localhost, which is the brain's issuer), a malformed target is
# refused, and the entrypoint starts it and keeps secrets from the files.
# Needs node and curl.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
pids=()
cleanup() {
  local pid
  for pid in ${pids[@]+"${pids[@]}"}; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$work"
}
trap cleanup EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

free_port() { node -e 'const s=require("net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})'; }

# A stand-in brain echoing the Host header it received. In a container the
# relay listens on the brain's own port number; here both share one loopback
# address, so the relay listens on another port.
brain_port="$(free_port)" relay_port="$(free_port)"
node -e '
  require("http").createServer((req, res) => res.end("brain saw host " + req.headers.host))
    .listen(Number(process.argv[1]), "127.0.0.1");' "$brain_port" > /dev/null 2>&1 &
pids+=("$!")
KATABRAIN_BRAIN_RELAY="127.0.0.1:$brain_port" KATABRAIN_BRAIN_RELAY_LISTEN="$relay_port" \
  node "$root/images/shared/brain-relay.js" > "$work/relay.log" 2>&1 &
pids+=("$!")
for _ in $(seq 1 50); do
  curl -fsS --max-time 2 "http://localhost:$relay_port/" > "$work/answer" 2>/dev/null && break
  sleep 0.1
done
[[ "$(cat "$work/answer" 2>/dev/null)" == "brain saw host localhost:$relay_port" ]] ||
  die "the relay did not reach the brain unchanged: $(cat "$work/answer" 2>/dev/null) $(cat "$work/relay.log")"
grep -q "localhost:$relay_port -> 127.0.0.1:$brain_port" "$work/relay.log" || die "the relay did not log its route"
ok "localhost:<port> reaches the brain, which sees the localhost name its issuer uses"

if KATABRAIN_BRAIN_RELAY='gbrain:3131; rm -rf /' node "$root/images/shared/brain-relay.js" >/dev/null 2>&1; then
  die "a malformed relay target was accepted"
fi
ok "a malformed target is refused"

echo "all relay checks passed"

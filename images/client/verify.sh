#!/usr/bin/env bash
#
# katabrain-verify: proves, from inside the container that should use the
# brain, that it can: the pinned thin client, its configuration, the relay,
# an authenticated round trip and, where OpenClaw is installed, the wiring
# katabrain-openclaw-setup applies. Prints PASS, WARN or FAIL per check.
#
# Exit status: 0 when nothing failed, 1 otherwise.

set -uo pipefail

readonly KATABRAIN_DIR="${KATABRAIN_DIR:-/opt/katabrain}"
readonly GBRAIN="$KATABRAIN_DIR/bin/gbrain"

# The client secret may come as a Compose secret file instead of the
# environment, so an existing entrypoint needs no change.
secret_file="${KATABRAIN_SECRETS_DIR:-/run/secrets}/GBRAIN_REMOTE_CLIENT_SECRET"
if [[ -z "${GBRAIN_REMOTE_CLIENT_SECRET:-}" && -r "$secret_file" ]]; then
  GBRAIN_REMOTE_CLIENT_SECRET="$(<"$secret_file")"
  export GBRAIN_REMOTE_CLIENT_SECRET
fi
failed=0

pass() { printf 'PASS %s\n' "$*"; }
warn() { printf 'WARN %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; failed=1; }

# --- The client itself ---------------------------------------------------------

expected="$(sed -n '1p' "$KATABRAIN_DIR/VERSION" 2>/dev/null)"
actual="$("$KATABRAIN_DIR/bin/gbrain-thin" --version 2>/dev/null)"
if [[ -n "$actual" && "$actual" == "$expected" ]]; then
  pass "thin client $actual, as built for this layer"
else
  fail "thin client reports '${actual:-nothing}', expected '${expected:-?}'; is this image glibc-based?"
fi

# --- Configuration ----------------------------------------------------------------

missing=()
for name in GBRAIN_HOME GBRAIN_REMOTE_ISSUER_URL GBRAIN_REMOTE_MCP_URL GBRAIN_REMOTE_CLIENT_ID GBRAIN_REMOTE_CLIENT_SECRET; do
  [[ -n "${!name:-}" ]] || missing+=("$name")
done
if (( ${#missing[@]} )); then
  fail "not set: ${missing[*]} (see integrations/openclaw/README.md)"
else
  pass "GBRAIN_HOME and the four GBRAIN_REMOTE_* variables are set"
fi

issuer="${GBRAIN_REMOTE_ISSUER_URL:-}"
if [[ "$issuer" =~ ^https:// ]]; then
  pass "issuer $issuer is https"
elif [[ "$issuer" =~ ^http://(localhost|127\.0\.0\.1):([0-9]+)/?$ ]]; then
  port="${BASH_REMATCH[2]}"
  if [[ -n "${KATABRAIN_BRAIN_RELAY:-}" ]]; then
    if [[ "${KATABRAIN_BRAIN_RELAY##*:}" == "$port" ]]; then
      pass "issuer $issuer, reached through the relay to $KATABRAIN_BRAIN_RELAY"
    else
      fail "KATABRAIN_BRAIN_RELAY ($KATABRAIN_BRAIN_RELAY) and the issuer use different ports"
    fi
  elif (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
    pass "issuer $issuer answers on this host"
  else
    fail "issuer $issuer, but nothing here listens on $port; set KATABRAIN_BRAIN_RELAY=<brain service>:$port"
  fi
elif [[ -n "$issuer" ]]; then
  fail "issuer $issuer is neither https nor http://localhost; Gbrain's OAuth refuses it"
fi

config="${GBRAIN_HOME:-/nonexistent}/.gbrain/config.json"
if [[ ! -f "$config" ]]; then
  fail "no thin-client profile at $config; run katabrain-openclaw-setup (or: $GBRAIN init --mcp-only --non-interactive --json)"
elif grep -q '"oauth_client_secret"' "$config"; then
  fail "$config holds the client secret; delete it and rerun init with the secret in the environment only"
elif grep -q '"database_url"' "$config"; then
  fail "$config holds a database URL; a thin client must never have one"
else
  pass "thin-client profile at $config, without secret or database URL"
fi

# --- Round trip -----------------------------------------------------------------------

if (( failed == 0 )); then
  if out="$("$GBRAIN" search katabrain --json 2>&1)"; then
    pass "authenticated with the brain and searched it"
  else
    fail "the brain refused or could not be reached: $(tail -2 <<<"$out")"
  fi
else
  warn "round trip skipped until the failures above are fixed"
fi

# --- OpenClaw wiring (where OpenClaw is installed) ---------------------------------------

if command -v openclaw >/dev/null; then
  workspace="${KATABRAIN_OPENCLAW_WORKSPACE:-${OPENCLAW_WORKSPACE:-$HOME/.openclaw/workspace}}"
  for f in hooks/katabrain/memory-contract/AGENTS.md hooks/katabrain/governance/AGENTS.md skills/capture/SKILL.md skills/query/SKILL.md; do
    [[ -f "$workspace/$f" ]] || { warn "$workspace/$f is missing; run katabrain-openclaw-setup"; continue; }
  done
  session_paths="$(openclaw config get hooks.internal.entries.bootstrap-extra-files.paths --json 2>/dev/null || true)"
  if grep -qF '"hooks/katabrain/memory-contract/AGENTS.md"' <<<"$session_paths" &&
      grep -qF '"hooks/katabrain/governance/AGENTS.md"' <<<"$session_paths"; then
    pass "every session loads the memory contract and the governing-file rules"
  else
    warn "sessions do not load the memory contract and the governing-file rules; run katabrain-openclaw-setup"
  fi
  if openclaw approvals get --json 2>/dev/null | grep -qF "\"$GBRAIN\""; then
    pass "$GBRAIN is on the exec allowlist"
  else
    warn "$GBRAIN is not on the exec allowlist; the agent will be asked to approve every call"
  fi
fi

exit "$failed"

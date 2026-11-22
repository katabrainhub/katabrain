# shellcheck shell=bash
#
# kb tunnel: remote access through a Cloudflare Tunnel, an add-on.
#
#   ./kb tunnel setup   connect a tunnel, prove /admin is behind Cloudflare
#                       Access, then move the brain to https://<hostname>
#   ./kb tunnel check   the same checks again (doctor and the alerts run them)
#   ./kb tunnel off     back to this machine only; the tunnel token is deleted
#
# The tunnel dials out from this machine, so nothing listens on a public port.
# Its public hostname and the Access application are made in the Cloudflare
# dashboard (docs/remote-access.md): kb never holds a Cloudflare API key.
#
# Once on, the brain's OAuth issuer is https://<hostname>, so every client,
# the agent and this machine's terminals included, reaches the brain there.
# Gbrain's admin pages and its OAuth consent live under /admin; /mcp, /token
# and /.well-known stay open to OAuth clients, and client registration is off.

kb_cmd_tunnel() {
  case "${1:-}" in
    setup) shift; kb_tunnel_setup "$@" ;;
    check) shift; kb_tunnel_check "$@" ;;
    off) shift; kb_tunnel_off "$@" ;;
    *) die "usage: ./kb tunnel setup | check | off [--yes]" ;;
  esac
}

kb_tunnel_setup() {
  [[ $# -eq 0 ]] || die "usage: ./kb tunnel setup"
  kb_brain_prepare
  kb_require_secret_store
  kb_brain_running || die "the brain is not running; run: ./kb up"
  if kb_tunnel_on; then
    ok "remote access is on at https://$KATABRAIN_TUNNEL_HOSTNAME"
    next "./kb tunnel check"
    return 0
  fi

  step "Remote access through a Cloudflare Tunnel"
  local host mode=required token
  host="$(ask "The brain's public hostname, in a domain on your Cloudflare account (e.g. brain.example.com)" \
    "${KATABRAIN_TUNNEL_HOSTNAME:-}")" || die "a hostname is required"
  host="$(tr '[:upper:]' '[:lower:]' <<<"$host")"
  [[ "$host" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]] || die "$host is not a hostname"
  secret_has tunnel-token && mode=keep
  token="$(kb_prompt_secret tunnel-token "$mode")" || die "a tunnel token is required"
  secret_set tunnel-token "$token"
  unset token
  KATABRAIN_TUNNEL_HOSTNAME="$host" KATABRAIN_TUNNEL_VERIFIED=""
  kb_write_settings

  step "In the Cloudflare dashboard (Zero Trust)"
  say "  1. Networks → Tunnels → your tunnel → Public hostnames → Add a public hostname:"
  say "       $host  →  type HTTP, URL gbrain:$KATABRAIN_PORT"
  say "  2. Access → Applications → Add an application → Self-hosted:"
  say "       domain $host, path admin; a policy that allows only you (your e-mail address)"
  say "  Without step 2 kb does not turn remote access on: /admin is the brain's dashboard."
  ask "Press Enter when both are done" >/dev/null || die "nothing changed"

  step "Connecting the tunnel"
  # Until the checks pass, the tunnel runs only for them.
  trap kb_tunnel_remove EXIT
  KB_WITH_TUNNEL=1 kb_compose_secrets up --detach --wait --wait-timeout 120 tunnel ||
    die "the tunnel did not connect; check its token (./kb secrets rotate tunnel-token) and ./kb compose logs tunnel"
  ok "tunnel connected"

  step "Checking https://$host"
  local i code=""
  for (( i = 0; i < 24; i++ )); do
    code="$(kb_tunnel_probe "https://$host/health")"
    [[ "${code%% *}" == 200 ]] && break
    sleep 5
  done
  [[ "${code%% *}" == 200 ]] ||
    die "https://$host/health answered ${code%% *}; route the public hostname to HTTP gbrain:$KATABRAIN_PORT (step 1), then rerun ./kb tunnel setup"
  kb_tunnel_report || die "remote access stays off and the tunnel is stopped; fix the above, then rerun ./kb tunnel setup"

  step "Moving the brain to https://$host"
  KATABRAIN_TUNNEL_VERIFIED=yes
  kb_write_settings
  trap - EXIT
  if ! kb_self up; then
    warn "the brain did not start on https://$host; going back to localhost"
    KATABRAIN_TUNNEL_VERIFIED=""
    kb_write_settings
    kb_tunnel_remove
    kb_self up || true
    die "remote access stays off; ./kb doctor"
  fi
  kb_self client refresh || warn "could not point the terminals at https://$host: ./kb client refresh"
  kb_tunnel_report || warn "a check failed after the move; see above"
  ok "remote access on: https://$host"
  next "./kb tunnel check  (./kb doctor and the half-hourly alerts run it too)"
}

kb_tunnel_off() {
  local yes=0
  case "${1:-}" in
    "") ;;
    --yes) yes=1 ;;
    *) die "usage: ./kb tunnel off [--yes]" ;;
  esac
  kb_brain_prepare
  kb_require_secret_store
  if [[ -z "${KATABRAIN_TUNNEL_HOSTNAME:-}" ]]; then
    ok "remote access is off"
    return 0
  fi
  if (( ! yes )); then
    confirm "Turn remote access off (the tunnel stops and its token is deleted)" || die "nothing changed"
  fi
  local host="$KATABRAIN_TUNNEL_HOSTNAME"
  kb_tunnel_remove
  KATABRAIN_TUNNEL_HOSTNAME="" KATABRAIN_TUNNEL_VERIFIED=""
  kb_write_settings
  store_delete "$KB_KEYCHAIN_SERVICE" tunnel-token || warn "could not delete the tunnel token from $(kb_secret_store_name)"
  ok "tunnel stopped and its token deleted"
  if kb_brain_running; then
    step "Moving the brain back to http://localhost:$KATABRAIN_PORT"
    kb_self up || die "the brain did not start; ./kb doctor"
    kb_self client refresh || warn "could not point the terminals back: ./kb client refresh"
  fi
  say "  In the Cloudflare dashboard, delete the tunnel, its public hostname $host and the Access"
  say "  application if you no longer need them."
  next "./kb status"
}

kb_tunnel_check() {
  [[ $# -eq 0 ]] || die "usage: ./kb tunnel check"
  kb_brain_prepare
  [[ -n "${KATABRAIN_TUNNEL_HOSTNAME:-}" ]] || { ok "remote access is off; the brain answers on this machine only"; return 0; }
  step "https://$KATABRAIN_TUNNEL_HOSTNAME"
  if kb_tunnel_report; then
    next "nothing; remote access is healthy"
  else
    next "the fixes above; docs/remote-access.md walks through the dashboard"
    return 1
  fi
}

kb_tunnel_remove() {
  KB_WITH_TUNNEL=1 kb_compose rm --stop --force tunnel >/dev/null 2>&1 || true
}

# kb_tunnel_probe <url>: "<status> <redirect>" of one GET, following nothing;
# "000 " when nothing answered.
kb_tunnel_probe() {
  local out
  out="$("$KB_CURL_BIN" -sS -o /dev/null --max-time 15 -w '%{http_code} %{redirect_url}' "$1" 2>/dev/null)" || true
  printf '%s' "${out:-000 }"
}

# kb_tunnel_findings: one line per check, "ok <text>" or "fail <text>": the
# brain answers through the tunnel; /admin redirects to Cloudflare Access;
# once on, the brain advertises the https issuer.
kb_tunnel_findings() {
  local host="$KATABRAIN_TUNNEL_HOSTNAME" probe code location path issuer
  probe="$(kb_tunnel_probe "https://$host/health")"
  if [[ "${probe%% *}" == 200 ]]; then
    echo "ok https://$host answers through the tunnel"
  else
    echo "fail https://$host/health answered ${probe%% *}; is the tunnel running (./kb status) and its public hostname routed to HTTP gbrain:$KATABRAIN_PORT?"
    return 0
  fi
  # The dashboard page and its API, as a visitor without an Access session:
  # Access redirects both to its login page for this hostname, on the
  # account's team domain.
  for path in /admin/ /admin/api/stats; do
    probe="$(kb_tunnel_probe "https://$host$path")"
    code="${probe%% *}" location="${probe#* }"
    if [[ "$code" =~ ^30[1278]$ && "$location" == https://*/cdn-cgi/access/login/"$host"* ]]; then
      echo "ok $path is behind Cloudflare Access"
    else
      echo "fail $path answers $code${location:+ ($location)} without Cloudflare Access: add an Access application for $host, path admin"
    fi
  done
  if kb_tunnel_on; then
    issuer="$("$KB_CURL_BIN" -fsS --max-time 15 "https://$host/.well-known/oauth-authorization-server" 2>/dev/null |
      sed -n 's/.*"issuer"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)" || issuer=""
    if [[ "${issuer%/}" == "https://$host" ]]; then
      echo "ok the brain's OAuth issuer is https://$host"
    else
      echo "fail the brain advertises the issuer '${issuer:-nothing}', not https://$host: ./kb up"
    fi
  fi
}

# Prints the findings; fails when one failed.
kb_tunnel_report() {
  local line failed=0
  while IFS= read -r line; do
    case "$line" in
      "ok "*) ok "${line#ok }" ;;
      "fail "*) warn "${line#fail }"; failed=1 ;;
    esac
  done < <(kb_tunnel_findings)
  return "$failed"
}

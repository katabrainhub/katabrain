# shellcheck shell=bash
#
# kb agent phone and kb agent talk: OpenClaw's Android (or iOS) app, voice
# included, as a way to reach the agent from your phone.
#
# Off by default. `kb agent phone on` binds the gateway inside the agent's
# container, publishes it on this machine's loopback, and has Tailscale Serve
# give it an HTTPS address that only devices on your tailnet reach. It never
# uses Funnel: nothing opens to the internet or your router, and the gateway's
# token and device pairing still apply. `kb agent talk` sets how Talk mode
# sounds. Both change openclaw.json as kb's own change, so neither waits for a
# review.

readonly KB_GATEWAY_CONTAINER_PORT=18789
readonly KB_PHONE_SERVE_PORT=443
readonly KB_TALK_INSTRUCTIONS="Answer in the language the user speaks, Brazilian Portuguese or English. Keep spoken answers short."

kb_phone_on() { [[ -n "${KATABRAIN_PHONE_HOST:-}" ]]; }

# The Tailscale CLI: KATABRAIN_TAILSCALE_BIN (the tests' stub), on PATH, or
# inside the macOS app.
kb_tailscale() {
  local bin="${KATABRAIN_TAILSCALE_BIN:-}"
  if [[ -z "$bin" ]]; then
    if command -v tailscale >/dev/null 2>&1; then bin=tailscale
    elif [[ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]]; then bin=/Applications/Tailscale.app/Contents/MacOS/Tailscale
    else return 127; fi
  fi
  "$bin" "$@"
}

# What Serve sends https://<host> to on this machine, if anything.
kb_phone_served() {
  kb_tailscale serve status --json 2>/dev/null |
    kb_jq -r --arg hp "$1:$KB_PHONE_SERVE_PORT" '.Web[$hp].Handlers["/"].Proxy // empty' 2>/dev/null || true
}

kb_agent_oc() { kb_compose exec -T agent katabrain-openclaw "$@"; }

# Tailscale Serve's requests reach the gateway through the published port, so
# they arrive from the agent network's own gateway address, carrying forwarded
# headers; the gateway refuses those (403) from a proxy it does not trust. It
# trusts that one address, as OpenClaw trusts 127.0.0.1 for a Serve on its own
# host: only this machine sends from there. Fails when nothing changed.
kb_phone_trust_proxy() {
  local ip current
  ip="$("$KB_DOCKER" inspect -f '{{range .NetworkSettings.Networks}}{{.Gateway}} {{end}}' "$(kb_agent_container)" 2>/dev/null |
    awk '{print $1}')"
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "could not read the agent's Docker network gateway"
  current="$(kb_agent_oc config get gateway.trustedProxies --json 2>/dev/null || true)"
  current="${current//[[:space:]]/}"
  [[ "$current" != "[\"$ip\"]" ]] || return 1
  kb_agent_oc config set gateway.trustedProxies "[\"$ip\"]" --strict-json >/dev/null ||
    die "OpenClaw did not take gateway.trustedProxies"
}

kb_agent_phone() {
  local sub="${1:-status}"
  shift || true
  [[ $# -eq 0 ]] || die "usage: ./kb agent phone [status | on | pair | off]"
  kb_brain_prepare
  kb_agent_enabled || die "this brain has no agent; run ./kb setup (without --brain-only) to add one"
  case "$sub" in
    status) kb_phone_status ;;
    on) kb_require_secret_store; kb_agent_require_running; kb_phone_enable ;;
    pair) kb_agent_require_running; kb_phone_pair ;;
    off) kb_require_secret_store; kb_agent_require_running; kb_phone_disable ;;
    *) die "usage: ./kb agent phone [status | on | pair | off]" ;;
  esac
}

kb_phone_enable() {
  local state="" dns="" certs=0 port proxy
  IFS=$'\t' read -r state dns certs < <(kb_tailscale status --json 2>/dev/null |
    kb_jq -r '[.BackendState // "", ((.Self.DNSName // "") | rtrimstr(".")), ((.CertDomains // []) | length)] | @tsv' 2>/dev/null) ||
    die "Tailscale is not installed or not running on this machine: install it, sign in, then rerun"
  [[ "$state" == Running && -n "$dns" ]] || die "Tailscale is not signed in here (state: ${state:-unknown}); sign in, then rerun"
  (( certs > 0 )) ||
    die "your tailnet has HTTPS certificates off, and the app connects only over https: in Tailscale's admin console, DNS → HTTPS Certificates → Enable, then rerun"
  port="${KATABRAIN_PHONE_PORT:-}"
  [[ -n "$port" ]] || port="$(kb_free_port "$KB_GATEWAY_CONTAINER_PORT")" ||
    die "no free port near $KB_GATEWAY_CONTAINER_PORT on this machine"
  proxy="$(kb_phone_served "$dns")"
  [[ -z "$proxy" || "$proxy" == "http://127.0.0.1:$port" ]] ||
    die "Tailscale already serves $proxy at https://$dns; free it first (tailscale serve status)"

  step "Publishing the agent's gateway to this machine only"
  KATABRAIN_PHONE_HOST="$dns" KATABRAIN_PHONE_PORT="$port"
  kb_write_settings
  # Bound inside the container (it listens on the container's loopback by
  # default), so Docker's port on 127.0.0.1 reaches it.
  kb_agent_oc config set gateway.bind '"lan"' --strict-json >/dev/null || die "OpenClaw did not take gateway.bind"
  kb_compose_secrets up --detach --wait --wait-timeout 600 --no-deps agent >/dev/null 2>&1 ||
    die "the agent did not come back; ./kb compose logs agent"
  kb_phone_trust_proxy || true
  kb_agent_settle
  ok "the gateway listens on 127.0.0.1:$port of this machine"

  step "Giving it an address on your tailnet"
  kb_tailscale serve --bg --https="$KB_PHONE_SERVE_PORT" "http://127.0.0.1:$port" >/dev/null 2>&1 ||
    die "tailscale serve failed; run: tailscale serve --bg --https=$KB_PHONE_SERVE_PORT http://127.0.0.1:$port"
  ok "https://$dns reaches the gateway from your tailnet only (Tailscale Serve, not Funnel)"
  say "  On the phone: Tailscale signed in to the same account, and OpenClaw's app"
  say "  (Google Play: OpenClaw, ai.openclaw.app). Then pair it from here."
  next "./kb agent phone pair"
}

kb_phone_pair() {
  kb_phone_on || die "phone access is off; run: ./kb agent phone on"
  step "Pairing a phone"
  say "  In the app: Scan QR or setup code. The code below is single-use and short-lived; show it to nobody."
  kb_exec_in agent -- katabrain-openclaw qr --url "wss://$KATABRAIN_PHONE_HOST" ||
    die "OpenClaw could not make a setup code; ./kb openclaw qr --help"
  say ""
  say "  When the app asks for approval, approve its request here:"
  say "    ./kb openclaw devices list"
  say "    ./kb openclaw devices approve <requestId>"
  say "  Grant the app the microphone (and notifications); its other permissions let the agent read your phone."
  next "./kb agent talk realtime   (or: ./kb agent talk local)"
}

kb_phone_disable() {
  if kb_phone_on; then
    step "Taking the gateway off your tailnet"
    [[ -z "$(kb_phone_served "$KATABRAIN_PHONE_HOST")" ]] ||
      kb_tailscale serve --https="$KB_PHONE_SERVE_PORT" off >/dev/null 2>&1 ||
      warn "tailscale serve could not stop; run: tailscale serve --https=$KB_PHONE_SERVE_PORT off"
    ok "https://$KATABRAIN_PHONE_HOST no longer reaches it"
  fi
  step "Closing the gateway to this machine"
  KATABRAIN_PHONE_HOST="" KATABRAIN_PHONE_PORT=""
  kb_write_settings
  kb_agent_oc config set gateway.bind '"loopback"' --strict-json >/dev/null || die "OpenClaw did not take gateway.bind"
  kb_agent_oc config unset gateway.trustedProxies >/dev/null 2>&1 || true
  kb_compose_secrets up --detach --wait --wait-timeout 600 --no-deps agent >/dev/null 2>&1 ||
    die "the agent did not come back; ./kb compose logs agent"
  kb_agent_settle
  ok "the gateway listens inside its container only, as before"
  say "  Paired phones keep their pairing; remove one with ./kb openclaw devices list, then ./kb openclaw devices remove <id>."
}

kb_phone_status() {
  if ! kb_phone_on; then
    say "Phone access is off. ./kb agent phone on serves the gateway to your tailnet."
    return 0
  fi
  say "Phone access is on: https://$KATABRAIN_PHONE_HOST -> 127.0.0.1:$KATABRAIN_PHONE_PORT -> the gateway"
  local proxy
  proxy="$(kb_phone_served "$KATABRAIN_PHONE_HOST")"
  if [[ "$proxy" == "http://127.0.0.1:$KATABRAIN_PHONE_PORT" ]]; then
    ok "Tailscale Serve sends https://$KATABRAIN_PHONE_HOST there"
  else
    warn "Tailscale Serve does not send https://$KATABRAIN_PHONE_HOST to it (${proxy:-nothing}); rerun ./kb agent phone on"
  fi
  next "./kb agent phone pair  for another phone; ./kb agent talk  for Talk mode"
}

# kb agent talk [status | realtime | local] [--lang pt-BR | en-US | auto]
#   realtime  OpenAI's realtime voice (gpt-live-1) through the gateway, which
#             consults the agent for anything beyond conversation;
#   local     the phone's own speech recognition, the agent's reply as text,
#             then speech.
# kb owns the mode, the transport, the provider and the brain; the model, the
# voice and the instructions are set only while unset, so the owner's own
# choices stay.
kb_agent_talk() {
  local sub="${1:-status}" lang=""
  shift || true
  while (( $# )); do
    case "$1" in
      --lang) [[ $# -ge 2 ]] || die "usage: ./kb agent talk [status | realtime | local] [--lang pt-BR|en-US|auto]"; lang="$2"; shift 2 ;;
      *) die "usage: ./kb agent talk [status | realtime | local] [--lang pt-BR|en-US|auto]" ;;
    esac
  done
  [[ -z "$lang" || "$lang" == auto || "$lang" =~ ^[a-z]{2,3}(-[A-Z]{2})?$ ]] ||
    die "--lang takes a locale such as pt-BR or en-US, or auto (the phone's language)"
  kb_brain_prepare
  kb_agent_enabled || die "this brain has no agent; run ./kb setup (without --brain-only) to add one"
  kb_agent_require_running
  case "$sub" in
    status) [[ -z "$lang" ]] || die "usage: ./kb agent talk status"; kb_talk_status ;;
    realtime|local) kb_talk_set "$sub" "$lang" ;;
    *) die "usage: ./kb agent talk [status | realtime | local] [--lang pt-BR|en-US|auto]" ;;
  esac
}

kb_talk_set() {
  local mode=stt-tts key value
  [[ "$1" == realtime ]] && mode=realtime
  step "Talk mode: $1"
  for key in provider transport brain mode; do
    case "$key" in
      provider) value='"openai"' ;;
      transport) value='"gateway-relay"' ;;  # the only one OpenClaw's Android app uses
      brain) value='"agent-consult"' ;;
      mode) value="\"$mode\"" ;;
    esac
    kb_agent_oc config set "talk.realtime.$key" "$value" --strict-json >/dev/null || die "OpenClaw did not take talk.realtime.$key"
  done
  kb_agent_oc config get talk.realtime.providers.openai.model >/dev/null 2>&1 ||
    kb_agent_oc config set talk.realtime.providers.openai.model '"gpt-live-1"' --strict-json >/dev/null
  kb_agent_oc config get talk.realtime.providers.openai.speakerVoice >/dev/null 2>&1 ||
    kb_agent_oc config set talk.realtime.providers.openai.speakerVoice '"marin"' --strict-json >/dev/null
  kb_agent_oc config get talk.realtime.instructions >/dev/null 2>&1 ||
    kb_agent_oc config set talk.realtime.instructions "\"$KB_TALK_INSTRUCTIONS\"" --strict-json >/dev/null
  case "$2" in
    "") ;;
    auto) kb_agent_oc config unset talk.speechLocale >/dev/null 2>&1 || true ;;
    *) kb_agent_oc config set talk.speechLocale "\"$2\"" --strict-json >/dev/null || die "OpenClaw did not take talk.speechLocale" ;;
  esac
  kb_agent_settle
  if [[ "$1" == realtime ]]; then
    ok "Talk is a conversation with OpenAI's realtime voice, which asks the agent when it needs to"
    say "  The OpenAI key among the agent's provider keys must allow the Realtime API and gpt-live-1;"
    say "  realtime audio is billed per minute, well above text."
  else
    ok "Talk listens with the phone's speech recognition, sends the text to the agent, and speaks its reply"
    say "  Recognition stays on the phone when its language is downloaded for offline use."
  fi
  say "  The app picks this up the next time you start Talk (Chat, empty draft, the Talk button)."
}

kb_talk_status() {
  local mode lang
  mode="$(kb_agent_oc config get talk.realtime.mode 2>/dev/null || true)"
  lang="$(kb_agent_oc config get talk.speechLocale 2>/dev/null || true)"
  mode="${mode//\"/}" lang="${lang//\"/}"
  case "$mode" in
    realtime) say "Talk: realtime (OpenAI's realtime voice, consulting the agent)" ;;
    stt-tts) say "Talk: local (the phone's speech recognition, the agent, then speech)" ;;
    *) say "Talk: not set by kb (OpenClaw's default)" ;;
  esac
  [[ -n "$lang" ]] || lang="the phone's own"
  say "Speech language: $lang"
  next "./kb agent talk realtime | local [--lang pt-BR|en-US|auto]"
}

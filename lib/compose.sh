# shellcheck shell=bash
#
# Docker and Compose: finding them, running Compose with this instance's pins,
# settings and (only when a container is created) secrets, and refusing to
# touch a Compose project this repository did not create.

# Docker Desktop does not always put its CLI on PATH. Its directory also holds
# the credential helper that pulls need, so it joins PATH, at the end, where it
# cannot shadow any other program.
kb_find_docker() {
  local candidate
  for candidate in "${KATABRAIN_DOCKER_BIN:-}" "$(command -v docker 2>/dev/null || true)" \
      /usr/local/bin/docker /opt/homebrew/bin/docker \
      /Applications/Docker.app/Contents/Resources/bin/docker; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      KB_DOCKER="$candidate"
      PATH="$PATH:$(dirname "$candidate")"
      export PATH
      return 0
    fi
  done
  return 1
}

kb_require_docker() {
  kb_find_docker ||
    die "Docker is not installed. Install Docker Desktop (macOS) or Docker Engine with the Compose plugin (Linux: https://docs.docker.com/engine/install/), start it, and rerun."
  local info
  if ! info="$("$KB_DOCKER" info 2>&1 >/dev/null)"; then
    if [[ "$info" == *"permission denied"* ]]; then
      die "you cannot use Docker yet: add yourself to the docker group (sudo usermod -aG docker \$USER), log in again, and rerun."
    fi
    die "Docker is installed but not running. Start Docker Desktop (or: sudo systemctl start docker) and rerun."
  fi
  local version
  version="$("$KB_DOCKER" compose version --short 2>/dev/null || true)"
  version="${version#v}"
  [[ -n "$version" ]] || die "Docker Compose is missing; update Docker Desktop."
  # Secrets read from the environment arrived in Compose 2.23.1; 2.24 is the
  # first release where they are reliable.
  local major="${version%%.*}" minor="${version#*.}"
  minor="${minor%%.*}"
  if (( major < 2 || (major == 2 && minor < 24) )); then
    die "Docker Compose $version is too old (2.24 or later is needed); update Docker Desktop."
  fi
}

# The variables compose.yaml interpolates. Exported in a subshell only.
# Remote access is on once kb tunnel setup has proven /admin is behind
# Cloudflare Access; from then on the brain's URL, and so its OAuth issuer, is
# https://<hostname>. Otherwise it is http://localhost:<port>.
kb_tunnel_on() { [[ -n "${KATABRAIN_TUNNEL_HOSTNAME:-}" && "${KATABRAIN_TUNNEL_VERIFIED:-}" == yes ]]; }
kb_brain_url() {
  if kb_tunnel_on; then printf 'https://%s' "$KATABRAIN_TUNNEL_HOSTNAME"
  else printf 'http://localhost:%s' "${KATABRAIN_PORT:-}"; fi
}

kb_compose_env() {
  export COMPOSE_PROJECT_NAME="$KB_INSTANCE"
  export KATABRAIN_CONFIG_DIR="$KB_CONFIG_DIR"
  local profiles=""
  if [[ "${KATABRAIN_AGENT:-}" == yes ]]; then profiles+=",agent"; fi
  # KB_WITH_TUNNEL: the tunnel while kb tunnel setup checks it, and to remove it.
  if kb_tunnel_on || [[ -n "${KB_WITH_TUNNEL:-}" ]]; then profiles+=",tunnel"; fi
  if [[ -n "$profiles" ]]; then export COMPOSE_PROFILES="${profiles#,}"; fi
  KATABRAIN_BRAIN_URL="$(kb_brain_url)"
  # Inside the agent a localhost brain is reached through its relay; an https
  # one directly.
  if kb_tunnel_on; then KATABRAIN_BRAIN_RELAY_TARGET=""; else KATABRAIN_BRAIN_RELAY_TARGET="gbrain:${KATABRAIN_PORT:-}"; fi
  export KATABRAIN_BRAIN_URL KATABRAIN_BRAIN_RELAY_TARGET
  KATABRAIN_AGENT_TOOLS_DIR="$(kb_agent_tools_dir)"
  export KATABRAIN_AGENT_TOOLS_DIR
  local key
  for key in "${KB_PIN_KEYS[@]}" "${KB_SETTING_KEYS[@]}"; do
    export "${key?}"
  done
}

# The folder of programs you write for the agent (./kb agent tools).
kb_agent_tools_dir() { printf '%s' "${KATABRAIN_AGENT_TOOLS_DIR:-$KB_CONFIG_DIR/agent-tools}"; }

# kb_compose <args>: no secrets. Enough for ps, logs, exec, stop and down.
kb_compose() {
  (
    kb_compose_env
    exec "$KB_DOCKER" compose --project-directory "$KB_ROOT" -f "$KB_ROOT/compose.yaml" "$@"
  )
}

# kb_compose_secrets <args>: for up, run and start, which create or start
# containers and so need every secret. The values exist only in this subshell
# and the Compose process it becomes.
kb_compose_secrets() {
  (
    kb_require_secret_store
    kb_export_compose_secrets
    kb_compose_env
    exec "$KB_DOCKER" compose --project-directory "$KB_ROOT" -f "$KB_ROOT/compose.yaml" "$@"
  )
}

# Every container and volume this repository creates carries io.katabrain.kb.
# A project of the same name without it is someone else's deployment (an older
# KataBrain, say): Compose would adopt its volumes, so refuse instead. Only
# containers Compose created count (they carry com.docker.compose.oneoff): a
# thin client run from the Compose-built brain image inherits the project's
# labels from the image, and Claude Desktop keeps one running.
kb_guard_foreign_project() {
  local foreign
  foreign="$(
    {
      "$KB_DOCKER" ps -a --filter "label=com.docker.compose.project=$KB_INSTANCE" \
        --format '{{.Names}}|{{.Label "io.katabrain.kb"}}|{{.Label "com.docker.compose.oneoff"}}'
      "$KB_DOCKER" volume ls --filter "label=com.docker.compose.project=$KB_INSTANCE" \
        --format '{{.Name}}|{{.Label "io.katabrain.kb"}}|volume'
    } | awk -F'|' '$2 != "1" && $3 != "" { print $1 }'
  )"
  if [[ -n "$foreign" ]]; then
    die "$(printf 'another deployment already uses the name "%s":\n%s\nRun this one beside it with a different name, e.g. KATABRAIN_INSTANCE=kb2 ./kb setup --brain-only' \
      "$KB_INSTANCE" "$(printf '%s\n' "$foreign" | sed 's/^/  /')")"
  fi
}

kb_brain_container() {
  printf '%s-gbrain-1' "$KB_INSTANCE"
}

kb_agent_container() {
  printf '%s-agent-1' "$KB_INSTANCE"
}

kb_brain_running() {
  [[ "$("$KB_DOCKER" inspect -f '{{.State.Running}}' "$(kb_brain_container)" 2>/dev/null)" == true ]]
}

kb_brain_health() {
  "$KB_DOCKER" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' \
    "$(kb_brain_container)" 2>/dev/null || printf 'missing'
}

# kb_brain <gbrain args>: runs the Gbrain CLI inside the brain as the bun user.
kb_brain() {
  kb_compose exec -T -u bun gbrain gbrain "$@"
}

# kb_exec_in <service> <docker compose exec options...> -- <command...>: runs
# a command in a running service, with a terminal when kb has one.
kb_exec_in() {
  local service="$1" opts=()
  shift
  if [[ ! -t 0 || ! -t 1 ]]; then opts+=(-T); fi
  while (( $# )) && [[ "$1" != -- ]]; do opts+=("$1"); shift; done
  shift
  kb_compose exec ${opts[@]+"${opts[@]}"} "$service" "$@"
}

# kb_wait_healthy <container> <seconds>: until Docker reports it healthy.
kb_wait_healthy() {
  local deadline=$(( SECONDS + $2 )) health
  while (( SECONDS < deadline )); do
    health="$("$KB_DOCKER" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$1" 2>/dev/null || true)"
    [[ "$health" == healthy ]] && return 0
    sleep "${KATABRAIN_HEALTH_POLL_SECONDS:-3}"
  done
  return 1
}

# Docker reports a container unhealthy from the moment it is paused (a backup
# pauses the brain and the agent to archive their volumes) until its next
# health check passes, up to a minute after it resumes, and `up --wait` gives
# up at once on a running container it sees unhealthy. An update starts right
# after its backup, so the services wait out that check first; a container
# still unhealthy after it fails through `up --wait` as before.
readonly KB_HEALTH_SETTLE_SECONDS=90
kb_settle_health() {
  local container health
  for container in "$@"; do
    health="$("$KB_DOCKER" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$container" 2>/dev/null || true)"
    [[ "$health" == unhealthy ]] || continue
    say "  waiting for $container's next health check (a backup's pause marks it unhealthy until then)"
    kb_wait_healthy "$container" "$KB_HEALTH_SETTLE_SECONDS" || true
  done
}


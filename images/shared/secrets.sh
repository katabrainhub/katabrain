# shellcheck shell=bash
#
# Sourced by the entrypoint, the gbrain wrapper and the selfcheck: turns the
# Compose secrets in /run/secrets into environment variables.
#
# Compose copies each secret into the container as a file, so it never appears
# in `docker inspect` or in a file on the host. A file becomes the variable of
# the same name, but only when the name looks like a credential (it ends in
# _KEY, _TOKEN, _PAT, _PASSWORD, _SECRET or is DATABASE_URL), so a stray file
# can never set PATH, LD_PRELOAD or anything else that changes what runs.
#
# Everything that runs in this container sources it, `docker compose exec` and
# `docker compose run` included: those start from the image environment, not
# from the entrypoint's.

katabrain_load_secrets() {
  local dir="${KATABRAIN_SECRETS_DIR:-/run/secrets}"
  local file name value
  [[ -d "$dir" ]] || return 0
  for file in "$dir"/*; do
    [[ -f "$file" && -r "$file" ]] || continue
    name="${file##*/}"
    [[ "$name" =~ ^[A-Z][A-Z0-9_]*(_KEY|_TOKEN|_PAT|_PASSWORD|_SECRET)$ ||
       "$name" == DATABASE_URL ]] || continue
    value="$(<"$file")"
    if [[ -n "${!name:-}" && "${!name}" != "$value" ]]; then
      printf '[katabrain-secrets] ERROR: %s is set both in the environment and as a secret, with different values\n' "$name" >&2
      return 64
    fi
    export "$name=$value"
  done
  # Gbrain prefers GBRAIN_DATABASE_URL to the URL `gbrain init` stored in its
  # config file, so the secret stays the single source even after a rotation.
  if [[ -n "${DATABASE_URL:-}" ]]; then
    export GBRAIN_DATABASE_URL="$DATABASE_URL"
  fi
}

# The agent's own provider and tool keys (./kb agent keys: an OpenAI key for
# voice and memory search, a search API key, ...) arrive together in one
# secret, /run/secrets/agent-keys, a NAME=value line each. Its name is not a
# credential's, so katabrain_load_secrets leaves it alone; this exports each
# line whose name looks like a credential and is not already set. A line is
# data, never run as shell.
katabrain_load_agent_keys() {
  local file="${KATABRAIN_SECRETS_DIR:-/run/secrets}/agent-keys"
  local line name
  [[ -f "$file" && -r "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" == *=* ]] || continue
    name="${line%%=*}"
    [[ "$name" =~ ^[A-Z][A-Z0-9_]*(_KEY|_TOKEN|_SECRET|_PASSWORD)$ && -z "${!name+set}" ]] || continue
    export "$name=${line#*=}"
  done < "$file"
}

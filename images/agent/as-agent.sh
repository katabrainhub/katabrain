# shellcheck shell=bash
#
# katabrain_as_agent <script> [args...]: kb's programs in the agent run as the
# agent user. Started as root (a `docker compose exec`, kb's or the owner's),
# one re-runs itself as that user, so nothing it writes in /data ends up owned
# by root and every program the agent can run stays one it cannot change. The
# entrypoint is the one program that keeps root, for its first steps only
# (docs/adr/0001-agent-privileges.md).
#
#   source /usr/local/lib/katabrain/as-agent.sh
#   katabrain_as_agent "$0" "$@"

readonly KATABRAIN_AGENT_USER="${KATABRAIN_AGENT_USER:-agent}"

katabrain_as_agent() {
  [[ "$EUID" -eq 0 ]] || return 0
  # Outside the agent image (a test, another container) there is no such user.
  id -u "$KATABRAIN_AGENT_USER" >/dev/null 2>&1 || return 0
  export HOME="${KATABRAIN_AGENT_HOME:-/home/$KATABRAIN_AGENT_USER}"
  exec setpriv --reuid="$KATABRAIN_AGENT_USER" --regid="$KATABRAIN_AGENT_USER" --init-groups --inh-caps=-all -- "$@"
}

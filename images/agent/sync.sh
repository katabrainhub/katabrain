#!/usr/bin/env bash
#
# katabrain-agent-sync: commits the agent's repository (/data/.openclaw: its
# workspace, skills and openclaw.json) and pushes it to its GitHub repository.
# Cron runs it hourly (the entrypoint installs the entry); kb runs it after its
# own changes.
#
#   katabrain-agent-sync [--message <text>]   pull, commit what changed, push
#   katabrain-agent-sync --init               only create the local repository
#
# The repository is KATABRAIN_AGENT_REPO (owner/name). The token is the Compose
# secret /run/secrets/workspace-github-token, read by git through a private
# askpass helper; it is never in the gateway's environment or on a command line.
#
# A fresh agent whose repository already has history (an earlier agent's)
# builds on it: its first commit replaces that tree with its own, and the
# earlier commits stay in the history.
#
# Exit status: 0 done (or nothing to commit), 1 a git step failed, 64 not set up.

set -Eeuo pipefail

# Started as root (a docker compose exec), this runs as the agent user instead.
if [[ -r /usr/local/lib/katabrain/as-agent.sh ]]; then
  # shellcheck source=as-agent.sh
  source /usr/local/lib/katabrain/as-agent.sh
  katabrain_as_agent "$0" "$@"
fi

readonly REPO="${KATABRAIN_AGENT_REPO_DIR:-/data/.openclaw}"
readonly TOKEN_FILE="${KATABRAIN_WORKSPACE_TOKEN_FILE:-/run/secrets/workspace-github-token}"
readonly BRANCH=main
# The committer of every sync commit. The self-check counts commits by this
# author that touch governing files: it names the container, not the editor.
readonly AUTHOR_NAME="KataBrain Agent"
readonly AUTHOR_EMAIL="agent@katabrain.invalid"

log() { printf '[agent-sync] %s\n' "$*"; }
fail() { printf '[agent-sync] ERROR: %s\n' "$1" >&2; exit "${2:-1}"; }

message="Auto-commit hourly sync $(date -u +%Y-%m-%dT%H:%M:%SZ)"
init_only=0
while (( $# )); do
  case "$1" in
    --init) init_only=1 ;;
    --message|-m) [[ -n "${2:-}" ]] || fail "--message needs a text" 64; message="$2"; shift ;;
    *) fail "usage: katabrain-agent-sync [--init | --message <text>]" 64 ;;
  esac
  shift
done

[[ -d "$REPO" ]] || fail "no $REPO; the agent is not onboarded yet" 64

# --- The local repository ------------------------------------------------------
#
# Only what rebuilds the agent is committed: the workspace (instructions,
# memory notes, skills), skills installed for the agent, openclaw.json. State
# databases, credentials, sessions, logs and media stay on this volume (and in
# kb's backups). kb agent finish adds the rule for generated files.

if [[ ! -d "$REPO/.git" ]]; then
  git init --quiet --initial-branch="$BRANCH" "$REPO"
  if [[ ! -f "$REPO/.gitignore" ]]; then
    cat > "$REPO/.gitignore" <<'EOF'
# Ignore everything by default.
*

# What rebuilds the agent.
!.gitignore
!openclaw.json
!workspace/
!workspace/**
workspace/.openclaw/
workspace/.openclaw/**
!skills/
!skills/**

# Inbound media (voice notes, photos, files sent to the agent) stays on this machine.
workspace/media/inbound/
EOF
  fi
  log "created the repository in $REPO"
fi
git -C "$REPO" config user.name "$AUTHOR_NAME"
git -C "$REPO" config user.email "$AUTHOR_EMAIL"
if [[ -n "${KATABRAIN_AGENT_REPO:-}" ]]; then
  [[ "$KATABRAIN_AGENT_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] ||
    fail "KATABRAIN_AGENT_REPO is not owner/name" 64
  # KATABRAIN_AGENT_REMOTE_URL: another remote, for tests (a local bare one).
  url="${KATABRAIN_AGENT_REMOTE_URL:-https://github.com/$KATABRAIN_AGENT_REPO.git}"
  if git -C "$REPO" remote get-url origin >/dev/null 2>&1; then
    git -C "$REPO" remote set-url origin "$url"
  else
    git -C "$REPO" remote add origin "$url"
  fi
fi
(( init_only )) && exit 0

[[ -n "${KATABRAIN_AGENT_REPO:-}" ]] || fail "KATABRAIN_AGENT_REPO is not set" 64
[[ -r "$TOKEN_FILE" ]] || fail "no workspace token at $TOKEN_FILE" 64

# One sync at a time: cron's and kb's can meet.
exec 9>"$REPO/.git/katabrain-sync.lock"
flock -w 120 9 || fail "another sync held the lock for two minutes"

askpass="$(mktemp)"
trap 'rm -f "$askpass"' EXIT
chmod 0700 "$askpass"
cat > "$askpass" <<EOF
#!/bin/sh
case "\$1" in
  *Username*) echo x-access-token ;;
  *Password*) cat '$TOKEN_FILE' ;;
  *) echo ;;
esac
EOF
remote_git() { GIT_TERMINAL_PROMPT=0 GIT_ASKPASS="$askpass" git -C "$REPO" "$@"; }

# --- Pull ---------------------------------------------------------------------------

# ls-remote --exit-code: 0 the branch is there, 2 the repository has no such
# branch (an empty one); anything else is a repository the token cannot
# reach, which must fail loudly rather than pass for an empty one.
remote_rc=0
remote_err="$(remote_git ls-remote --exit-code --heads origin "$BRANCH" 2>&1 >/dev/null)" || remote_rc=$?
if (( remote_rc != 0 && remote_rc != 2 )); then
  fail "cannot reach $KATABRAIN_AGENT_REPO: $(tail -n 1 <<<"$remote_err"). A revoked or expired workspace token? ./kb secrets rotate agent-github-pat, then ./kb up"
fi
if (( remote_rc == 0 )); then
  if git -C "$REPO" rev-parse --verify --quiet HEAD >/dev/null; then
    remote_git pull --quiet --rebase --autostash origin "$BRANCH" || fail "could not pull origin/$BRANCH"
  else
    # A first commit on a repository with history: start from its head.
    remote_git fetch --quiet origin "$BRANCH" || fail "could not fetch origin/$BRANCH"
    git -C "$REPO" reset --quiet --soft FETCH_HEAD
    git -C "$REPO" branch --quiet --set-upstream-to="origin/$BRANCH" 2>/dev/null || true
    log "building on the history already in $KATABRAIN_AGENT_REPO"
  fi
else
  # An empty repository answers ls-remote with no heads; anything else is a
  # problem the push below reports precisely.
  log "origin has no $BRANCH yet"
fi

# --- Commit and push ------------------------------------------------------------------

git -C "$REPO" add -A
if git -C "$REPO" diff --cached --quiet; then
  log "no changes to commit"
  exit 0
fi
git -C "$REPO" commit --quiet -m "$message" || fail "could not commit"
remote_git push --quiet --set-upstream origin "$BRANCH" || fail "could not push to $KATABRAIN_AGENT_REPO"
# FETCH_HEAD's age is how the self-check knows the sync works; the very first
# push, into an empty repository, pulled nothing.
remote_git fetch --quiet origin "$BRANCH" || true
log "synced $(git -C "$REPO" rev-parse --short HEAD) to $KATABRAIN_AGENT_REPO"

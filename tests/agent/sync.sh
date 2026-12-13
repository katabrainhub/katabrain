#!/usr/bin/env bash
#
# Tests for images/agent/sync.sh (katabrain-agent-sync), against local bare
# repositories: --init creates the repository with its ignore rules; the first
# sync pushes into an empty repository, or builds on one that already has an
# earlier agent's history (keeping it, replacing its tree); a sync with nothing
# new commits nothing; every commit is the container's; FETCH_HEAD is written,
# which is how the self-check knows the sync works; no token, no sync.
#
# Needs git and flock (util-linux), as the agent image has. On a Mac:
#   docker run --rm -u 1001 -e HOME=/tmp -v "$PWD:/src" -w /src --entrypoint bash katabrain/agent:dev tests/agent/sync.sh

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

command -v flock >/dev/null || die "no flock here (util-linux); run this in the agent image, see the header"
export GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global init.defaultBranch main

printf 'ghp_TESTONLY' > "$work/token"
sync() {
  KATABRAIN_AGENT_REPO_DIR="$work/state" KATABRAIN_WORKSPACE_TOKEN_FILE="$work/token" \
    KATABRAIN_AGENT_REPO=owner/agent-workspace KATABRAIN_AGENT_REMOTE_URL="file://$1" \
    bash "$root/images/agent/sync.sh" "${@:2}"
}

# An agent's state directory, as OpenClaw leaves it.
new_state() {
  rm -rf "$work/state"
  mkdir -p "$work/state/workspace/memory" "$work/state/state" "$work/state/agents/main/agent" "$work/state/skills/x"
  echo '{"gateway":{}}' > "$work/state/openclaw.json"
  echo "# agents" > "$work/state/workspace/AGENTS.md"
  echo "note" > "$work/state/workspace/memory/2026-12-07.md"
  echo "skill" > "$work/state/skills/x/SKILL.md"
  echo "db" > "$work/state/state/openclaw.sqlite"
  echo "db" > "$work/state/agents/main/agent/openclaw-agent.sqlite"
  mkdir -p "$work/state/workspace/media/inbound" && echo "voice" > "$work/state/workspace/media/inbound/note.ogg"
}

# --- --init -------------------------------------------------------------------------
new_state
git init -q --bare "$work/empty.git"
sync "$work/empty.git" --init >/dev/null
[[ -d "$work/state/.git" && -f "$work/state/.gitignore" ]] || die "--init made no repository"
[[ "$(git -C "$work/state" remote get-url origin)" == "file://$work/empty.git" ]] || die "--init set no remote"
staged="$(git -C "$work/state" add -A --dry-run | sed -E "s/^add '(.*)'$/\1/" | sort | tr '\n' ' ')"
[[ "$staged" == ".gitignore openclaw.json skills/x/SKILL.md workspace/AGENTS.md workspace/memory/2026-12-07.md " ]] ||
  die "the ignore rules let through, or kept out, the wrong files: $staged"
[[ -z "$(git -C "$work/state" rev-parse --verify --quiet HEAD)" ]] || die "--init committed"
ok "--init creates the repository: the workspace, skills and openclaw.json, nothing else"

# --- An empty repository ------------------------------------------------------------
out="$(sync "$work/empty.git" --message "first")"
grep -q 'synced' <<<"$out" || die "the first sync did not push: $out"
[[ "$(git --git-dir="$work/empty.git" log --format='%an|%s' main)" == "KataBrain Agent|first" ]] ||
  die "the first push is not one commit by KataBrain Agent: $(git --git-dir="$work/empty.git" log --format='%an|%s' main)"
[[ -f "$work/state/.git/FETCH_HEAD" ]] || die "no FETCH_HEAD after the first push"
ok "the first sync pushes into an empty repository, and leaves FETCH_HEAD"

out="$(sync "$work/empty.git")"
grep -q 'no changes' <<<"$out" || die "a sync with nothing new did something: $out"
echo "more" >> "$work/state/workspace/AGENTS.md"
sync "$work/empty.git" --message "second" >/dev/null
[[ "$(git --git-dir="$work/empty.git" log --format='%s' main | head -1)" == second ]] || die "a change was not pushed"
ok "nothing new commits nothing; a change is committed and pushed"

# --- A repository with an earlier agent's history ------------------------------------
git init -q --bare "$work/old.git"
git clone -q "file://$work/old.git" "$work/old" 2>/dev/null
mkdir -p "$work/old/workspace" && echo old > "$work/old/workspace/OLD.md"
git -C "$work/old" add -A && git -C "$work/old" -c user.name="AlphaClaw Agent" -c user.email=a@example.invalid commit -q -m "old"
git -C "$work/old" push -q origin main
new_state
out="$(sync "$work/old.git" --message "fresh")"
grep -q 'building on the history' <<<"$out" || die "the history already there was not used: $out"
[[ "$(git --git-dir="$work/old.git" log --format='%s' main | tr '\n' ' ')" == "fresh old " ]] ||
  die "the earlier history was not kept under the new commit: $(git --git-dir="$work/old.git" log --oneline main)"
if git --git-dir="$work/old.git" ls-tree -r --name-only main | grep -q OLD.md; then
  die "the earlier agent's files survived into the fresh agent's tree"
fi
ok "a fresh agent builds on an earlier agent's history and replaces its tree"

# --- A repository the token cannot reach ----------------------------------------------
rc=0
out="$(sync "$work/missing.git" 2>&1)" || rc=$?
(( rc == 1 )) || die "an unreachable repository did not fail the sync (exit $rc): $out"
grep -q 'cannot reach owner/agent-workspace' <<<"$out" || die "the failure does not say the repository cannot be reached: $out"
if grep -q 'has no main yet' <<<"$out"; then die "an unreachable repository passed for an empty one: $out"; fi
ok "a repository the token cannot reach fails the sync, and says so"

# --- No token -----------------------------------------------------------------------
rc=0
KATABRAIN_AGENT_REPO_DIR="$work/state" KATABRAIN_WORKSPACE_TOKEN_FILE="$work/no-token" \
  KATABRAIN_AGENT_REPO=owner/agent-workspace bash "$root/images/agent/sync.sh" >/dev/null 2>&1 || rc=$?
(( rc == 64 )) || die "a sync without its token did not stop with 64 (got $rc)"
ok "no token, no sync"

echo "all agent sync checks passed"

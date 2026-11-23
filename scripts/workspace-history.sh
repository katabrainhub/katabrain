#!/usr/bin/env bash
#
# Lists every version kb has shipped of each OpenClaw workspace file
# (images/shared/openclaw-workspace), as both the agent and the client layer
# render it. finish and katabrain-openclaw-setup read the list to tell a file
# kb installed and nobody edited, which they update to the new release's copy,
# from one its owner changed, which they keep.
#
# Run it after changing a workspace file, and commit the result:
#
#   scripts/workspace-history.sh > images/shared/openclaw-workspace.history
#
# CI checks that the current versions are listed.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
readonly dir=images/shared/openclaw-workspace
# The thin client's path in the agent image and in the client layer.
readonly renders=(/opt/gbrain/bin/gbrain /opt/katabrain/bin/gbrain)

sha() { if command -v sha256sum >/dev/null; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi; }

# list <rel>, the content on stdin: one line per rendering.
list() {
  local content bin
  content="$(cat; printf x)"
  content="${content%x}"
  for bin in "${renders[@]}"; do
    printf '%s  %s\n' "$(printf '%s' "$content" | sed "s#{{GBRAIN}}#$bin#g" | sha)" "$1"
  done
}

{
  git log --format=%H -- "$dir" | while IFS= read -r commit; do
    git ls-tree -r --name-only "$commit" -- "$dir" | while IFS= read -r path; do
      git show "$commit:$path" | list "${path#"$dir"/}"
    done
  done
  find "$dir" -type f | sort | while IFS= read -r path; do
    list "${path#"$dir"/}" < "$path"
  done
} | sort -u -k2,2 -k1,1

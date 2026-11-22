#!/usr/bin/env bash
#
# Fails if a tracked file, or a commit message or author/committer e-mail in
# the given range, matches a pattern from a private denylist of personal
# identifiers: real names, e-mail addresses, chat IDs, hostnames of a real
# deployment. GitHub's noreply addresses are always accepted: they are what a
# contributor uses to keep a personal address out of history.
#
# The patterns are themselves personal, so they are never committed. CI passes
# them in the KATABRAIN_DENYLIST secret; locally they live in
# ~/.config/katabrain/denylist (one extended regex per line, # for comments).
# Output names files and line numbers only, never the matched text, because CI
# logs of a public repository are public.
#
# Usage: scripts/check-denylist.sh [<commit-range>]

set -Eeuo pipefail

patterns="${KATABRAIN_DENYLIST:-}"
pattern_file="${KATABRAIN_DENYLIST_FILE:-$HOME/.config/katabrain/denylist}"
if [[ -z "$patterns" && -r "$pattern_file" ]]; then
  patterns="$(<"$pattern_file")"
fi

list="$(mktemp)"
trap 'rm -f "$list"' EXIT
grep -Ev '^[[:space:]]*(#|$)' <<<"$patterns" > "$list" || true

if [[ ! -s "$list" ]]; then
  if [[ "${KATABRAIN_DENYLIST_REQUIRED:-false}" == "true" ]]; then
    echo "denylist: no patterns configured, and this run requires them" >&2
    exit 1
  fi
  echo "denylist: no patterns configured; skipped"
  exit 0
fi

found=0
if hits="$(git grep -n -I -i -E -f "$list" -- . | cut -d: -f1,2)" && [[ -n "$hits" ]]; then
  echo "denylist: personal data in tracked files at:" >&2
  printf '  %s\n' "${hits//$'\n'/$'\n'  }" >&2
  found=1
fi

if [[ -n "${1:-}" ]]; then
  while read -r sha; do
    if git log -1 --format='%B' "$sha" | grep -q -i -E -f "$list"; then
      echo "denylist: personal data in the message of commit $sha" >&2
      found=1
    fi
    if git log -1 --format='%ae%n%ce' "$sha" |
        grep -v -i -E '@users\.noreply\.github\.com$|^noreply@github\.com$' | grep -q -i -E -f "$list"; then
      echo "denylist: a personal e-mail address on commit $sha (use your GitHub noreply address)" >&2
      found=1
    fi
  done < <(git rev-list "$1")
fi

(( found == 0 )) || exit 1
echo "denylist: clean ($(wc -l < "$list" | tr -d ' ') patterns)"

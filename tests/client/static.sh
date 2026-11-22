#!/usr/bin/env bash
#
# Client checks that need no network: the launcher parses, and the skill points
# at the place `kb client add` installs it. The client's Gbrain release is the
# brain image's, so no version string lives here; the thin-client suite and the
# KataBrain probes run in the brain image build.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dir="$root/clients/katabrain-memory"

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

bash -n "$dir/scripts/gbrain" || die "scripts/gbrain does not parse"
if grep -Eq 'gbrain [0-9]+\.[0-9]+' "$dir/scripts/gbrain"; then
  die "scripts/gbrain carries a version string; the client's release is the brain image's"
fi
ok "the launcher parses and carries no version of its own"

head -4 "$dir/SKILL.md" | grep -qx 'name: katabrain-memory' || die "the skill must be named katabrain-memory"
grep -Fq '"$HOME/.claude/skills/katabrain-memory/scripts/gbrain"' "$dir/SKILL.md" ||
  die "SKILL.md must call the launcher where kb client add installs it"
grep -Fq '$HOME/.claude/skills' "$root/lib/client.sh" || die "kb no longer installs into ~/.claude/skills"
ok "the skill calls the launcher where kb installs it"

echo "all static client checks passed"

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

for flag in '--read-only' '--tmpfs /tmp:rw,nosuid,nodev' '--cap-drop ALL' '--security-opt no-new-privileges:true' \
    '--pids-limit' '--env GBRAIN_REMOTE_CLIENT_SECRET \'; do
  grep -qF -- "$flag" "$dir/scripts/gbrain" || die "the launcher's container lacks $flag"
done
if grep -qE -- '--env "?GBRAIN_REMOTE_CLIENT_SECRET=' "$dir/scripts/gbrain"; then
  die "the launcher puts the client secret on the docker command line"
fi
ok "the launcher's container is read-only, without capabilities, and gets its secret by name only"

head -4 "$dir/SKILL.md" | grep -qx 'name: katabrain-memory' || die "the skill must be named katabrain-memory"
grep -Fq '"{{LAUNCHER}}"' "$dir/SKILL.md" ||
  die "SKILL.md must call {{LAUNCHER}}, which kb client add replaces with each copy's own launcher"
if grep -Eq '\.(claude|agents|copilot)/skills' "$dir/SKILL.md"; then
  die "SKILL.md names one terminal's folder; it is shared by every terminal"
fi
ok "the skill is terminal-neutral and calls the launcher kb writes into each copy"

echo "all static client checks passed"

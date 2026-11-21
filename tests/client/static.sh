#!/usr/bin/env bash
#
# Client checks that need no network: script syntax, and that the client
# expects the Gbrain release versions.env pins. Client and brain move together;
# a second copy of a version string is how a client ends up tested against one
# release and shipped against another.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
dir="$root/clients/katabrain-memory"
# shellcheck source=../../versions.env
source "$root/versions.env"

ok() { printf 'ok   %s\n' "$*"; }
die() { printf 'FAIL %s\n' "$*" >&2; exit 1; }

for f in configure gbrain; do
  bash -n "$dir/scripts/$f" || die "scripts/$f does not parse"
  grep -Fq "readonly EXPECTED_VERSION=\"gbrain ${GBRAIN_VERSION}\"" "$dir/scripts/$f" ||
    die "scripts/$f does not expect gbrain ${GBRAIN_VERSION} (versions.env)"
done
ok "client scripts parse and expect gbrain ${GBRAIN_VERSION}"

echo "all static client checks passed"

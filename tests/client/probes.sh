#!/usr/bin/env bash
#
# Runs Gbrain's own thin-client suite plus the KataBrain probes against a
# pristine checkout of the pinned release. Needs git, jq, network access to
# GitHub, and Bun at BUN_VERSION.

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../../versions.env
source "$root/versions.env"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

git clone --quiet --no-checkout https://github.com/garrytan/gbrain.git "$work/gbrain"
git -C "$work/gbrain" checkout --quiet --detach "$GBRAIN_COMMIT"
[[ "$(git -C "$work/gbrain" rev-parse HEAD)" == "$GBRAIN_COMMIT" ]]
[[ "$(jq -r .version "$work/gbrain/package.json")" == "$GBRAIN_VERSION" ]]

cp "$root/clients/katabrain-memory/tests/thin-client-probe.test.ts" \
  "$work/gbrain/test/katabrain-thin-client-probe.test.ts"
cd "$work/gbrain"
bun install --frozen-lockfile
bun test --timeout 15000 \
  test/cli-dispatch-thin-client.test.ts \
  test/katabrain-thin-client-probe.test.ts

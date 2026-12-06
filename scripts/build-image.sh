#!/usr/bin/env bash
#
# Builds one of the KataBrain images with the pins from versions.env.
#
# Usage: scripts/build-image.sh <gbrain|agent|client> [tag] [extra docker build args...]

set -Eeuo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
image="${1:?usage: scripts/build-image.sh <gbrain|agent|client> [tag]}"
shift
tag="${1:-katabrain/$image:dev}"
(( $# == 0 )) || shift

# shellcheck source=../versions.env
source "$root/versions.env"

args=()
case "$image" in
  gbrain)
    args+=(--build-arg "BUN_VERSION=$BUN_VERSION" --build-arg "BUN_DIGEST=$BUN_DIGEST")
    args+=(--build-arg "GBRAIN_VERSION=$GBRAIN_VERSION" --build-arg "GBRAIN_COMMIT=$GBRAIN_COMMIT")
    args+=(--build-context "probe=$root/clients/katabrain-memory/tests")
    args+=(--build-context "shared=$root/images/shared")
    ;;
  agent)
    # The agent takes its thin client from the client layer: built first, its
    # one directory exported to a folder that becomes the `client` context.
    client="$(mktemp -d)"
    trap 'rm -rf "$client"' EXIT
    "$0" client "katabrain/client:for-agent" --output "type=local,dest=$client"
    args+=(--build-arg "NODE_VERSION=$NODE_VERSION" --build-arg "NODE_DIGEST=$NODE_DIGEST")
    args+=(--build-arg "GBRAIN_VERSION=$GBRAIN_VERSION" --build-arg "GBRAIN_COMMIT=$GBRAIN_COMMIT")
    args+=(--build-arg "ALPHACLAW_VERSION=$ALPHACLAW_VERSION" --build-arg "OPENCLAW_VERSION=$OPENCLAW_VERSION")
    args+=(--build-arg "GOG_VERSION=$GOG_VERSION" --build-arg "GOG_SHA256_AMD64=$GOG_SHA256_AMD64")
    args+=(--build-arg "GOG_SHA256_ARM64=$GOG_SHA256_ARM64")
    args+=(--build-context "client=$client")
    args+=(--build-context "shared=$root/images/shared")
    ;;
  client)
    args+=(--build-arg "BUN_VERSION=$BUN_VERSION" --build-arg "BUN_DIGEST=$BUN_DIGEST")
    args+=(--build-arg "GBRAIN_VERSION=$GBRAIN_VERSION" --build-arg "GBRAIN_COMMIT=$GBRAIN_COMMIT")
    args+=(--build-context "probe=$root/clients/katabrain-memory/tests")
    args+=(--build-context "shared=$root/images/shared")
    ;;
  *)
    echo "unknown image: $image (expected gbrain, agent or client)" >&2
    exit 64
    ;;
esac

# Not exec: the agent's trap removes the exported client layer afterwards.
docker build "${args[@]}" --tag "$tag" "$@" "$root/images/$image"

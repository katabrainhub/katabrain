#!/usr/bin/env bash
set -Eeuo pipefail

# shellcheck source=../shared/secrets.sh
source "${KATABRAIN_LIB_DIR:-/usr/local/lib/katabrain}/secrets.sh"
katabrain_load_secrets

exec bun /opt/gbrain/src/cli.ts "$@"

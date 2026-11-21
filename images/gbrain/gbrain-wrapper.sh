#!/usr/bin/env bash
set -Eeuo pipefail

exec bun /opt/gbrain/src/cli.ts "$@"

#!/usr/bin/env bash
# Bump the module revision shown in module.prop as rN.
#
# The revision is independent from the repository/zip version: bump it for every
# packaged build that users should install. scripts/package.sh turns it into
# name=...-rN and versionCode=270000+N, so Magisk orders the updates correctly.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FILE="$ROOT/module.revision"

current="$(tr -dc '0-9' < "$FILE" 2>/dev/null || true)"
current="${current:-0}"
next=$((current + 1))

printf '%s\n' "$next" > "$FILE"
printf 'module revision: r%s -> r%s (versionCode %s)\n' \
  "$current" "$next" "$((270000 + next))"

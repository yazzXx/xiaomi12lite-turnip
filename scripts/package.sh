#!/usr/bin/env bash
# Package the built HAL as a Magisk module (and a plain .so for manual use).
#
# Usage: scripts/package.sh [version]
# Env:   VERSION=1.0.0
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-${VERSION:-1.0.0}}"
NAME="xiaomi12lite-turnip"
SO="$ROOT/artifacts/libvulkan_freedreno.so"
DIST="$ROOT/dist"
STAGE="$DIST/$NAME-v$VERSION"
ZIP="$DIST/$NAME-v$VERSION-magisk.zip"

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[ -f "$SO" ] || die "artifacts/libvulkan_freedreno.so not found - run scripts/build.sh first"
"$ROOT/scripts/verify.sh" "$SO"

command -v zip >/dev/null || die "zip not found (apt install zip)"

log "Staging $NAME v$VERSION"
rm -rf "$STAGE" "$ZIP" "$ZIP.sha256"
mkdir -p "$STAGE/system/vendor/lib64/hw"
cp "$SO" "$STAGE/system/vendor/lib64/hw/vulkan.adreno.so"
chmod 0644 "$STAGE/system/vendor/lib64/hw/vulkan.adreno.so"

MESA_COMMIT="$(sed -n 's/^mesa_commit: //p' "$ROOT/artifacts/BUILD_INFO.txt" 2>/dev/null || true)"
BUILD_DATE="$(sed -n 's/^built_at_utc: //p' "$ROOT/artifacts/BUILD_INFO.txt" 2>/dev/null || true)"

cat > "$STAGE/module.prop" <<EOF
id=xiaomi12lite_turnip
name=Turnip for Xiaomi 12 Lite (Adreno 642L)
version=v$VERSION
versionCode=1
author=xiaomi12lite-turnip
description=Mesa Turnip (freedreno/KGSL) for taoyao, Android arm64. Mesa ${MESA_COMMIT:-unknown}, built ${BUILD_DATE:-unknown}.
EOF

# Small marker file so users can see what is installed.
cat > "$STAGE/README.txt" <<EOF
Xiaomi 12 Lite Turnip v$VERSION

Replaces /vendor/lib64/hw/vulkan.adreno.so with Mesa Turnip.
Reboot after installing the module. Remove the module (or disable it in the
Magisk app) and reboot to restore the stock Qualcomm driver.

Build: $MESA_COMMIT on $BUILD_DATE
EOF

log "Creating $ZIP"
( cd "$STAGE" && zip -q -r -9 "$ZIP" . )
( cd "$DIST" && sha256sum "$(basename "$ZIP")" > "$(basename "$ZIP").sha256" )

ls -lh "$ZIP" "$ZIP.sha256"
cat "$ZIP.sha256"

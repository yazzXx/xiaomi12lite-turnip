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

# Magisk reads update-binary out of the zip's META-INF directory before it
# unpacks anything. A module zip without it is rejected by the manager with a
# bare "unzip error", which is exactly what happened to the first 1.0.0 build.
# updater-script only needs the #MAGISK marker.
mkdir -p "$STAGE/META-INF/com/google/android"
printf '#MAGISK\n' > "$STAGE/META-INF/com/google/android/updater-script"

cat > "$STAGE/META-INF/com/google/android/update-binary" <<'EOF'
#!/sbin/sh
#################
# Initialization
#################
umask 022

ui_print() { echo "$1"; }

require_new_magisk() {
  ui_print "*******************************"
  ui_print " Please install Magisk v20.4+! "
  ui_print "*******************************"
  exit 1
}

OUTFD=$2
ZIPFILE=$3

mount /data 2>/dev/null

[ -f /data/adb/magisk/util_functions.sh ] || require_new_magisk
. /data/adb/magisk/util_functions.sh
[ "$MAGISK_VER_CODE" -lt 20400 ] && require_new_magisk

install_module
exit 0
EOF
chmod 0755 "$STAGE/META-INF/com/google/android/update-binary"

# The module reports its own version, tied to the Mesa release it contains, so
# it does not have to match the repository/zip version. The revision (rN) lives
# in module.revision and is bumped for every packaged build; versionCode grows
# with it so Magisk keeps offering the update. scripts/bump-revision.sh does
# both edits for you.
MODULE_BASE_VERSION="${MODULE_BASE_VERSION:-27.0.0}"
MODULE_REVISION="$(tr -dc '0-9' < "$ROOT/module.revision" 2>/dev/null || true)"
MODULE_REVISION="${MODULE_REVISION:-1}"
MODULE_VERSION="${MODULE_VERSION:-${MODULE_BASE_VERSION}-r${MODULE_REVISION}}"
MODULE_VERSION_CODE="${MODULE_VERSION_CODE:-$((270000 + MODULE_REVISION))}"

cat > "$STAGE/module.prop" <<EOF
id=xiaomi12lite_turnip
name=Turnip Vulkan Driver ${MODULE_BASE_VERSION}-r${MODULE_REVISION} for Xiaomi 12 Lite
version=$MODULE_VERSION
versionCode=$MODULE_VERSION_CODE
author=Brunch
description=Mesa Turnip Vulkan Driver | Device-Optimized Configuration | Mesa ${MODULE_VERSION} | Adreno 642L | Snapdragon 778G | Xiaomi 12 Lite (taoyao).
EOF

# Small marker file so users can see what is installed.
cat > "$STAGE/README.txt" <<EOF
Turnip Vulkan Driver ${MODULE_BASE_VERSION}-r${MODULE_REVISION} for Xiaomi 12 Lite

Mesa Turnip for the Xiaomi 12 Lite (taoyao), built for performance.

Replaces /vendor/lib64/hw/vulkan.adreno.so with Mesa Turnip.
Reboot after installing the module. Remove the module (or disable it in the
Magisk app) and reboot to restore the stock Qualcomm driver.

The module does not change the system renderer. hwui keeps using whichever
pipeline the ROM selected, and Turnip imports the private YUV buffers that the
video decoder and camera produce.

Build: $MESA_COMMIT on $BUILD_DATE
EOF

log "Creating $ZIP"
( cd "$STAGE" && zip -q -r -9 "$ZIP" . )

# Refuse to ship a zip Magisk cannot open. A missing installer stub is the
# difference between "install failed / unzip error" and a working module.
unzip -l "$ZIP" | grep -q 'META-INF/com/google/android/update-binary' \
  || die "module zip is missing META-INF/com/google/android/update-binary"
unzip -l "$ZIP" | grep -q 'META-INF/com/google/android/updater-script' \
  || die "module zip is missing META-INF/com/google/android/updater-script"
# Version 1.0.3 fixes the private YUV import in the driver, so the module must
# not smuggle a renderer override in any more.
if unzip -l "$ZIP" | grep -q 'post-fs-data.sh'; then
  die "module zip must not contain post-fs-data.sh (renderer override)"
fi

( cd "$DIST" && sha256sum "$(basename "$ZIP")" > "$(basename "$ZIP").sha256" )

ls -lh "$ZIP" "$ZIP.sha256"
cat "$ZIP.sha256"

#!/usr/bin/env bash
# Package the built HAL as an adrenotools driver package (for emulators).
#
# Usage: scripts/package-adrenotools.sh [version]
# Env:   VERSION=27.0.0-r3
#
# The format is the Android Driver Package (ADPKG) used by adrenotools:
# a zip with meta.json and the driver shared library at its root. Emulators
# (Winlator, Skyline-likes, Yuzu-likes, ...) install this zip as a custom
# Vulkan driver.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REVISION="$(tr -dc '0-9' < "$ROOT/module.revision" 2>/dev/null || true)"
REVISION="${REVISION:-1}"
BASE_VERSION="${MODULE_BASE_VERSION:-27.0.0}"
VERSION="${1:-${VERSION:-${BASE_VERSION}-r${REVISION}}}"
SO="$ROOT/artifacts/libvulkan_freedreno.so"
DIST="$ROOT/dist"
STAGE="$DIST/xiaomi12lite-turnip-v$VERSION-adrenotools"
ZIP="$DIST/xiaomi12lite-turnip-v$VERSION-adrenotools.zip"

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[ -f "$SO" ] || die "artifacts/libvulkan_freedreno.so not found - run scripts/build.sh first"
"$ROOT/scripts/verify.sh" "$SO"

command -v zip >/dev/null || die "zip not found (apt install zip)"
command -v python3 >/dev/null || die "python3 not found"

log "Staging adrenotools package v$VERSION"
rm -rf "$STAGE" "$ZIP" "$ZIP.sha256"
mkdir -p "$STAGE"

cp "$SO" "$STAGE/libvulkan_freedreno.so"
chmod 0644 "$STAGE/libvulkan_freedreno.so"

# ADPKG schema, see adrenotools tools/ADPKG.md. driverVersion must match
# ^[0-9]+.[0-9]+.[0-9]+(-.+)?$ -> "27.0.0-r3" is valid.
cat > "$STAGE/meta.json" <<EOF
{
  "schemaVersion": 1,
  "name": "Turnip Vulkan Driver $VERSION",
  "description": "Mesa Turnip (freedreno/KGSL) tuned for the Xiaomi 12 Lite (taoyao, Adreno 642L): UBWC-compressed swapchains and import of Qualcomm-private YUV video buffers. No renderer override required.",
  "author": "Brunch",
  "packageVersion": "$VERSION",
  "vendor": "Mesa",
  "driverVersion": "$VERSION",
  "minApi": 30,
  "libraryName": "libvulkan_freedreno.so"
}
EOF

python3 - "$STAGE/meta.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as f:
    meta = json.load(f)

required = ["schemaVersion", "name", "author", "packageVersion", "vendor",
            "driverVersion", "minApi", "libraryName"]
missing = [k for k in required if k not in meta]
if missing:
    raise SystemExit("meta.json is missing: " + ", ".join(missing))
if meta["vendor"] not in ("Qualcomm", "Mesa"):
    raise SystemExit("invalid vendor: " + meta["vendor"])
if meta["libraryName"] != "libvulkan_freedreno.so":
    raise SystemExit("unexpected libraryName: " + meta["libraryName"])
print("meta.json validated")
PY

log "Creating $ZIP"
( cd "$STAGE" && zip -q -9 -X "$ZIP" meta.json libvulkan_freedreno.so )

unzip -l "$ZIP" | grep -q ' meta.json$' || die "package is missing meta.json"
unzip -l "$ZIP" | grep -q ' libvulkan_freedreno.so$' \
  || die "package is missing libvulkan_freedreno.so"

( cd "$DIST" && sha256sum "$(basename "$ZIP")" > "$(basename "$ZIP").sha256" )

ls -lh "$ZIP" "$ZIP.sha256"
cat "$ZIP.sha256"

#!/usr/bin/env bash
# Fetch and extract Android NDK r27c (clang 18) inside toolchains/.
# Only the target sysroot, libc++ and clang resource files are required for
# the build; the prebuilt host binaries are x86_64 but we do not execute them.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOLCHAINS="$ROOT/toolchains"
NDK_DIR="$TOOLCHAINS/ndk"
ZIP="$TOOLCHAINS/ndk-r27c-linux.zip"
URL="https://dl.google.com/android/repository/android-ndk-r27c-linux.zip"
SHA1="090e8083a715fdb1a3e402d0763c388abb03fb4e"

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

mkdir -p "$TOOLCHAINS"

if [ -d "$NDK_DIR" ] && [ -f "$NDK_DIR/source.properties" ]; then
  log "NDK sudah ada: $NDK_DIR"
  exit 0
fi

if [ ! -f "$ZIP" ]; then
  log "Mengunduh NDK r27c (~634 MB)"
  curl -L --retry 4 --retry-all-errors -o "$ZIP" "$URL"
fi

log "Verifikasi checksum"
echo "$SHA1  $ZIP" | sha1sum -c - || die "Checksum NDK tidak cocok"

log "Ekstrak"
unzip -q "$ZIP" -d "$TOOLCHAINS"
mv "$TOOLCHAINS/android-ndk-r27c" "$NDK_DIR"
log "Selesai: $NDK_DIR"

#!/usr/bin/env bash
# Cross-compile the PGO/BOLT trainer for Android aarch64 (bionic).
#
# The binary is meant to run inside the device's own Android userspace (see
# docs/PGO-BOLT.md); it talks to the Vulkan HAL directly and needs no Android
# framework.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NDK="${NDK:-$ROOT/toolchains/ndk}"
API="${API:-30}"
OUT="${OUT:-$ROOT/pgo/android/local/tmp}"
PRE="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
SYS="$PRE/sysroot"

[ -d "$NDK" ] || { echo "NDK not found: $NDK" >&2; exit 1; }
mkdir -p "$OUT"

/usr/bin/clang --target="aarch64-linux-android${API}" \
   --sysroot "$SYS" -resource-dir "$PRE/lib/clang/18" --rtlib=compiler-rt \
   -I"$ROOT/src/aosp-headers" -I"$SYS/usr/include" \
   -O3 -mcpu=cortex-a78 -Wall -Wextra -Wno-unused-parameter \
   -fPIE -pie -fuse-ld=lld -Wl,--build-id=sha1 \
   -o "$OUT/turnip-train" "$ROOT/tools/turnip-train.c" -ldl -llog -lm

echo "built $OUT/turnip-train"
file "$OUT/turnip-train"

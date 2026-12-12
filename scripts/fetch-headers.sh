#!/usr/bin/env bash
# Fetch the small AOSP headers that Mesa needs on Android but that are not
# shipped in the NDK (cutils/native_handle.h, hardware/gralloc*.h, system/graphics.h).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT="$ROOT/src/aosp-headers"
BASE="https://android.googlesource.com/platform"

fetch() { # repo path outfile
  local repo="$1" path="$2" out="$3"
  mkdir -p "$OUT/$(dirname "$out")"
  curl -sfL --max-time 30 "$BASE/$repo/+/refs/heads/main/$path?format=TEXT" \
    | base64 -d > "$OUT/$out"
  [ -s "$OUT/$out" ] || { echo "FAILED: $out" >&2; exit 1; }
  echo "OK $out"
}

mkdir -p "$OUT"
fetch system/core        libcutils/include/cutils/native_handle.h cutils/native_handle.h
fetch system/core        libsystem/include/system/graphics.h      system/graphics.h
fetch system/core        libsystem/include/system/graphics-base.h system/graphics-base.h
fetch system/core        libsystem/include/system/graphics-base-v1.0.h system/graphics-base-v1.0.h
fetch system/core        libsystem/include/system/graphics-base-v1.1.h system/graphics-base-v1.1.h
fetch system/core        libsystem/include/system/graphics-base-v1.2.h system/graphics-base-v1.2.h
fetch system/core        libsystem/include/system/graphics-sw.h   system/graphics-sw.h
fetch hardware/libhardware include_all/hardware/hardware.h        hardware/hardware.h
fetch hardware/libhardware include_all/hardware/gralloc.h         hardware/gralloc.h
fetch hardware/libhardware include_all/hardware/gralloc1.h        hardware/gralloc1.h
fetch hardware/libhardware include_all/hardware/fb.h              hardware/fb.h
fetch frameworks/native vulkan/include/hardware/hwvulkan.h hardware/hwvulkan.h
fetch frameworks/native libs/nativewindow/include/vndk/hardware_buffer.h vndk/hardware_buffer.h
fetch frameworks/native libs/nativewindow/include/vndk/window.h          vndk/window.h
fetch frameworks/native libs/nativebase/include/nativebase/nativebase.h nativebase/nativebase.h
# Android 16 vndk header uses enum ADataSpace without including its definition.
if ! grep -q 'android/data_space.h' "$OUT/vndk/hardware_buffer.h"; then
  sed -i 's|#include <android/hardware_buffer.h>|#include <android/hardware_buffer.h>\n#include <android/data_space.h>|' "$OUT/vndk/hardware_buffer.h"
fi

# The NDK <android/sync.h> omits sync_wait(), which libsync exports and Mesa uses.
mkdir -p "$OUT/android"
cat > "$OUT/android/sync.h" <<'HDR'
#ifndef ANDROID_SYNC_WAIT_COMPAT_H
#define ANDROID_SYNC_WAIT_COMPAT_H
#include_next <android/sync.h>
#ifdef __cplusplus
extern "C" {
#endif
int sync_wait(int fd, int timeout);
#ifdef __cplusplus
}
#endif
#endif
HDR
echo "Headers AOSP siap di $OUT"

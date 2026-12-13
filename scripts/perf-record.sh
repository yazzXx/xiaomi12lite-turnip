#!/usr/bin/env bash
# Record a perf profile of the Turnip HAL running on the device GPU.
#
# The driver is trained inside an Android chroot, but perf runs on the host. The
# mmap events perf stores carry the *chroot* path of every DSO
# (/data/local/tmp/libvulkan_freedreno.so, /system/lib64/...). perf resolves
# build ids by opening those paths, so the same absolute paths must exist on the
# host; otherwise the profile has no build id for the driver and llvm-bolt
# cannot attach the samples to it. This script creates the mirrors (symlinks,
# never overwriting a real directory) and then verifies that the driver and
# trainer build ids made it into the profile.
#
# Usage: scripts/perf-record.sh <driver.so> <out.perf.data> [trainer.so]
#
# Env:
#   ANDROID_ROOT   Android chroot root (default /root/android-root)
#   ANDROID_DATA   chroot /data backing directory (default /root/android-data)
#   ANDROID_DATA_MOUNT  path of the data dir inside the chroot (default /data)
#   TRAINER        trainer path inside the chroot
#                  (default /data/local/tmp/turnip-train)
#   ITERATIONS     trainer iterations (default 3000)
#   PERF_FREQ      sampling frequency (default 4000)
#   PERF_EVENT     event to sample (default cycles:u)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SO="${1:?usage: scripts/perf-record.sh <driver.so> <out.perf.data> [trainer.so]}"
OUT="${2:?usage: scripts/perf-record.sh <driver.so> <out.perf.data> [trainer.so]}"
TRAINER_HOST="${3:-}"

ANDROID_ROOT="${ANDROID_ROOT:-/root/android-root}"
ANDROID_DATA="${ANDROID_DATA:-/root/android-data}"
ANDROID_DATA_MOUNT="${ANDROID_DATA_MOUNT:-/data}"
TRAINER="${TRAINER:-$ANDROID_DATA_MOUNT/local/tmp/turnip-train}"
ITERATIONS="${ITERATIONS:-3000}"
PERF_FREQ="${PERF_FREQ:-4000}"
PERF_EVENT="${PERF_EVENT:-cycles:u}"

[ -f "$SO" ] || { echo "driver not found: $SO" >&2; exit 1; }
[ -d "$ANDROID_ROOT" ] || { echo "chroot not found: $ANDROID_ROOT" >&2; exit 1; }
command -v perf >/dev/null || { echo "perf not found on PATH" >&2; exit 1; }
mkdir -p "$(dirname "$OUT")"

# Map a chroot-visible path to the host directory that backs it.
mirror() {
   local target="$1" source="$2"
   if [ -L "$target" ]; then
      [ "$(readlink -f "$target")" = "$(readlink -f "$source")" ] && return 0
      echo "WARNING: $target points elsewhere, leaving it alone" >&2
      return 0
   fi
   if [ -e "$target" ]; then
      echo "WARNING: $target exists and is not a symlink, leaving it alone" >&2
      return 0
   fi
   mkdir -p "$(dirname "$target")"
   ln -s "$source" "$target"
   echo "mirrored $target -> $source"
}

mirror /system "$ANDROID_ROOT/system"
mirror /vendor "$ANDROID_ROOT/vendor"
[ -d "$ANDROID_ROOT/apex" ] && mirror /apex "$ANDROID_ROOT/apex"
[ -d "$ANDROID_ROOT/linkerconfig" ] && mirror /linkerconfig "$ANDROID_ROOT/linkerconfig"
# /data itself is usually a real directory on the host; only the tmp sub-tree
# that holds the driver and trainer needs mirroring.
mirror "$ANDROID_DATA_MOUNT/local/tmp" "$ANDROID_DATA/local/tmp"

# The driver must also be installed at the path the trainer dlopens inside the
# chroot, i.e. <mount>/local/tmp/<basename>; that is the path perf records.
host_so="$ANDROID_DATA/local/tmp/$(basename "$SO")"
[ -f "$host_so" ] || {
   echo "install the driver first: cp $SO $host_so" >&2
   exit 1
}
if ! cmp -s "$SO" "$host_so"; then
   echo "ERROR: $host_so differs from $SO; perf must profile the exact binary" >&2
   exit 1
fi
echo "perf will resolve $TRAINER and $ANDROID_DATA_MOUNT/local/tmp/$(basename "$SO")"

so_id="$(readelf -n "$SO" | sed -n 's/.*Build ID: //p' | head -1)"
[ -n "$so_id" ] || { echo "driver has no GNU build id: $SO" >&2; exit 1; }

echo "recording $PERF_EVENT @ ${PERF_FREQ}Hz, $ITERATIONS iterations"
perf record -o "$OUT" -e "$PERF_EVENT" -F "$PERF_FREQ" -- \
   chroot "$ANDROID_ROOT" /system/bin/linker64 "$TRAINER" \
   --iterations "$ITERATIONS"

ids="$(perf buildid-list -i "$OUT")"
echo "$ids" | grep -q "^$so_id " || {
   echo "ERROR: perf profile has no build id $so_id for the driver." >&2
   echo "The chroot path of the driver must resolve on the host (see above)." >&2
   exit 1
}

if [ -n "$TRAINER_HOST" ]; then
   trainer_id="$(readelf -n "$TRAINER_HOST" | sed -n 's/.*Build ID: //p' | head -1)"
   echo "$ids" | grep -q "^$trainer_id " || {
      echo "ERROR: perf profile has no build id for the trainer ($TRAINER_HOST)" >&2
      exit 1
   }
fi

echo "driver build id: $so_id"
echo "profile: $OUT ($(stat -c%s "$OUT") bytes)"
perf report -i "$OUT" --stdio 2>/dev/null | grep -m1 -E '^# Samples:' || true

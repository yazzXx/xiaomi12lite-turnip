#!/usr/bin/env bash
# Finalize the PGO+BOLT artifact: apply BOLT, strip, verify, refresh metadata.
#
# Usage: scripts/finalize-bolt.sh <pgo.so> <pgo-build-info> <perf.data> [out.so]
#
# The input must be the `PGO_MODE=use EMIT_RELOCS=1 KEEP_SYMBOLS=1` build, and
# <perf.data> must have been recorded from that exact file (build-id match).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IN="${1:?usage: scripts/finalize-bolt.sh <pgo.so> <pgo-build-info> <perf.data> [out.so]}"
INFO="${2:?usage: scripts/finalize-bolt.sh <pgo.so> <pgo-build-info> <perf.data> [out.so]}"
PERF="${3:?usage: scripts/finalize-bolt.sh <pgo.so> <pgo-build-info> <perf.data> [out.so]}"
OUT="${4:-$ROOT/artifacts/libvulkan_freedreno.so}"
WORK="$(dirname "$OUT")"
BOLTED="$WORK/.libvulkan_freedreno.bolt.so"

mkdir -p "$WORK"

"$ROOT/scripts/bolt.sh" "$IN" "$PERF" "$BOLTED"

STRIP="$(command -v llvm-strip || command -v llvm-strip-18 || command -v strip)"
"$STRIP" --strip-unneeded "$BOLTED" -o "$OUT"
# Stripping after BOLT has broken ELF layouts in the past; refuse to ship a
# file whose program headers no longer line up.
"$ROOT/scripts/check-elf-layout.sh" "$OUT"
"$ROOT/scripts/verify.sh" "$OUT"

samples="${PERF_SAMPLES:-}"
if [ -z "$samples" ] && command -v perf >/dev/null; then
   samples="$(perf report -i "$PERF" --stdio 2>/dev/null |
              sed -n 's/^# Samples: *\([0-9A-Za-z]*\).*/\1/p' | head -1)"
fi

{
   # Keep every field from the PGO build and append the BOLT facts.
   grep -v -E '^(sha256|size|bolt_|perf_)' "$INFO"
   echo "bolt: $(sed -n 's/^BOLT-INFO: BOLT version: //p' "$BOLTED.bolt.log" | head -1)"
   echo "bolt_profile: perf sampling, no LBR (ARM)"
   echo "bolt_perf_sha256: $(sha256sum "$PERF" | cut -d' ' -f1)"
   echo "bolt_perf_samples: ${samples:-unknown}"
   echo "sha256: $(sha256sum "$OUT" | cut -d' ' -f1)"
   echo "size: $(stat -c%s "$OUT") bytes"
   echo "finalized_at_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$WORK/BUILD_INFO.txt"

( cd "$WORK" && sha256sum libvulkan_freedreno.so > SHA256SUMS )
rm -f "$BOLTED" "$BOLTED.bolt.log"

echo "finalized $OUT"
cat "$WORK/BUILD_INFO.txt"

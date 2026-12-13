#!/usr/bin/env bash
# Apply BOLT to a Turnip HAL built for profiling.
#
# The input must come from
#   EMIT_RELOCS=1 KEEP_SYMBOLS=1 scripts/build.sh
# so it has .rela.text, a symbol table and the original build-id. The profile is
# a perf.data recorded from *that exact binary* (build-id must match).
#
# Usage: scripts/bolt.sh <input.so> <perf.data> <output.so>
#
# Env:
#   BOLT_TOOL        llvm-bolt binary (default: NDK host tool)
#   BOLT_RUNNER      command prefix used to run BOLT, e.g. a qemu + amd64 loader
#                    (auto-detected for x86_64 BOLT on aarch64 hosts)
#   BOLT_SYSROOT     x86_64 sysroot for the auto-detected qemu runner
#   BOLT_IGNORE_BUILD_ID=1  pass -ignore-build-id (only if perf lost the build id)
#   BOLT_EXTRA_ARGS  additional llvm-bolt arguments
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NDK="${NDK:-$ROOT/toolchains/ndk}"
BOLT="${BOLT_TOOL:-$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-bolt}"
IN="${1:?usage: scripts/bolt.sh <input.so> <perf.data> <output.so>}"
PERF="${2:?usage: scripts/bolt.sh <input.so> <perf.data> <output.so>}"
OUT="${3:?usage: scripts/bolt.sh <input.so> <perf.data> <output.so>}"

[ -f "$IN" ] || { echo "input not found: $IN" >&2; exit 1; }
[ -f "$PERF" ] || { echo "perf data not found: $PERF" >&2; exit 1; }
[ -x "$BOLT" ] || { echo "llvm-bolt not found: $BOLT" >&2; exit 1; }
command -v perf >/dev/null || {
   echo "perf is required on PATH: llvm-bolt spawns it to read build ids" >&2
   exit 1
}
mkdir -p "$(dirname "$OUT")"

RUNNER=()
if [ -n "${BOLT_RUNNER:-}" ]; then
   read -r -a RUNNER <<<"${BOLT_RUNNER}"
elif file -b "$BOLT" | grep -q 'x86-64' && [ "$(uname -m)" != "x86_64" ]; then
   # The NDK only ships x86_64 host tools. On an aarch64 host, run them under
   # user-mode qemu with a small x86_64 sysroot.
   SYS="${BOLT_SYSROOT:-/tmp/opencode/amd64-root-bw}"
   QEMU="$(command -v qemu-x86_64-static || command -v qemu-x86_64 || true)"
   LOADER="$SYS/lib/x86_64-linux-gnu/ld-linux-x86-64.so.2"
   [ -n "$QEMU" ] || { echo "qemu-x86_64 not found (set BOLT_RUNNER)" >&2; exit 1; }
   [ -f "$LOADER" ] || { echo "x86_64 loader not found under $SYS (set BOLT_SYSROOT)" >&2; exit 1; }
   RUNNER=("$QEMU" "$LOADER" --library-path \
           "$SYS/lib/x86_64-linux-gnu:$SYS/usr/lib/x86_64-linux-gnu")
fi

ARGS=(-data="$PERF" -o "$OUT" -nl
      -reorder-functions=exec-count -reorder-blocks=normal
      --use-gnu-stack)
# Why these defaults:
# * ARM has no LBR, so there are no branch-edge frequencies. hfsort/ext-tsp and
#   profile2 splitting are therefore not used; function order comes from the
#   sample sum per function (exec-count) and block order from the block counts
#   BOLT derives from sampled IPs.
# * --use-gnu-stack keeps the appended hot-text segment at a file offset that
#   survives llvm-strip. Without it, stripping shifts the segment and breaks
#   p_offset/p_vaddr congruence (see scripts/check-elf-layout.sh).
if [ "${BOLT_IGNORE_BUILD_ID:-0}" = "1" ]; then
   ARGS+=(-ignore-build-id)
fi
if [ -n "${BOLT_EXTRA_ARGS:-}" ]; then
   read -r -a EXTRA <<<"${BOLT_EXTRA_ARGS}"
   ARGS+=("${EXTRA[@]}")
fi

echo "BOLT: $IN"
echo "BOLT: profile $PERF"
LOG="${OUT}.bolt.log"
set +e
"${RUNNER[@]}" "$BOLT" "$IN" "${ARGS[@]}" 2>&1 | tee "$LOG"
rc=${PIPESTATUS[0]}
set -e
[ "$rc" -eq 0 ] || { echo "llvm-bolt failed ($rc), log: $LOG" >&2; exit "$rc"; }

# BOLT places rewritten code in a 2 MB aligned segment. Android 16 KB page
# devices accept that, but the 4 KB compatibility of the original segments must
# be preserved too, and every p_offset must stay congruent with p_vaddr; check
# both now and again after scripts/finalize-bolt.sh strips the file.
echo "LOAD segments:"
llvm-readelf -lW "$OUT" | awk '$1=="LOAD"{printf "  vaddr=%s memsz=%s align=%s\n", $3, $5, $NF}'
$ROOT/scripts/check-elf-layout.sh "$OUT"
echo "BOLT output OK: $OUT ($(stat -c%s "$OUT") bytes)"

#!/usr/bin/env bash
# Merge raw LLVM profile files produced by a PGO-instrumented driver.
#
# Usage: scripts/pgo-merge.sh <dir-with-*.profraw> <out.profdata>
set -euo pipefail

DIR="${1:?usage: scripts/pgo-merge.sh <dir-with-*.profraw> <out.profdata>}"
OUT="${2:?usage: scripts/pgo-merge.sh <dir-with-*.profraw> <out.profdata>}"

shopt -s nullglob
FILES=("$DIR"/*.profraw)
[ "${#FILES[@]}" -gt 0 ] || { echo "no .profraw files in $DIR" >&2; exit 1; }

PROFDATA="$(command -v llvm-profdata || command -v llvm-profdata-18 || true)"
[ -n "$PROFDATA" ] || { echo "llvm-profdata not found (install llvm)" >&2; exit 1; }

mkdir -p "$(dirname "$OUT")"
"$PROFDATA" merge -o "$OUT" "${FILES[@]}"
echo "merged ${#FILES[@]} profile(s) -> $OUT ($(stat -c%s "$OUT") bytes)"
"$PROFDATA" show "$OUT" | sed -n '1,5p'

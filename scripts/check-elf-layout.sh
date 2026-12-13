#!/usr/bin/env bash
# Validate the ELF layout of a driver after BOLT / strip.
#
# llvm-strip rewrites a file section by section. When BOLT has appended a
# 2 MB-aligned hot-text segment, that rewrite can move the segment without
# updating p_offset, leaving p_offset % p_align != p_vaddr % p_align. Android's
# linker then fails with "missing PT_DYNAMIC" (or maps garbage). This check
# catches that class of damage before packaging.
#
# Usage: scripts/check-elf-layout.sh <file.so>
set -euo pipefail

SO="${1:?usage: scripts/check-elf-layout.sh <file.so>}"
[ -f "$SO" ] || { echo "not found: $SO" >&2; exit 1; }

python3 - "$SO" <<'PY'
import re
import subprocess
import sys

so = sys.argv[1]
out = subprocess.check_output(["llvm-readelf", "-lW", so], text=True)
phdrs = []
for line in out.splitlines():
    p = line.split()
    if not p or not p[0].isupper():
        continue
    # Columns: Type Offset VirtAddr PhysAddr FileSiz MemSiz Flg Align
    if len(p) < 7:
        continue
    t = p[0]
    if t in ("PHDR", "LOAD", "TLS", "GNU_RELRO", "DYNAMIC"):
        try:
            off, vaddr, align = int(p[1], 16), int(p[2], 16), int(p[-1], 16)
        except ValueError:
            continue
        phdrs.append((t, off, vaddr, align))

problems = []
types = {t for t, *_ in phdrs}
if "DYNAMIC" not in types:
    problems.append("no PT_DYNAMIC program header")
for t, off, vaddr, align in phdrs:
    if align and (off % align) != (vaddr % align):
        problems.append(
            f"{t}: p_offset=0x{off:x} p_vaddr=0x{vaddr:x} p_align=0x{align:x} "
            f"are not congruent (offset%align=0x{off % align:x}, "
            f"vaddr%align=0x{vaddr % align:x})")
for t, off, vaddr, align in phdrs:
    if t == "LOAD" and align < 0x4000:
        problems.append(f"LOAD at 0x{vaddr:x} has p_align=0x{align:x} < 0x4000")

if problems:
    print(f"layout check FAILED for {so}", file=sys.stderr)
    for p in problems:
        print("  " + p, file=sys.stderr)
    sys.exit(1)
print(f"layout OK: {len([p for p in phdrs if p[0] == 'LOAD'])} LOAD segments, "
      f"PT_DYNAMIC present, all offsets congruent")
PY

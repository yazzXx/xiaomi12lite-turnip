#!/usr/bin/env bash
# Verify the built Turnip HAL before packaging.
#
# Usage: scripts/verify.sh [path/to/libvulkan_freedreno.so]
# Env:   ANDROID_SYSTEM_LIB64  system/lib64 of the target device (optional,
#                              enables the undefined-symbol resolution check)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SO="${1:-$ROOT/artifacts/libvulkan_freedreno.so}"
NDK="${NDK:-$ROOT/toolchains/ndk}"
NDK_PREBUILT="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
API="${API:-30}"
NDK_LIB_DIR="$NDK_PREBUILT/sysroot/usr/lib/aarch64-linux-android/$API"

if [ -z "${ANDROID_SYSTEM_LIB64:-}" ]; then
  for d in /mnt/part/system/system/lib64 /mnt/system/system/lib64 /system/lib64; do
    if [ -f "$d/libnativewindow.so" ] && [ -f "$d/libsync.so" ]; then
      ANDROID_SYSTEM_LIB64="$d"
      break
    fi
  done
fi

ok()   { printf '  \033[1;32mOK\033[0m %s\n' "$*"; }
warn() { printf '  \033[1;33m!!\033[0m %s\n' "$*"; }
fail() { printf '  \033[1;31mFAIL\033[0m %s\n' "$*" >&2; exit 1; }

[ -f "$SO" ] || fail "file not found: $SO"
command -v llvm-readelf >/dev/null || fail "llvm-readelf not found (install llvm)"

echo "Verifying $SO"

# 1. ELF header ------------------------------------------------------------
hdr="$(llvm-readelf -h "$SO")"
grep -q 'Class:.*ELF64' <<<"$hdr"                          || fail "not ELF64"
grep -q 'Machine:.*AArch64' <<<"$hdr"                      || fail "not AArch64"
grep -q 'Type:.*DYN' <<<"$hdr"                             || fail "not a shared object"
ok "ELF64 / AArch64 / DYN"

# 2. 16 KB page compatibility ---------------------------------------------
while read -r align; do
  [ $((align)) -ge $((0x4000)) ] || fail "LOAD segment alignment $align < 0x4000"
done < <(llvm-readelf -lW "$SO" | awk '$1=="LOAD" {print $NF}')
ok "all LOAD segments are 16 KB compatible"

# 3. DT_NEEDED allow-list --------------------------------------------------
allow=" libc.so libm.so libdl.so liblog.so libz.so libsync.so libnativewindow.so "
while read -r lib; do
  case "$allow" in
    *" $lib "*) ;;
    *) fail "unexpected DT_NEEDED: $lib" ;;
  esac
done < <(llvm-readelf -dW "$SO" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p')
if llvm-readelf -dW "$SO" | grep -q 'libc++_shared'; then
  fail "libc++_shared.so must not be a dependency"
fi
ok "DT_NEEDED: $(llvm-readelf -dW "$SO" | sed -n 's/.*Shared library: \[\(.*\)\]/\1/p' | tr '\n' ' ')"

# 4. No build-host search paths -------------------------------------------
if llvm-readelf -dW "$SO" | grep -qE 'RPATH|RUNPATH'; then
  llvm-readelf -dW "$SO" | grep -E 'RPATH|RUNPATH' >&2
  fail "RPATH/RUNPATH must be removed (patchelf --remove-rpath)"
fi
ok "no RPATH/RUNPATH"

# 5. HAL entry point -------------------------------------------------------
if llvm-readelf --dyn-syms -W "$SO" | awk '$7!="UND" && $8=="HMI" {found=1} END{exit !found}'; then
  ok "HMI (hwvulkan_module_t) is exported"
else
  fail "HMI is not exported"
fi

# 6. Dynamic relocations ---------------------------------------------------
llvm-readelf -dW "$SO" | grep -q 'TEXTREL' && fail "TEXTREL present"
ok "no TEXTREL"

# 7. Strong undefined symbols resolve against the platform ------------------
if [ -n "${ANDROID_SYSTEM_LIB64:-}" ] && [ -d "$ANDROID_SYSTEM_LIB64" ]; then
  python3 - "$SO" "$ANDROID_SYSTEM_LIB64" "$NDK_LIB_DIR" <<'PY'
import os, re, subprocess, sys

so, syslib, ndklib = sys.argv[1:4]

def dynsyms(path):
    out = subprocess.check_output(["llvm-readelf", "--dyn-syms", "-W", path],
                                  text=True, stderr=subprocess.DEVNULL)
    for line in out.splitlines():
        p = line.split()
        if len(p) >= 8:
            yield p[4], p[6], p[7]

need = []
for line in subprocess.check_output(["llvm-readelf", "-dW", so], text=True).splitlines():
    m = re.search(r"Shared library: \[(.+)\]", line)
    if m:
        need.append(m.group(1))

defs = {}
for lib in need:
    for base in (syslib, ndklib):
        path = os.path.join(base, lib)
        if os.path.exists(path):
            defs[lib] = {name.split("@")[0] for bind, _, name in dynsyms(path)
                         if bind in ("GLOBAL", "WEAK")}
            break

missing = []
for bind, shndx, name in dynsyms(so):
    if bind != "GLOBAL" or shndx != "UND":
        continue
    short = name.split("@")[0]
    if not any(short in names for names in defs.values()):
        missing.append(name)

if missing:
    print("  \033[1;31mFAIL\033[0m unresolved strong symbols:", file=sys.stderr)
    for name in missing:
        print("   ", name, file=sys.stderr)
    sys.exit(1)
print("  \033[1;32mOK\033[0m all strong undefined symbols resolve on the platform")
PY
else
  warn "skipping symbol resolution check (ANDROID_SYSTEM_LIB64 not set)"
fi

echo "Verified $(basename "$SO") ($(stat -c%s "$SO") bytes)"

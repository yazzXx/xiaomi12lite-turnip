#!/usr/bin/env bash
# Build Mesa Turnip (freedreno Vulkan) for Android aarch64 / KGSL.
#
# Host is aarch64 Linux, while the official NDK only ships x86_64 host tools.
# We therefore use the host clang 18 together with the NDK r27c target sysroot,
# libc++ and clang resource directory. No x86_64 binary from the NDK is run.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NDK="${NDK:-$ROOT/toolchains/ndk}"
MESA_DIR="${MESA_DIR:-$ROOT/src/mesa}"
HEADERS="$ROOT/src/aosp-headers"
BUILD="${BUILD_DIR:-$ROOT/build-android}"
ART="${ARTIFACT_DIR:-$ROOT/artifacts}"
LOGS="${LOGS_DIR:-$ROOT/logs}"
TOOLBIN="$ROOT/toolchains/bin"
PKGCONFIG="$ROOT/build-pkgconfig"
API="${API:-30}"
JOBS="${JOBS:-4}"
MESA_REF="${MESA_REF:-main}"
# Pin by default so builds are reproducible. Set MESA_COMMIT= to follow MESA_REF.
MESA_COMMIT="${MESA_COMMIT-8314cf0c2f04e05c8fc757abedd54feb815dc768}"
TARGET="aarch64-linux-android${API}"

# Profile-guided optimisation. "generate" builds an instrumented driver that
# writes raw LLVM profiles to $PGO_DIR at runtime; "use" consumes the merged
# .profdata produced from those runs. Off by default so a plain build stays
# bit-for-bit identical to the stable branch.
PGO_MODE="${PGO_MODE:-off}"
PGO_DIR="${PGO_DIR:-/data/local/tmp/pgo}"
PGO_PROFILE="${PGO_PROFILE:-}"
# BOLT needs build-id, .symtab and --emit-relocs; keep them in the raw
# artifact and let scripts/bolt.sh strip the binary after rewriting it.
KEEP_SYMBOLS="${KEEP_SYMBOLS:-0}"
EMIT_RELOCS="${EMIT_RELOCS:-0}"

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

[ -d "$NDK" ] || die "NDK tidak ditemukan di $NDK — jalankan scripts/fetch-ndk.sh"
[ -d "$HEADERS/hardware" ] || die "Header AOSP tidak ditemukan — jalankan scripts/fetch-headers.sh"

NDK_PREBUILT="$NDK/toolchains/llvm/prebuilt/linux-x86_64"
[ -f "$NDK_PREBUILT/lib/clang/18/lib/linux/libclang_rt.builtins-aarch64-android.a" ] \
  || die "Resource dir clang NDK tidak lengkap: $NDK_PREBUILT/lib/clang/18"

# ---------------------------------------------------------------- device libs
# libcutils/libhardware are not part of the NDK. Link against the real Android
# system libraries from the device (read-only), so symbols and DT_NEEDED match
# the platform. Override with ANDROID_SYSTEM_LIB64=... if needed.
if [ -z "${ANDROID_SYSTEM_LIB64:-}" ]; then
  for d in /mnt/part/system/system/lib64 /mnt/system/system/lib64 /system/lib64; do
    if [ -f "$d/libcutils.so" ] && [ -f "$d/libhardware.so" ]; then
      ANDROID_SYSTEM_LIB64="$d"; break
    fi
  done
fi
[ -n "${ANDROID_SYSTEM_LIB64:-}" ] && [ -f "$ANDROID_SYSTEM_LIB64/libcutils.so" ] \
  || die "libcutils.so/libhardware.so tidak ditemukan. Set ANDROID_SYSTEM_LIB64 ke folder lib64 partisi system."

# ------------------------------------------------------------------- sources
if [ ! -d "$MESA_DIR/.git" ]; then
  log "Clone Mesa ($MESA_REF, shallow)"
  mkdir -p "$(dirname "$MESA_DIR")"
  git clone --depth 1 --branch "$MESA_REF" \
    https://gitlab.freedesktop.org/mesa/mesa.git "$MESA_DIR"
fi

if [ -n "$MESA_COMMIT" ]; then
  if ! git -C "$MESA_DIR" cat-file -e "$MESA_COMMIT^{commit}" 2>/dev/null; then
    log "Fetch commit $MESA_COMMIT"
    git -C "$MESA_DIR" fetch --depth 1 origin "$MESA_COMMIT" 2>/dev/null || {
      if [ "$(git -C "$MESA_DIR" rev-parse --is-shallow-repository)" = true ]; then
        git -C "$MESA_DIR" fetch --unshallow origin
      fi
    }
  fi
  if [ "$(git -C "$MESA_DIR" rev-parse HEAD)" != "$MESA_COMMIT" ]; then
    log "Checkout Mesa $MESA_COMMIT"
    git -C "$MESA_DIR" checkout --detach "$MESA_COMMIT"
  fi
fi

MESA_COMMIT="$(git -C "$MESA_DIR" rev-parse HEAD)"
MESA_VERSION="$(cat "$MESA_DIR/VERSION" 2>/dev/null || echo unknown)"
log "Mesa $MESA_VERSION @ $MESA_COMMIT"

# --------------------------------------------------------------- patches
# Mesa is a managed dependency. Reset tracked files to the pinned commit and
# drop files created by our own patches, so builds never inherit a dirty Mesa
# tree from an earlier run. Patch 0003 adds a new file, and git reset --hard
# alone would leave it behind.
PATCH_DIR="$ROOT/patches"
git -C "$MESA_DIR" reset --hard "$MESA_COMMIT" >/dev/null
git -C "$MESA_DIR" clean -fdq
if [ -d "$PATCH_DIR" ]; then
  shopt -s nullglob
  for p in "$PATCH_DIR"/*.patch; do
    log "Menerapkan $(basename "$p")"
    git -C "$MESA_DIR" apply --check "$p" \
      || die "Patch tidak bisa diterapkan: $(basename "$p") (Mesa berubah?)"
    git -C "$MESA_DIR" apply "$p"
  done
  shopt -u nullglob
fi

# --------------------------------------------------------------- toolchain
log "Menyiapkan wrapper clang + pkg-config"
mkdir -p "$TOOLBIN" "$PKGCONFIG" "$ART" "$LOGS"

cat > "$TOOLBIN/${TARGET}-clang" <<EOF
#!/bin/sh
exec /usr/bin/clang \\
  --target=$TARGET \\
  --sysroot="$NDK_PREBUILT/sysroot" \\
  -resource-dir "$NDK_PREBUILT/lib/clang/18" \\
  -I"$HEADERS" \\
  "\$@"
EOF
cat > "$TOOLBIN/${TARGET}-clang++" <<EOF
#!/bin/sh
exec /usr/bin/clang++ \\
  --target=$TARGET \\
  --sysroot="$NDK_PREBUILT/sysroot" \\
  -resource-dir "$NDK_PREBUILT/lib/clang/18" \\
  -I"$HEADERS" \\
  -fno-exceptions -fno-unwind-tables -fno-asynchronous-unwind-tables \\
  "\$@"
EOF
chmod +x "$TOOLBIN/${TARGET}-clang" "$TOOLBIN/${TARGET}-clang++"

LLD="$(command -v ld.lld || command -v ld.lld-18 || true)"
[ -n "$LLD" ] || die "ld.lld tidak ditemukan (apt install lld-18)"
ln -sf "$LLD" "$TOOLBIN/ld.lld"

gen_pc() { # name libdir libs [cflags]
  cat > "$PKGCONFIG/$1.pc" <<EOF
prefix=$ROOT
libdir=$2
includedir=$3

Name: $1
Description: Android $1 (generated for xiaomi12lite-turnip)
Version: 1.0.0
Libs: $4
Cflags: $5
EOF
}

SYSLIB="$ANDROID_SYSTEM_LIB64"
NDKLIB="$NDK_PREBUILT/sysroot/usr/lib/aarch64-linux-android/$API"

# Build a link-time shim for libhardware (private platform library): keeps the
# final .so loadable in app namespaces, see src/compat/hw_get_module_shim.c.
SUPPORT="$ROOT/build-support"
mkdir -p "$SUPPORT"
"$TOOLBIN/${TARGET}-clang" -O2 -fPIC -I"$HEADERS" \
  -c "$ROOT/src/compat/hw_get_module_shim.c" -o "$SUPPORT/hw_get_module_shim.o"
llvm-ar rcs "$SUPPORT/libhardware.a" "$SUPPORT/hw_get_module_shim.o"

gen_pc cutils   "$SYSLIB"  "$HEADERS" "-L$SYSLIB -lcutils"  "-I$HEADERS"
gen_pc hardware "$SUPPORT" "$HEADERS" "-L$SUPPORT -lhardware" "-I$HEADERS"
gen_pc log      "$NDKLIB"  "$NDK_PREBUILT/sysroot/usr/include" "-L$NDKLIB -llog" ""
gen_pc sync     "$SYSLIB"  "$HEADERS" "-L$SYSLIB -lsync"  "-I$HEADERS"
gen_pc nativewindow "$SYSLIB" "$HEADERS" "-L$SYSLIB -lnativewindow" "-I$HEADERS"
gen_pc zlib     "$NDKLIB"  "$NDK_PREBUILT/sysroot/usr/include" "-L$NDKLIB -lz" ""

# --------------------------------------------------------------- cross file
CROSS="$BUILD/android-aarch64.cross"
mkdir -p "$BUILD"

# PGO flags are applied to every Mesa translation unit and to the shared-object
# link (the runtime must be linked in). Keeping them in the cross file makes the
# generate/use distinction visible in build logs and reproducible.
PGO_CFLAGS=()
PGO_LDFLAGS=()
case "$PGO_MODE" in
  off) ;;
  generate)
    log "PGO: instrumentasi (-fprofile-generate=$PGO_DIR)"
    PGO_CFLAGS+=("-fprofile-generate=$PGO_DIR")
    PGO_LDFLAGS+=("-fprofile-generate=$PGO_DIR")
    ;;
  use)
    [ -n "$PGO_PROFILE" ] || die "PGO_MODE=use membutuhkan PGO_PROFILE=/path/merged.profdata"
    [ -s "$PGO_PROFILE" ] || die "Profil PGO tidak ditemukan: $PGO_PROFILE"
    log "PGO: memakai profil $PGO_PROFILE"
    PGO_CFLAGS+=("-fprofile-use=$PGO_PROFILE"
                 "-Wno-profile-instr-out-of-date" "-Wno-profile-instr-unprofiled")
    PGO_LDFLAGS+=("-fprofile-use=$PGO_PROFILE")
    ;;
  *) die "PGO_MODE tidak dikenal: $PGO_MODE (off|generate|use)" ;;
esac
if [ "$EMIT_RELOCS" = "1" ]; then
  log "BOLT: relokasi disertakan (-Wl,--emit-relocs)"
  PGO_LDFLAGS+=("-Wl,--emit-relocs")
fi

meson_array() {
  local s="" a
  for a in "$@"; do s+="${s:+, }'$a'"; done
  printf '[%s]' "$s"
}

C_ARGS=('-O3' '-mcpu=cortex-a78' '-fomit-frame-pointer' '-fno-semantic-interposition' '-fno-plt')
LINK_ARGS=('--target='"$TARGET" '--sysroot='"$NDK_PREBUILT/sysroot" '--rtlib=compiler-rt'
           '-fuse-ld=lld' '-Wl,-z,max-page-size=16384' '-Wl,--build-id=sha1')

cat > "$CROSS" <<EOF
# Generated by scripts/build.sh — do not edit by hand.
[binaries]
c = '$TOOLBIN/${TARGET}-clang'
cpp = '$TOOLBIN/${TARGET}-clang++'
ar = '/usr/bin/llvm-ar'
strip = '/usr/bin/llvm-strip'
c_ld = 'lld'
cpp_ld = 'lld'
pkg-config = '/usr/bin/pkg-config'

[host_machine]
system = 'android'
cpu_family = 'aarch64'
cpu = 'armv8'
endian = 'little'

[properties]
needs_exe_wrapper = true
pkg_config_libdir = '$PKGCONFIG'

[built-in options]
c_args = $(meson_array "${C_ARGS[@]}" "${PGO_CFLAGS[@]}")
cpp_args = $(meson_array "${C_ARGS[@]}" "${PGO_CFLAGS[@]}")
c_link_args = $(meson_array "${LINK_ARGS[@]}" "${PGO_LDFLAGS[@]}")
cpp_link_args = $(meson_array "${LINK_ARGS[@]}" "${PGO_LDFLAGS[@]}" '-static-libstdc++')
EOF

# ------------------------------------------------------------------- meson
if [ -d "$BUILD/meson-private" ]; then
  log "Konfigurasi ulang build"
  MESON_CMD=(meson setup --reconfigure "$BUILD" "$MESA_DIR" --cross-file "$CROSS")
else
  log "Konfigurasi build baru"
  MESON_CMD=(meson setup "$BUILD" "$MESA_DIR" --cross-file "$CROSS")
fi

MESON_CMD+=(
  --buildtype=release
  --strip
  -Dplatforms=android
  -Dplatform-sdk-version="$API"
  -Dvulkan-drivers=freedreno
  -Dgallium-drivers=
  -Dfreedreno-kmds=kgsl
  -Dopengl=false
  -Degl=disabled
  -Dgles1=disabled
  -Dgles2=disabled
  -Dglx=disabled
  -Dgbm=disabled
  -Dllvm=disabled
  -Dlibunwind=disabled
  -Dbuild-tests=false
  -Dtools=
  -Dandroid-libbacktrace=disabled
  -Dandroid-libperfetto=disabled
  -Dandroid-strict=false
  -Dvulkan-beta=false
)

# Mesa upstream blocks LTO by default because it is known to break drivers in
# random ways. Keep the stable path default; opt in only on request.
if [ "${ALLOW_LTO:-0}" = "1" ]; then
  warn "LTO diaktifkan lewat ALLOW_LTO=1 (eksperimental, tidak didukung upstream)"
  MESON_CMD+=(-Db_lto=true -Db_lto_mode=thin -Dallow-broken-lto=true)
fi

export PATH="$TOOLBIN:$PATH"
"${MESON_CMD[@]}" 2>&1 | tee "$LOGS/meson-setup.log"

log "Compile (jobs=$JOBS) — log: $LOGS/build.log"
if ! ninja -C "$BUILD" -j "$JOBS" 2>&1 | tee "$LOGS/build.log"; then
  # Parallel final links can exhaust RAM on a 5 GB phone; serialise the retry.
  warn "Build gagal (kemungkinan OOM saat link), ulangi dengan -j1"
  ninja -C "$BUILD" -j1 2>&1 | tee -a "$LOGS/build.log"
fi

# ---------------------------------------------------------------- artifacts
SO="$(find "$BUILD" -name 'libvulkan_freedreno.so' -type f | head -1)"
[ -n "$SO" ] || die "libvulkan_freedreno.so tidak ditemukan di hasil build"

cp -f "$SO" "$ART/libvulkan_freedreno.so"
# Meson records the device lib directory as a build RPATH; it must not ship.
PATCHELF="$(command -v patchelf || true)"
[ -n "$PATCHELF" ] || die "patchelf tidak ditemukan (apt install patchelf)"
"$PATCHELF" --remove-rpath "$ART/libvulkan_freedreno.so"
if [ "$KEEP_SYMBOLS" = "1" ]; then
  log "Simbol dipertahankan (dibutuhkan BOLT); strip dilakukan setelah BOLT"
else
  STRIP="$(command -v llvm-strip || command -v llvm-strip-18 || command -v strip)"
  "$STRIP" --strip-unneeded "$ART/libvulkan_freedreno.so"
fi

"$ROOT/scripts/verify.sh" "$ART/libvulkan_freedreno.so"

{
  echo "project: xiaomi12lite-turnip"
  echo "device: Xiaomi 12 Lite (taoyao) / Snapdragon 778G / Adreno 642L"
  echo "mesa_version: $MESA_VERSION"
  echo "mesa_commit: $MESA_COMMIT"
  echo "mesa_ref: $MESA_REF"
  echo "ndk: r27c (27.2.12479018)"
  echo "host_clang: $(clang --version | head -1)"
  echo "target: $TARGET"
  echo "platform: android"
  echo "kmd: kgsl"
  echo "buildtype: release (-O3, -mcpu=cortex-a78, no LTO)"
  echo "pgo_mode: $PGO_MODE"
  [ "$PGO_MODE" = "use" ] && echo "pgo_profile_sha256: $(sha256sum "$PGO_PROFILE" | cut -d' ' -f1)"
  echo "emit_relocs: $EMIT_RELOCS"
  echo "built_at_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "sha256: $(sha256sum "$ART/libvulkan_freedreno.so" | cut -d' ' -f1)"
  echo "size: $(stat -c%s "$ART/libvulkan_freedreno.so") bytes"
  echo "install_name: vulkan.adreno.so"
  echo "max_page_size: 16384"
} > "$ART/BUILD_INFO.txt"
( cd "$ART" && sha256sum libvulkan_freedreno.so > SHA256SUMS )

log "Selesai"
cat "$ART/BUILD_INFO.txt"

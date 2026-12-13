# Build guide

## Host requirements

The build host is **aarch64 Linux**. The official Android NDK only ships
`x86_64` host binaries, so this project uses the host clang 18 together with the
NDK's target sysroot, libc++ and clang resource directory. No x86_64 NDK binary
is executed.

Ubuntu 24.04 packages:

```bash
sudo apt install clang-18 lld-18 llvm-18 meson ninja-build pkg-config \
                 glslang-tools spirv-tools patchelf python3 curl unzip zip
```

`/usr/bin/clang` and `/usr/bin/clang++` must be clang 18. `llvm-ar`,
`llvm-strip` and `llvm-readelf` come from `llvm-18`.

## One-time setup

```bash
./scripts/fetch-ndk.sh      # NDK r27c, SHA-1 verified, extracted to toolchains/ndk
./scripts/fetch-headers.sh  # AOSP headers missing from the NDK
```

`fetch-headers.sh` downloads headers from `android.googlesource.com` and applies
three small overlays required by Mesa on Android 16:

* `system/graphics-sw.h` is included by `graphics.h` but is not in the NDK.
* `vndk/hardware_buffer.h` uses `enum ADataSpace` without including
  `<android/data_space.h>`.
* Android's NDK `<android/sync.h>` does not declare `sync_wait()`, while
  `libsync.so` exports it and `tu_knl_kgsl.cc` calls it.

The headers are placed in `src/aosp-headers/`, which is added to the compiler
include path and is not committed to git. They are fetched from AOSP `main`, so
a future upstream header change can require adjusting these overlays; Mesa and
the NDK are pinned, the headers are not.

## Build

```bash
JOBS=4 ./scripts/build.sh
```

`JOBS` defaults to 4. A 5 GB RAM phone should not use more.

The script:

1. Clones Mesa shallow and checks out the pinned commit
   `8314cf0c2f04e05c8fc757abedd54feb815dc768` (override with `MESA_COMMIT=` to
   follow `MESA_REF`, default `main`).
2. Generates clang wrappers for `aarch64-linux-android30`.
3. Builds a small `libhardware.a` shim for `hw_get_module` (see
   [DEVICE.md](DEVICE.md#stock-vulkan-driver-baseline)).
4. Generates `pkg-config` files for `cutils`, `hardware`, `log`, `sync`,
   `nativewindow`, `zlib`.
5. Runs meson, ninja, strips and verifies the HAL.
6. Writes `artifacts/libvulkan_freedreno.so`, `BUILD_INFO.txt` and
   `SHA256SUMS`.

### Patches

`build.sh` treats `src/mesa` as a managed dependency: it resets the tracked
tree to the pinned commit with `git reset --hard`, removes untracked files left
by earlier patch runs with `git clean -fd`, then applies every
`patches/*.patch` in filename order. A patch that does not apply aborts the
build instead of silently producing an unpatched driver.

The three shipped patches are documented in
[../patches/README.md](../patches/README.md):

* `0001` fixes UBWC detection in the fallback gralloc backend on Android 16
  Qualcomm devices, where the legacy `gmsm` private-handle magic is gone.
* `0002` asks Qualcomm gralloc for UBWC-compressed swapchain buffers through
  the `VkAndroidHardwareBufferUsageANDROID` output of
  `vkGetPhysicalDeviceImageFormatProperties2()`.
* `0003` teaches the fallback gralloc backend Qualcomm's private YUV formats
  (for example `0x7FA30C06`, `YCbCr_420_SP_VENUS_UBWC`). A small helper
  `dlopen()`s `libgrallocutils.so`, asks it for the DRM format and plane
  layout, and reports compressed `NV12`; `fdl6_layout_image()` then places the
  UBWC metadata before the data offset that gralloc reports. This is what lets
  hwui stay on its Vulkan pipeline when it samples video frames.

Do not edit `src/mesa` by hand: the next build resets it. Add a patch file
instead.

Mesa options:

```
--buildtype=release --strip
-Dplatforms=android
-Dplatform-sdk-version=30
-Dvulkan-drivers=freedreno
-Dgallium-drivers=
-Dfreedreno-kmds=kgsl
-Dopengl=false -Degl=disabled -Dgles1=disabled -Dgles2=disabled
-Dglx=disabled -Dgbm=disabled
-Dllvm=disabled -Dlibunwind=disabled
-Dbuild-tests=false -Dtools=
-Dandroid-libbacktrace=disabled -Dandroid-libperfetto=disabled
-Dandroid-strict=false
-Dvulkan-beta=false
```

Compiler/linker flags:

```
-O3 -mcpu=cortex-a78 -fomit-frame-pointer -fno-semantic-interposition -fno-plt
--rtlib=compiler-rt -static-libstdc++ -fuse-ld=lld
-Wl,-z,max-page-size=16384 -Wl,--build-id=sha1
```

### Why LTO is off

Mesa's top-level `meson.build` rejects LTO:

```
Building Mesa with LTO is not supported. Please disable LTO for building Mesa.
```

Upstream considers LTO known to break drivers. The stable default is therefore
no LTO. Thin LTO can be requested explicitly:

```bash
ALLOW_LTO=1 ./scripts/build.sh
```

This adds `-Db_lto=true -Db_lto_mode=thin -Dallow-broken-lto=true`. Do not ship
such a build without testing.

## Verify

`build.sh` calls `scripts/verify.sh` automatically. It can be run by hand:

```bash
ANDROID_SYSTEM_LIB64=/mnt/part/system/system/lib64 \
  ./scripts/verify.sh artifacts/libvulkan_freedreno.so
```

Checks:

* ELF64 / AArch64 / shared object.
* Every `PT_LOAD` is 16 KB aligned.
* `DT_NEEDED` is inside the public/LLNDK allow-list and contains no
  `libc++_shared.so`.
* No `RPATH`/`RUNPATH` leaks build-host paths (`patchelf --remove-rpath` is
  applied after linking because Meson records the `-L` directories).
* `HMI` (the `hwvulkan_module_t` instance) is exported.
* No `TEXTREL`.
* Every strong undefined symbol resolves against the device's
  `system/lib64` plus NDK stubs (`libc`, `libm`, `libdl`).

Expected `DT_NEEDED`:

```
libm.so libz.so liblog.so libsync.so libnativewindow.so libdl.so libc.so
```

## Package

```bash
./scripts/package.sh 27.0.0-r1
```

Creates:

```
dist/xiaomi12lite-turnip-v27.0.0-r1-magisk.zip
dist/xiaomi12lite-turnip-v27.0.0-r1-magisk.zip.sha256
```

For emulators, build the adrenotools (ADPKG) package from the same binary:

```bash
./scripts/package-adrenotools.sh 27.0.0-r1
# -> dist/xiaomi12lite-turnip-v27.0.0-r1-adrenotools.zip
```

It is a flat zip with `meta.json` (`schemaVersion` 1, `vendor` `Mesa`,
`driverVersion`/`packageVersion` from the revision, `minApi` 30) and the driver
as `libvulkan_freedreno.so`, exactly what adrenotools expects. `publish.sh`
uploads it next to the Magisk zip when present.

`module.prop` advertises its own version, independent from the zip name: the
name carries a revision (`-rN`) and `versionCode` is `270000 + N`. The revision
lives in `module.revision`; bump it before packaging a build that users should
install, either by editing the file or with `./scripts/bump-revision.sh`.

## PGO and BOLT

The driver can be built with profile-guided optimisation and BOLT layout
optimisation. Both stages need profiles collected on the device GPU; see
[PGO-BOLT.md](PGO-BOLT.md) for the full workflow, the Android userspace setup,
the trainer and the exact commands.

The additional build knobs are:

| variable | values | meaning |
| --- | --- | --- |
| `PGO_MODE` | `off`, `generate`, `use` | instrument, consume a profile, or normal build |
| `PGO_PROFILE` | path | merged `.profdata` for `PGO_MODE=use` |
| `PGO_DIR` | Android path | where the instrumented driver writes `.profraw` (`/data/local/tmp/pgo`) |
| `EMIT_RELOCS` | `0`, `1` | add `-Wl,--emit-relocs`; required for BOLT |
| `KEEP_SYMBOLS` | `0`, `1` | skip `llvm-strip`; required for BOLT |
| `BUILD_DIR` | path | build directory (default `build-android`) |
| `ARTIFACT_DIR` | path | artifact directory (default `artifacts`) |
| `LOGS_DIR` | path | log directory (default `logs`) |

`PGO_MODE=off` is the default, so a plain `scripts/build.sh` produces exactly
the same flags as the stable branch.

The zip contains `module.prop`,
`META-INF/com/google/android/{update-binary,updater-script}` (the Magisk
installer stub; without it the manager aborts with `unzip error`) and
`system/vendor/lib64/hw/vulkan.adreno.so`. It deliberately contains no
`post-fs-data.sh`: the module must not override `debug.hwui.renderer`, because
the driver imports the private video formats itself (patch `0003`).

## Environment variables

| Variable | Default | Purpose |
|---|---|---|
| `JOBS` | `4` | ninja parallelism |
| `API` | `30` | Android API level / target triple |
| `MESA_REF` | `main` | Mesa branch to clone |
| `MESA_COMMIT` | pinned `8314cf0…` | commit to build; empty = branch HEAD |
| `MESA_DIR` | `src/mesa` | Mesa source directory |
| `NDK` | `toolchains/ndk` | NDK root |
| `ANDROID_SYSTEM_LIB64` | auto-detect | system `lib64` used for linking/verification |
| `ALLOW_LTO` | `0` | enable experimental thin LTO |

## Troubleshooting

**`Dependency lookup for cutils with method 'pkg-config' failed`**
The cross file must contain `pkg-config = '/usr/bin/pkg-config'`. This is
generated by `build.sh`; do not edit the cross file by hand.

**`fatal error: 'graphics-sw.h' file not found`**
Re-run `./scripts/fetch-headers.sh`. It also fixes the other AOSP header
overlays.

**`use of undeclared identifier 'sync_wait'`**
The compatibility header in `src/aosp-headers/android/sync.h` was not generated.
Re-run `fetch-headers.sh` and rebuild from a clean build directory.

**`undefined symbol: AHardwareBuffer_getNativeHandle`**
`nativewindow` must link against the device's real `libnativewindow.so`
(API 26+), not the NDK stub. `build.sh` points the generated `.pc` at
`ANDROID_SYSTEM_LIB64`.

**`-lgcc: not found`**
Add `--rtlib=compiler-rt` to the link arguments. The generated cross file
already does this.

**Out of memory / killed compiler**
Lower `JOBS` (2 or 3) and close other apps. The device has 5 GB of RAM and an
8 GB zram swap.

**`ninja: build stopped` after changing headers**
The headers are outside the meson source directory; do a clean configure:

```bash
rm -rf build-android && ./scripts/build.sh
```

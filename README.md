# xiaomi12lite-turnip

Mesa **Turnip** (freedreno Vulkan) built for the **Xiaomi 12 Lite** (`taoyao`,
Snapdragon 778G / Adreno 642L), targeting **Android arm64 with KGSL**.

The output is a drop-in replacement for the stock vendor HAL:

```
/vendor/lib64/hw/vulkan.adreno.so
```

Built from Mesa `main` (`27.0.0-devel`) with `-O3 -mcpu=cortex-a78`, thin
`libc++`, 16 KB page alignment and no dependency on `libc++_shared.so`.

> **Status:** the build is scripted (Mesa and NDK inputs pinned) and verified
> statically (ELF ABI, HAL entry point, DT_NEEDED, undefined-symbol resolution,
> 16 KB alignment). It has not yet been validated inside a running Android
> compositor on this exact unit. Keep the stock driver accessible so you can
> roll back (see [docs/INSTALL.md](docs/INSTALL.md)).

## Device

| | |
|---|---|
| Model | Xiaomi 12 Lite (`taoyao` / `taoyaogl`) |
| SoC | Qualcomm Snapdragon 778G (SM7325) |
| CPU | 4× Cortex-A78 @ 2.4 GHz + 4× Cortex-A55 @ 1.8 GHz |
| GPU | Adreno 642L (a642l), 315 / 450 / 550 MHz |
| OS | Android 16 (SDK 36), kernel 5.4 |
| KMD | KGSL (`/dev/kgsl-3d0`), also exposes msm DRM render node |

The vendor HAL is selected through `ro.hardware.vulkan=adreno`, so the module
installs as `vulkan.adreno.so`.

## Features

* Mesa Turnip Vulkan driver, freedreno + KGSL backend.
* Built for `aarch64-linux-android30`, runs on Android 10+.
* Tuned for the A78/A55 cluster (`-mcpu=cortex-a78`), `-O3`, `-fno-plt`,
  `-fno-semantic-interposition`, `-fomit-frame-pointer`.
* Static libc++ (`libc++_shared.so` is **not** required).
* 16 KB page-size compatible (`-Wl,-z,max-page-size=16384`).
* Android WSI + gralloc support. `libhardware` is resolved lazily through a
  small shim, so the same `.so` can also be loaded by emulator frontends
  without pulling in a private platform library.
* UBWC-aware on modern Qualcomm gralloc: compressed swapchain allocations are
  requested from QTI gralloc and the private handle is decoded correctly even
  though Android 16 no longer writes the legacy `gmsm` magic. This avoids the
  linear-buffer fallback and its bandwidth cost / distorted output.
* Imports Qualcomm-private YUV buffers (`0x7FA30C06` /
  `YCbCr_420_SP_VENUS_UBWC` and friends) through `libgrallocutils.so`, so hwui
  can keep rendering video frames on Vulkan instead of aborting.
* Only public/LLNDK platform libraries are listed in `DT_NEEDED`:
  `libc`, `libm`, `libdl`, `liblog`, `libz`, `libsync`, `libnativewindow`.

## Quick start

```bash
# 1. Toolchain + AOSP headers (NDK r27c is ~634 MB)
./scripts/fetch-ndk.sh
./scripts/fetch-headers.sh

# 2. Build (5 GB RAM device: keep -j4)
JOBS=4 ./scripts/build.sh

# 3. Verify and package as a Magisk module
#    r1 is the first release of the PGO+BOLT line; versionCode is 270001, so
#    Magisk treats it as its own line rather than an upgrade of r3.
./scripts/package.sh 27.0.0-r1
# -> dist/xiaomi12lite-turnip-v27.0.0-r1-magisk.zip

# 4. Optional: driver package for emulators using adrenotools
./scripts/package-adrenotools.sh 27.0.0-r1
# -> dist/xiaomi12lite-turnip-v27.0.0-r1-adrenotools.zip
```

The build needs an **aarch64 Linux host** with clang 18, `ld.lld`, meson,
ninja, `glslang-tools`, `spirv-tools` and `pkg-config`. The official NDK only
ships x86_64 host binaries, so the build uses the host clang with the NDK
sysroot/libc++/resource directory instead of executing NDK tools. See
[docs/BUILD.md](docs/BUILD.md) for details and troubleshooting.

To publish the source and the packaged module to GitHub:

```bash
GITHUB_TOKEN=ghp_xxx ./scripts/publish.sh
```

The token is read from the environment only; it is not written to
`.git/config` or to disk.

## Repository layout

```
scripts/
  fetch-ndk.sh       download + verify NDK r27c
  fetch-headers.sh   fetch the AOSP headers missing from the NDK
  build.sh           cross-file generation, meson setup, ninja, artifacts
  verify.sh          ELF/ABI/dependency/alignment checks
  package.sh         Magisk module + sha256
  package-adrenotools.sh  adrenotools (emulator) driver package
  bump-revision.sh   increment the module revision (rN) for a new build
  publish.sh         create the GitHub repo, push, optional release asset
  pgo-merge.sh       merge *.profraw from the instrumented driver
  perf-record.sh     record the BOLT profile, with build-id verification
  bolt.sh            apply llvm-bolt and check the resulting layout
  finalize-bolt.sh   strip, re-check, verify, update BUILD_INFO
  check-elf-layout.sh  program-header congruence guard for BOLT output
tools/
  turnip-train.c     Vulkan training workload (GPU-verified)
  shaders/           GLSL sources + embedded SPIR-V header
  build-train.sh     cross-compile the trainer for Android aarch64
  bench-drivers.sh   interleaved A/B timing of driver builds
  turnip-smoke.c     minimal HAL smoke test
src/compat/
  hw_get_module_shim.c   lazy libhardware resolver for app-namespace loading
patches/
  0001-...patch         modern Qualcomm UBWC detection without the gmsm magic
  0002-...patch         request UBWC-compressed swapchain buffers
  0003-...patch         import Qualcomm-private YUV buffers (video/camera)
docs/
  DEVICE.md          verified device facts and stock-driver analysis
  BUILD.md           build environment, flags, internals
  PGO-BOLT.md        PGO + BOLT pipeline and the aarch64 constraints
  INSTALL.md         Magisk/manual install, rollback, verification
```

Mesa itself, the NDK and the fetched AOSP headers are ignored by git and
recreated by the scripts.

## Performance notes

* **LTO is disabled by default.** Mesa upstream refuses LTO because it is known
  to miscompile drivers. `ALLOW_LTO=1` enables thin LTO with
  `-Dallow-broken-lto=true`; treat it as experimental.
* The driver is built as a release target with `-O3` and `-mcpu=cortex-a78`.
  There is no runtime CPU dispatch: the binary is tuned for this phone.
* Swapchain buffers are allocated as UBWC-compressed on Qualcomm gralloc (see
  [patches/README.md](patches/README.md)). This is the main memory-bandwidth
  win on Adreno and is what the stock driver does.
* `-Dandroid-strict=false` keeps the full extension set exposed by Mesa instead
  of limiting it to the Android-required allow-list.
* **PGO + BOLT (27.0.0-r1).** The driver is compiled with LLVM PGO from counts
  collected on this phone's Adreno 642L, then laid out with BOLT using a `perf`
  profile of that same binary: 427 functions have a non-empty profile and the
  block layout of 147 functions was reordered. ARM has no LBR, so function and
  block order come from sampled instruction counts (`exec-count`, `normal`), not
  from branch edges; see [docs/PGO-BOLT.md](docs/PGO-BOLT.md). Timing the
  trainer with `tools/bench-drivers.sh` stayed inside run-to-run noise, so this
  release does not claim a speedup - only that the layout is profile-driven.

## Install

Use the Magisk module (recommended) or replace the vendor file manually:

```bash
adb push dist/xiaomi12lite-turnip-v27.0.0-r1-magisk.zip /sdcard/
# install from the Magisk app, then reboot
```

The module does not touch the system renderer. hwui keeps whichever pipeline
the ROM selected. Turnip can import the Qualcomm-private YUV formats that the
video decoder and camera produce (for example `0x7FA30C06`,
`YCbCr_420_SP_VENUS_UBWC`), so social and video apps no longer abort with
`Invalid GrBackendFormat` when hwui runs on Vulkan. See
[patches/README.md](patches/README.md) and the troubleshooting section of
[docs/INSTALL.md](docs/INSTALL.md).

For emulators that support custom Vulkan drivers through
[adrenotools](https://github.com/bylaws/adrenotools) (Winlator, and other
frontends with a "GPU driver" picker), install
`xiaomi12lite-turnip-v27.0.0-r1-adrenotools.zip` instead. It contains
`meta.json` and `libvulkan_freedreno.so`, needs no Magisk and only affects the
emulator process (Android 11 / API 30 or newer).

Manual installation and rollback instructions are in
[docs/INSTALL.md](docs/INSTALL.md).

## License

The build scripts and documentation in this repository are MIT licensed (see
[LICENSE](LICENSE)). Mesa is also MIT licensed; the generated driver contains
Mesa code, LLVM libc++/compiler-rt and Android headers. See [NOTICE](NOTICE)
and [LICENSES/](LICENSES/) for the full attribution.

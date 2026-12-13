# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [27.0.0-r1] - 2026-12-12

First profile-guided build. The driver is compiled with LLVM PGO using counts
collected on this phone's Adreno 642L, then laid out with BOLT using a `perf`
profile recorded from that optimized binary. Nothing is synthetic: every
profile comes from running the trainer on the real KGSL device.

### Added

* `PGO_MODE=generate|use`, `PGO_PROFILE`, `PGO_DIR`, `EMIT_RELOCS` and
  `KEEP_SYMBOLS` in `scripts/build.sh`, plus `BUILD_DIR`, `ARTIFACT_DIR` and
  `LOGS_DIR` so several build stages can coexist. A plain build is unchanged.
* `tools/turnip-train.c` + `tools/shaders/`: a Vulkan training workload that
  creates 14 pipelines per iteration, draws indexed quads with MSAA and depth
  state, samples textures, runs storage-buffer and storage-image compute with
  shared-memory reduction and atomics, and verifies every result on the CPU.
  A profile is only accepted if the run prints `verification: ok`.
* `scripts/pgo-merge.sh`, `scripts/perf-record.sh`, `scripts/bolt.sh`,
  `scripts/finalize-bolt.sh` and `scripts/check-elf-layout.sh`, plus
  `tools/bench-drivers.sh` for repeatable A/B timing.
* `docs/PGO-BOLT.md`: chroot setup, training, profile merge, perf recording,
  BOLT invocation and the aarch64-specific constraints.

### Changed

* `scripts/build.sh` now runs `git clean -fd` on the Mesa tree before applying
  patches. Patch 0003 adds a file, and `git reset --hard` alone left it behind,
  which made a rebuild fail with "already exists in working directory".
* `BUILD_INFO.txt` records `pgo_mode`, `pgo_profile_sha256` and `emit_relocs`;
  `finalize-bolt.sh` appends the BOLT revision, the `perf` profile hash and the
  sample count.

### Build provenance

* Instrumented driver: `-fprofile-generate=/data/local/tmp/pgo`, trainer run on
  the Adreno 642L with `MESA_SHADER_CACHE_DISABLE=true`.
* Merged profile: 7,688 functions, 2,017,384 bytes,
  sha256 `b5f69f90be8f86df71d95598342178823c45243e38539d53a6c90f361bea53f8`.
* PGO driver: `-fprofile-use`, `--emit-relocs`, symbols kept,
  sha256 `24f9c3bb0692f6e959ba1ad9c7905a9704fc67f0c1fa2049a86a9bc97693ae9c`.
* BOLT profile: 92K `cycles:u` samples at 4 kHz recorded with `perf` 6.8 while
  the trainer ran against that exact PGO binary; build-id matched,
  sha256 `4efca596645a4b20493c27fabab6f9ef3ab32774108b1329b840c72f6625c3df`.
* BOLT `d8003a456d14a3deb8054cdaa529ffbf02d9b262`: 427 functions with
  non-empty profile, block layout of 147 functions reordered, hot text
  0xa00000-0xaa3490.
* Final artifact: sha256 `ee8c3caa364b1e93be99435f36637269a1c3e172cd87c79008fcc6f133cdcfef`,
  14,913,928 bytes.

### Notes

* ARM has no LBR, so the `perf` profile has sampled IPs but no branch stacks.
  The build therefore uses `-reorder-functions=exec-count` (sample sums) and
  `-reorder-blocks=normal` (block counts from sampled IPs); `hfsort`, `ext-tsp`
  and `profile2` splitting are not used and no LBR-based gain is claimed.
* BOLT's rewritten hot segment only survives `llvm-strip` with
  `--use-gnu-stack`. Without it, strip moves the segment without updating
  `p_offset` and Android's linker rejects the file with `missing PT_DYNAMIC`.
  `scripts/check-elf-layout.sh` now gates every BOLT output.

## [27.0.0-r3] - 2026-12-12

First public r3 build: Mesa-aligned versioning, an adrenotools package for
emulators, and the video/YUV driver fix. This release supersedes the withdrawn
1.0.3 build.

### Added

* `scripts/package-adrenotools.sh` builds an adrenotools driver package
  (`Android Driver Package`: `meta.json` + `libvulkan_freedreno.so`), so the
  same build works in Winlator and other emulators without Magisk.
  `publish.sh` uploads it next to the Magisk zip.
* `module.revision` plus `scripts/bump-revision.sh`: every packaged build gets
  the next revision (`-rN`) and `versionCode = 270000 + N`.

### Fixed

* **`Invalid GrBackendFormat ... AHardwareBuffer_Format==2141391878` abort**
  when hwui, on its Vulkan pipeline, samples a hardware decoded video frame.
  `0x7FA30C06` is Qualcomm's private `YCbCr_420_SP_VENUS_UBWC` format, which
  has no public DRM fourcc, so `vkGetAndroidHardwareBufferPropertiesANDROID()`
  failed and Skia could not build a backend format.
  * New `u_gralloc` helper (`u_gralloc_qti.c`) loads Qualcomm's
    `libgrallocutils.so` at runtime and asks it for the DRM format and plane
    layout of private YUV buffers; they are reported as compressed `NV12`.
  * `fdl6_layout_image()` can interpret an explicit plane offset as the start
    of the compressed pixel data and place the UBWC metadata in front of it.
  * UBWC compression is no longer requested for YUV/planar formats, so video
    buffers keep their public format unless the producer makes them private.
  * Every step fails softly; public formats behave exactly as before.

### Changed

* `module.prop` is now **Turnip Vulkan Driver 27.0.0-r3 for Xiaomi 12 Lite**
  (author **Brunch**), `version=27.0.0-r3`, `versionCode=270003`. The `id`
  stays `xiaomi12lite_turnip`, so this is a normal in-place update.
* Release tags follow the module version (`v27.0.0-r3`); the older `v1.0.3`
  release was withdrawn, `v1.0.1` stays for history.
* The Magisk module no longer ships `post-fs-data.sh` and never overrides
  `debug.hwui.renderer`; `package.sh` refuses a zip that reintroduces the
  override.

## [1.0.3] - 2026-12-12

Fixes the video / social app abort in the driver instead of hiding it behind a
renderer override. **The module no longer sets `debug.hwui.renderer`.**

### Fixed

* **`Invalid GrBackendFormat ... AHardwareBuffer_Format==2141391878` abort**
  when hwui (on its Vulkan pipeline) samples a hardware decoded video frame.
  `0x7FA30C06` is Qualcomm's private `YCbCr_420_SP_VENUS_UBWC` format, which
  has no public DRM fourcc, so `vkGetAndroidHardwareBufferPropertiesANDROID()`
  failed and Skia could not build a backend format.
  * New `u_gralloc` backend helper (`u_gralloc_qti.c`) loads Qualcomm's
    `libgrallocutils.so` at runtime and asks it for the DRM format and plane
    layout of private YUV buffers. It reports them as compressed `NV12`
    (`DRM_FORMAT_MOD_QCOM_COMPRESSED`), which Turnip can already sample.
  * `fdl6_layout_image()` can now interpret an explicit plane offset as the
    start of the compressed pixel data (gralloc semantics) and place the UBWC
    metadata in front of it, instead of shifting the data.
  * UBWC compression is no longer requested for YUV/planar formats, so video
    buffers keep their public format unless the producer makes them private.
  * Every step fails softly: unknown formats, a missing library or unexpected
    layouts leave the previous behaviour untouched.

### Changed

* `post-fs-data.sh` was removed from the module; the installer now fails if a
  renderer override ever comes back.

## [1.0.1] - 2026-12-12

Packaging fix. The driver binary is unchanged from 1.0.0.

### Fixed

* Magisk rejected the 1.0.0 zip with a bare **unzip error**. The archive had no
  `META-INF/com/google/android/update-binary`, which Magisk reads before it
  unpacks anything, so the module was never installable. The zip now ships the
  standard Magisk installer stub (`update-binary` + `updater-script`).
* `module.prop` `versionCode` is derived from the version string instead of
  being hard-coded to `1`, so the manager can order upgrades.

### Changed

* `scripts/package.sh` now fails if the module archive is missing the installer
  entries, instead of producing a zip that only fails on the device.

## [1.0.0] - 2026-12-12

First public build for the Xiaomi 12 Lite (`taoyao`).

### Added

* Mesa Turnip (`freedreno`) Vulkan HAL for Android arm64 / KGSL, built from
  Mesa `main` at commit `8314cf0c2f04e05c8fc757abedd54feb815dc768`
  (`27.0.0-devel`).
* Device-tuned release build: `-O3`, `-mcpu=cortex-a78`, `-fomit-frame-pointer`,
  `-fno-semantic-interposition`, `-fno-plt`.
* 16 KB page-size compatible binary (`-Wl,-z,max-page-size=16384`).
* Static libc++ and an allow-list of public/LLNDK `DT_NEEDED` libraries.
* Lazy `libhardware` shim so the HAL works in both the Android HAL namespace
  and app namespaces (emulator frontends).
* Qualcomm UBWC support on modern gralloc: compressed swapchain buffers are
  requested through `VkAndroidHardwareBufferUsageANDROID`, and the fallback
  gralloc decodes the `private_handle_t` flags without relying on the removed
  `gmsm` magic (fixes linear/compressed misdetection and distorted output).
* Project patches are applied reproducibly by `scripts/build.sh`; see
  [patches/README.md](patches/README.md).
* Reproducible scripts for NDK r27c, AOSP header overlays, build, static
  verification and Magisk packaging.
* Magisk module replacing `/vendor/lib64/hw/vulkan.adreno.so`.
* Documentation for the device, the build and installation/rollback.

### Build

* NDK r27c (`27.2.12479018`), host clang 18.1.3, API 30 sysroot.
* Artifact: `libvulkan_freedreno.so`; install name `vulkan.adreno.so`.
* LTO remains disabled (Mesa upstream policy); `ALLOW_LTO=1` is opt-in and
  experimental.

### Known limitations

* Not yet validated in a running Android compositor on the target unit.
* Only the KGSL backend is built (Android); the DRM/msm path is not included.
* The Android 16 vendor image has no legacy `hw_get_module("gralloc")` HAL, so
  Turnip's fallback gralloc is used. RGB/RGBA swapchains (including UBWC) work;
  YUV/`lock_ycbcr` external-buffer import is not available. Native video
  playback through SurfaceFlinger is unaffected because it does not go through
  the Vulkan external-memory path.
* `-Dandroid-strict=false` exposes Mesa's full extension set; some extensions
  may be less tested on Android than the required subset.

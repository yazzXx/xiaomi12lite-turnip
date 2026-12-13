# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [27.0.0-r5] - 2026-12-13

Fix for the third report of the same hwui abort: the r4 YV12 fix depended on
one specific vendor call taking one specific branch, and rejected the buffer
when the device did not do so.

### Fixed

* **`Invalid GrBackendFormat. GrBackendApi==1, AHardwareBuffer_Format==842094169`
  abort, still present after r4.** r4 taught the QTI helper about
  `HAL_PIXEL_FORMAT_YV12` and required
  `gralloc::GetBufferLayout()` to report three planes. That only happens when
  the helper takes its explicit `0x32315659` branch, which switches on the
  **private handle's** format word. gralloc keeps an internal format there and
  it need not equal the format `AHardwareBuffer_describe()` reports: when the
  two differ, `GetBufferLayout()` describes the buffer as one or two planes and
  *succeeds*, r4 then rejected it (`num_planes != 3`), and
  `vkGetAndroidHardwareBufferPropertiesANDROID()` returned
  `VK_ERROR_INVALID_EXTERNAL_HANDLE` — the same abort as before.
  * r4 also required `libgrallocutils.so` to be reachable through the
    process's linker namespace. If that `dlopen()` failed, the driver returned
    `-ENOSYS` and the generic fallback could still not use `lock_ycbcr`
    (no gralloc HAL module), so the buffer was rejected again.
  * r5 no longer relies on either condition. YV12 is described by three
    independent layers: (1) `GetBufferLayout()` when it really reports three
    planes, (2) `GetYUVPlaneInfo()` — it does not switch on the handle's format
    word and returns the real Y/Cb/Cr addresses, including interleaved NV12
    detection — and (3) the standard linear YV12 geometry derived from the
    AHardwareBuffer stride and height, which needs no vendor library at all.
    `HAL_PIXEL_FORMAT_YV12` is by definition linear and CPU-lockable, so the
    third layer is a correct last resort rather than a guess.
  * `dlopen()` now retries the absolute paths `/vendor/lib64/` and
    `/odm/lib64/` when the bare-soname lookup fails in the application's
    namespace.
  * One-shot `MESA` log lines (`W`/`I`) now record which layer was used and
    what the vendor helpers returned (`AHB format`, `handle format`, planes,
    strides, offsets, `GetYUVPlaneInfo` return code), so a single `logcat`
    shows the real path on the phone.

### Notes

* Verified in the build chroot against this phone's `libgrallocutils.so`:
  `GetBufferLayout()` reports 3 planes for handle format `0x32315659`, 1 plane
  for RGBA, 2 planes for NV21 (`0x11`) and 2 planes for Venus UBWC
  (`0x7fa30c06`).
* Synthetic `AHardwareBuffer` end-to-end test: the r4 driver returns
  `INVALID_EXTERNAL_HANDLE` for a YV12 AHB whose handle format is RGBA, and
  also when `libgrallocutils.so` cannot be loaded. The r5 driver returns
  `VK_SUCCESS` with `VK_FORMAT_G8_B8_R8_3PLANE_420_UNORM` in both cases, and
  when the vendor library reports an interleaved layout it describes the
  buffer as `VK_FORMAT_G8_B8R8_2PLANE_420_UNORM` instead.
* The r3 Venus/UBWC video path is unchanged: it still succeeds when
  `libgrallocutils.so` is available and is still rejected when it is not.
* Still not verified on the phone itself: the build host has no app process
  and no logcat. If the abort survives r5, captured `MESA`/`HWUI` logcat
  lines from the crash are needed to identify the remaining condition.

### Changed

* `module.prop` is **Turnip Vulkan Driver 27.0.0-r5 for Xiaomi 12 Lite**
  (author **Brunch**), `version=27.0.0-r5`, `versionCode=270005`. The module
  `id` stays `xiaomi12lite_turnip`, so r5 is a normal in-place update over r4.

## [27.0.0-r4] - 2026-12-13

Fix for the second hwui abort reported against r3: the public legacy planar
YV12 format, used for software-decoded and some camera video buffers.

### Fixed

* **`Invalid GrBackendFormat. GrBackendApi==1, AHardwareBuffer_Format==842094169`
  abort** when hwui samples a YV12 AHardwareBuffer. `842094169` is
  `0x32315659`, the public `HAL_PIXEL_FORMAT_YV12`.
  * Root cause: this device exposes no legacy gralloc HAL module.
    `hw_get_module("gralloc")` resolves to the AOSP `gralloc.default.so` stub,
    whose `lock_ycbcr` is `NULL`, and the generic `u_gralloc` fallback backend
    can only describe planar YUV through `lock_ycbcr`. Importing a YV12 buffer
    therefore failed inside `vkGetAndroidHardwareBufferPropertiesANDROID()`,
    which returned `VK_ERROR_INVALID_EXTERNAL_HANDLE`. Skia turns that into an
    empty `GrBackendFormat` and hwui aborts.
  * Patch `0004` teaches the existing QTI helper (`u_gralloc_qti.c`) about
    `HAL_PIXEL_FORMAT_YV12`. The format is mapped to `DRM_FORMAT_YVU420` and
    the layout comes from Qualcomm's `libgrallocutils.so`:
    `gralloc::GetBufferLayout()` has an explicit `0x32315659` branch that
    reports the Y, V and U planes of the single dma-buf as three linear
    planes. No `lock_ycbcr` call, no binder and no mapper service are needed.
  * The r3 Venus/UBWC video path is unchanged, and the new branch fails softly
    back to the generic backend if the vendor helper rejects a handle.

### Notes

* Validated against the vendor library from this phone: a YV12 handle is
  reported as `fourcc=0x32315659`, linear modifier, three planes
  (1920x1080 Y at offset 0, 960x540 V at 2073600, 960x540 U at 2592000), and
  the rebuilt driver still prints `verification: ok` in the GPU trainer.
  The build chroot has no Android services, so a live `AHardwareBuffer`
  allocation and the hwui path itself cannot be exercised there.

### Changed

* `scripts/build.sh` now runs `git clean -fd` on the Mesa tree before applying
  the patches. Patch `0003` adds a file, so a build started after a manual or
  interrupted run used to abort with "already exists in working directory".
* `module.prop` is **Turnip Vulkan Driver 27.0.0-r4 for Xiaomi 12 Lite**
  (author **Brunch**), `version=27.0.0-r4`, `versionCode=270004`. The `id`
  stays `xiaomi12lite_turnip`, so this is a normal in-place update over r3.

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

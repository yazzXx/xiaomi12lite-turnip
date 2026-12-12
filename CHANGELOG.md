# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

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
* `-Dandroid-strict=false` exposes Mesa's full extension set; some extensions
  may be less tested on Android than the required subset.

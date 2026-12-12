# Device notes — Xiaomi 12 Lite (`taoyao`)

All facts below were read from the device itself. Mount points and commands are
the ones used while developing this build; they are not required to install the
driver.

## Hardware

| Item | Value |
|---|---|
| Marketing name | Xiaomi 12 Lite |
| Codename | `taoyao` (global variant `taoyaogl`) |
| Device-tree model | `taoyao based Qualcomm Technologies, Inc. Yupik IDP + PM7250B` |
| SoC | Qualcomm Snapdragon 778G (SM7325, "Yupik") |
| CPU | 4× Cortex-A78 @ 2.4 GHz, 4× Cortex-A55 @ 1.8 GHz |
| GPU | Adreno 642L (`a642l`) |
| GPU frequencies | 315 MHz / 450 MHz / 550 MHz |
| RAM | 5.0 GiB usable, 8 GiB zram |
| Display driver | msm DRM (`/dev/dri/card0`, `/dev/dri/renderD128`) |
| Compute driver | KGSL (`/dev/kgsl-3d0`) |

Android exposes both an msm DRM render node and KGSL. **Android Vulkan drivers
use KGSL**, so this build selects `-Dfreedreno-kmds=kgsl`. The DRM/msm backend
is a Linux path and is intentionally not built here.

## Software

| Item | Value |
|---|---|
| Android version | 16 (SDK 36) |
| Kernel | 5.4 (`Arunika`, custom) |
| Userspace used during the build | Ubuntu 24.04 aarch64 rootfs on the phone |
| HAL module id | `vulkan` |
| HAL variant property | `ro.hardware.vulkan=adreno` |
| Vendor board prop | `ro.product.board=taoyao`, `ro.board.platform=lahaina` |

`ro.hardware.vulkan=adreno` is why the module must be installed as
`vulkan.adreno.so`: Android's `hw_get_module("vulkan", ...)` resolves the
variant from that property before falling back to `vulkan.default.so`.

The vendor `ro.board.platform` value (`lahaina`) does not match the SM7325
family name; it is a vendor prop and is not used by this build.

## Reading the stock partitions

The root filesystem used for development mounts the Android partitions
read-only:

```bash
/mnt/part/system   -> Android /system
/mnt/part/vendor   -> Android /vendor
```

On this unit the partitions are device-mapper devices. If the mount is missing,
the dm node can be recreated with the major/minor reported by
`/proc/partitions`:

```bash
mknod /dev/dm-N b 253 N
```

## Stock Vulkan driver (baseline)

| Item | Value |
|---|---|
| Path | `/vendor/lib64/hw/vulkan.adreno.so` |
| Size | 2,232,960 bytes |
| Format | ELF64 AArch64 shared object |
| SHA-256 | `7d78c17c97c2e49d2b0cbc9046f04fb8d77e928445ce9f58e9c12b74888186ae` |
| Distinct strings | 1,747 |

Stock `DT_NEEDED` (abridged):

```
libadreno_utils.so  libgsl.so  libz.so  liblog.so  libllvm-glnext.so
libcutils.so  libhardware.so  libnativewindow.so  libc++.so  libc.so  libm.so  libdl.so
```

Two observations drove build decisions:

1. The stock driver links `libhardware.so` and `libcutils.so` directly. HALs
   loaded through `hw_get_module()` live in the `sphal` linker namespace, which
   can see those platform libraries. Direct linking is therefore valid for a
   HAL.
2. Emulator frontends (Winlator and similar) load Turnip outside the HAL
   namespace, where `libhardware.so` is not available. To keep one binary usable
   in both places, `src/compat/hw_get_module_shim.c` resolves `hw_get_module`
   lazily with `dlopen()`. If the library is unavailable, Mesa's `u_gralloc`
   simply falls back to an error instead of preventing the driver from loading.

## Public / LLNDK libraries on this unit

```
public.libraries.txt: liblog.so libnativewindow.so libsync.so libz.so
llndk.libraries.txt: libnativewindow.so libsync.so
```

The final driver only depends on libraries from this set (plus `libc`, `libm`
and `libdl`), so it can be loaded by app processes as well as by the Android
Vulkan loader.

## Verified hardware paths

```bash
cat /proc/device-tree/model
# taoyao based Qualcomm Technologies, Inc. Yupik IDP + PM7250B

ls /dev/kgsl-3d0 /dev/dri/renderD128
cat /sys/class/kgsl/kgsl-3d0/devfreq/available_frequencies
# 315000000 450000000 550000000
```

# Install / rollback

Three installation paths are provided. **Magisk is strongly recommended** for
the device: it keeps the stock file intact and makes rollback a single reboot.
Emulators use the adrenotools package instead and do not need root.

## Option A — Magisk module (recommended)

1. Build or download `xiaomi12lite-turnip-v27.0.0-r3-magisk.zip` from the
   [releases page](https://github.com/yazzXx/xiaomi12lite-turnip/releases).
2. Open the Magisk app → **Modules** → **Install from storage**.
3. Select the zip, let Magisk install it, then **reboot**.
4. Verify (see below).

The module id is `xiaomi12lite_turnip` and it overlays:

```
/vendor/lib64/hw/vulkan.adreno.so
```

The overlay is path-based, so the file keeps the SELinux label
`u:object_r:same_process_hal_file:s0`, which is required for app processes to
map the driver.

### Uninstall / rollback

* Magisk app → Modules → remove **Turnip Vulkan Driver** → reboot.
* Or, from a root shell / recovery:

  ```bash
  touch /data/adb/modules/xiaomi12lite_turnip/disable
  # or
  rm -rf /data/adb/modules/xiaomi12lite_turnip
  ```

  then reboot. The stock `/vendor` file was never modified.

If the device does not boot after installing, Magisk's **safe mode** can be
entered by holding Volume Down during boot; disable the module there.

## Option B — emulator / adrenotools (no root)

Emulators that support custom Vulkan drivers through
[adrenotools](https://github.com/bylaws/adrenotools) can load this build without
touching the system.

1. Download `xiaomi12lite-turnip-v27.0.0-r3-adrenotools.zip` from the
   [releases page](https://github.com/yazzXx/xiaomi12lite-turnip/releases).
2. Add it as a custom driver in the emulator's GPU driver settings (the exact
   menu name depends on the app: "Install driver", "Add driver", "GPU driver"
   ...).
3. Select **Turnip Vulkan Driver 27.0.0-r3** and restart the emulator.

The package contains `meta.json` and `libvulkan_freedreno.so`; adrenotools loads
it only inside the emulator process. It requires Android 11 (API 30) or newer.
The driver dlopen()s vendor gralloc helpers when present, so private video
formats work on the phone and are simply skipped inside an emulator.

## Option C — manual replacement (root)

Only do this if you have a working backup and a way to restore it (custom
recovery or a second root shell).

```bash
adb root
adb remount                     # or: adb shell mount -o rw,remount /vendor

# Back up the stock driver first
adb pull /vendor/lib64/hw/vulkan.adreno.so ./vulkan.adreno.stock.so

adb push vulkan.adreno.so /vendor/lib64/hw/vulkan.adreno.so
adb shell chmod 0644 /vendor/lib64/hw/vulkan.adreno.so
adb shell restorecon -v /vendor/lib64/hw/vulkan.adreno.so

adb reboot
```

`adb remount` on a dynamic-partition device may require
`adb disable-verity` + one reboot first. If `/vendor` cannot be made writable,
use the Magisk path.

### Rollback (manual)

```bash
adb root
adb remount
adb push vulkan.adreno.stock.so /vendor/lib64/hw/vulkan.adreno.so
adb shell chmod 0644 /vendor/lib64/hw/vulkan.adreno.so
adb shell restorecon -v /vendor/lib64/hw/vulkan.adreno.so
adb reboot
```

## Verify the driver

```bash
# 1. The module must be visible and selected
adb shell getprop ro.hardware.vulkan     # adreno
adb shell sha256sum /vendor/lib64/hw/vulkan.adreno.so
```

The SHA-256 must match the one in the release (`*.zip.sha256` or
`artifacts/SHA256SUMS`).

Android ships a small Vulkan JSON dump command on recent releases:

```bash
adb shell cmd gpu vkjson | head -40
```

Look for the physical device and a Turnip/Mesa driver version. If the command
is unavailable, test with a Vulkan application or game and inspect logcat:

```bash
adb logcat -c
# launch the Vulkan app
adb logcat -d | grep -iE 'vulkan|turnip|freedreno|adreno|kgsl'
```

Useful extra checks:

```bash
adb shell dumpsys SurfaceFlinger | grep -i -A2 vulkan
adb shell dmesg | grep -i kgsl | tail -20
```

## Troubleshooting

**The Magisk app says `unzip error` when installing the module**
The archive is not a valid Magisk module. Release **1.0.0** of this project had
no `META-INF/com/google/android/update-binary`, so Magisk refused it before
unpacking; this was fixed in **1.0.1**. Download the latest zip from the
[releases page](https://github.com/yazzXx/xiaomi12lite-turnip/releases) and do
not rename or re-zip it. Check an archive locally with:

```bash
unzip -l xiaomi12lite-turnip-v27.0.0-r3-magisk.zip | grep META-INF/com/google/android
```

**Social/video apps abort with `Invalid GrBackendFormat`, `AHardwareBuffer_Format==2141391878`**
`0x7FA30C06` is Qualcomm's private `YCbCr_420_SP_VENUS_UBWC` video format.
The video decoder hands such buffers to the GPU, and hwui's Vulkan pipeline asks
Skia for a backend format. Earlier releases could not describe that format
(Turnip has no vendor gralloc backend on this device), so Skia got none and
aborted the app process.

This build fixes it in the driver itself. Turnip imports the buffer by
asking Qualcomm's own `libgrallocutils.so` for the DRM format and plane layout
and treats it as compressed `NV12`. No renderer override is involved: hwui
keeps using Vulkan, and all apps keep the ROM's selected pipeline.

If you still see this abort on the current build, the ROM is probably using a
different private format. Collect the full `logcat` and the graphics buffer
listing, then open an issue:

```bash
adb logcat -d > logcat.txt
adb shell dumpsys SurfaceFlinger > surfaceflinger.txt
```

As a temporary fallback you can force hwui onto OpenGL without changing the
module. The property is not persistent, so a reboot restores the default:

```bash
adb shell setprop debug.hwui.renderer skiagl
adb shell am force-stop com.ss.android.ugc.trill
```

A new app process reads the property; already-running processes keep the
pipeline they started with.

**App crashes or reports `VK_ERROR_INITIALIZATION_FAILED`**
Collect `logcat` around the crash. The most common causes are a wrong SELinux
label (run `restorecon`), a missing 16 KB alignment (this build is aligned), or
an unsupported extension requested by the app.

**`cmd gpu vkjson` shows the stock Adreno driver**
The module is not mounted. Check `Magisk → Modules`, reboot, and confirm the
file hash. Some apps bundle their own Vulkan loader/driver; they are unaffected
by this module.

**Bootloop**
Boot Magisk safe mode (hold Volume Down), disable the module, reboot. The stock
driver is untouched by the Magisk path.

**Performance is worse than stock**
Turnip is a different compiler and driver. Compare with GPU profiling rather
than synthetic CPU benchmarks. Try the stock driver again by disabling the
module to confirm the difference is driver-related.

**A specific game does not start**
Capture `logcat` and open an issue with the device build, Mesa commit (see
`artifacts/BUILD_INFO.txt`) and the app package name.

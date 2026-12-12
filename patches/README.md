# Patches applied to Mesa

`scripts/build.sh` resets the Mesa checkout to the pinned commit and applies
every `*.patch` file in this directory (in filename order) before configuring
the build. This keeps the pinned Mesa tree reproducible and makes the local
changes visible instead of hiding them inside a dirty source directory.

The patches are intentionally small and self-contained. Each one carries its
own explanation in the commit-style header.

## `0001-u_gralloc-detect-ubwc-without-gmsm-magic.patch`

Modern Qualcomm gralloc (Android 16, QTI mapper 4.x) no longer writes the
legacy `'gmsm'` magic into the `private_handle_t` int area. Mesa's fallback
gralloc used that magic to decide whether it was allowed to read the UBWC flag,
so UBWC buffers were classified as linear and the display showed severe
distortion (horizontal lines / green screen).

The patch keeps the `numInts >= 2` bounds check and reads the UBWC flag from
the flag word directly. The handle layout itself is unchanged:

```
native_handle_t: version, numFds, numInts, data[]
data[0..numFds-1] = fds
data[numFds + 0]  = magic
data[numFds + 1]  = flags   (bit 27 == PRIV_FLAGS_UBWC_ALIGNED)
```

The flag values come from Qualcomm's `private_handle_t` (`gr_priv_handle.h`);
`0x08000000` is `PRIV_FLAGS_UBWC_ALIGNED`. Verified against the
`libgrallocutils.so` field offsets on the device (`width` at int index 4,
`format` at int index 8, flags at int index 3 with two fds).

This is the same workaround used by several downstream Turnip builds
(`whitebelyash/mesa-tu8`, `The412Banner/Banners-Turnip`,
`WinNative-Emu/Drivers`).

## `0002-turnip-request-ubwc-swapchain-buffers.patch`

Android 16's Vulkan loader does not use `vkGetSwapchainGrallocUsageXANDROID`
for the normal swapchain path. It chains
`VkAndroidHardwareBufferUsageANDROID` onto the output of
`vkGetPhysicalDeviceImageFormatProperties2()` and uses the value returned by
the driver as the `AHardwareBuffer` allocation usage.

Mesa's shared AHB usage calculation has no vendor bits, so Turnip returned only
`GPU_FRAMEBUFFER` and Qualcomm gralloc allocated linear swapchain buffers.
The patch adds `0x10000000` (AIDL `BufferUsage` `VENDOR_MASK`, bits 28-31) to
that answer, which QTI gralloc interprets as "allocate UBWC-compressed".

The bit is added **only at the output-chained
`VkAndroidHardwareBufferUsageANDROID` assignment**, never inside
`vk_image_info_to_ahb_usage()`:

* allocation paths chain the output struct and want UBWC;
* import-validation paths do not chain it and must keep accepting linear
  buffers.

The bit is also skipped whenever CPU read/write usage is present, because
gralloc cannot return a CPU-mappable compressed buffer. That guard covers
`VK_IMAGE_COMPRESSION_DISABLED_EXT`, which Mesa expresses by adding
`CPU_WRITE_RARELY`.

The value is stored in `vk_physical_device::ahb_vendor_usage_compressed`, set
by Turnip, so the shared Vulkan runtime stays driver-agnostic. Other Mesa
drivers leave it zero.

The patch is derived from the device-confirmed work in
`WinNative-Emu/Drivers` (`patches/add_ubwc_swapchain_usage.py`), adapted to the
pinned Mesa revision.

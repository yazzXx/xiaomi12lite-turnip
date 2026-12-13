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

It is **only** added for RGB color formats. Requesting compression on a YUV
format makes QTI gralloc substitute a vendor-private pixel format (for example
`0x7FA30C06`, `YCbCr_420_SP_VENUS_UBWC`). We must not request it ourselves, no
matter the renderer; when a producer (video decoder, camera) hands such a
buffer to the GPU anyway, `0003` makes Turnip able to import it.

The value is stored in `vk_physical_device::ahb_vendor_usage_compressed`, set
by Turnip, so the shared Vulkan runtime stays driver-agnostic. Other Mesa
drivers leave it zero.

The patch is derived from the device-confirmed work in
`WinNative-Emu/Drivers` (`patches/add_ubwc_swapchain_usage.py`), adapted to the
pinned Mesa revision.

## `0003-u_gralloc-support-qualcomm-private-yuv-formats.patch`

Hardware video decoding (and the camera) on this device produces
`AHardwareBuffer`s with Qualcomm-private HAL pixel formats such as
`0x7FA30C06` (`HAL_PIXEL_FORMAT_YCbCr_420_SP_VENUS_UBWC`). Those formats have
no DRM fourcc, so Mesa's fallback gralloc backend could not describe them:
`u_gralloc_get_buffer_basic_info()` failed, and
`vkGetAndroidHardwareBufferPropertiesANDROID()` returned
`VK_ERROR_INVALID_EXTERNAL_HANDLE`. hwui then aborted with:

```
Invalid GrBackendFormat. GrBackendApi==1, AHardwareBuffer_Format==2141391878
```

(`2141391878 == 0x7FA30C06`.)

The patch adds a small runtime shim (`u_gralloc_qti.c`) that `dlopen()`s
`libgrallocutils.so` - the helper library Qualcomm's own gralloc HAL uses to
implement gralloc4 `getFormatLayout()`/`getPlaneLayouts()` - and calls two of
its exported functions:

* `gralloc::GetDRMFormat()` to confirm the buffer is `DRM_FORMAT_NV12`;
* `gralloc::GetBufferLayout()` to obtain the two data plane offsets and
  strides.

No vendor headers or `private_handle_t` layout are baked in, and every step
fails softly: if the library, the symbols, the format or the layout are not
what we expect, the generic backend runs exactly as before.

The returned modifier is `DRM_FORMAT_MOD_QCOM_COMPRESSED`. gralloc reports the
offset of the *compressed pixel data*, while `fdl6_layout_image()` used to
assume the offset pointed at the UBWC metadata that precedes it. The second
part of the patch adds `fdl_image_params::explicit_offset_is_data` (set by
`tu_image` for compressed multi-plane imports) so the metadata is placed in
front of the data instead of shifting the data. This keeps the data plane at
the address gralloc promised and is robust even if the driver's UBWC metadata
size ever differs from the vendor's.

Together with the RGB-only guard from `0002`, this means Turnip never *asks*
for a compressed YUV buffer, but can still sample one that was produced by the
vendor stack. hwui can therefore stay on its Vulkan pipeline; no
`debug.hwui.renderer` override is needed.

## `0004-u_gralloc-describe-legacy-yv12-ahardwarebuffers.patch`

Describes `HAL_PIXEL_FORMAT_YV12` (`0x32315659`) AHardwareBuffers. The format
is public, but the generic fallback backend can only describe planar YUV
through `gralloc_module_t::lock_ycbcr`, and on QTI devices
`hw_get_module("gralloc")` resolves to the AOSP `gralloc.default.so` stub,
whose `lock_ycbcr` is `NULL`. Every YV12 buffer therefore failed with
`VK_ERROR_INVALID_EXTERNAL_HANDLE`, and hwui aborted with
`Invalid GrBackendFormat ... AHardwareBuffer_Format==842094169`
(`0x32315659`).

`gralloc::GetDRMFormat()` has no DRM code for the legacy format, so the patch
maps it to `DRM_FORMAT_YVU420` explicitly. `gralloc::GetBufferLayout()` has an
explicit `0x32315659` branch and returns the Y, V and U planes of the single
dma-buf, which the patch reports as three linear planes. The Venus UBWC path
from `0003` is untouched.

## `0005-turnip-support-linear-ahb-pitch-and-ubwc-planes.patch`

Two independent import failures, both visible only after `0003`/`0004` made the
buffers describable.

### Linear AHardwareBuffer pitch

`fdl6_layout_image()` required every explicit pitch to be aligned to the
64-byte tiling alignment FDL picks for allocated images. Imported linear YUV
buffers are only guaranteed to be aligned to their texel size. On the device a
540x960 YV12 buffer has a 576-byte luma pitch (fine) but a 288-byte chroma
pitch, which is only 32-byte aligned. The layout was rejected with
`VK_ERROR_INVALID_DRM_FORMAT_MODIFIER_PLANE_LAYOUT_EXT`, Skia's allocation
failed and hwui aborted with `Invalid GrBackendTexture`.

The patch relaxes the check for single-mip `TILE6_LINEAR` explicit layouts:
`pitchalign` is lowered to `ctz(pitch)` so `fdl_pitch()` returns the imported
pitch unchanged. Tiled and UBWC layouts keep the strict 64-byte requirement
because their size and mipmap descriptors depend on it. The `PITCHALIGN` and
`MIN_LINE_OFFSET` descriptor fields are clamped to zero so a `pitchalign`
below 6 cannot underflow into a garbage field; neither field affects a
single-mip image.

### VENUS_UBWC plane offsets

`GetBufferLayout()` deliberately reports **zero** plane offsets for compressed
(UBWC) buffers. Its handle flag `PRIV_FLAGS_UBWC_ALIGNED` (`0x08000000`, byte
`0x1b` bit 3) makes it skip the offset write entirely. The `0003` shim
rejected zero offsets, so `u_gralloc_get_buffer_basic_info()` failed and
`vkGetAndroidHardwareBufferPropertiesANDROID()` returned
`VK_ERROR_INVALID_EXTERNAL_HANDLE`. Skia then built an invalid
`GrBackendFormat` and dereferenced a null YCbCr conversion info in
`GrVkCaps::onGetReadSwizzle()` (SIGSEGV in Gallery).

For VENUS_UBWC the shim now asks `gralloc::GetYUVPlaneInfo()` first, which
reports the Y and interleaved Cb data addresses even for compressed buffers.
The addresses are converted to offsets relative to the handle base and used
with `DRM_FORMAT_MOD_QCOM_COMPRESSED`. `GetBufferLayout()` remains as a
fallback; if it still has no usable offsets the buffer is described anyway, so
the properties call succeeds and Skia never builds an invalid format (the
later explicit-layout import then fails cleanly instead of crashing).

The patch also adds one-shot `mesa_logi`/`mesa_loge` diagnostics to the AHB
properties, explicit-layout and `tu_AllocateMemory` paths so a device logcat
shows exactly which stage a remaining failure comes from.


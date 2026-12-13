# PGO + BOLT build

This document describes how the `pgo+bolt` driver is produced. The short
version: the driver is first built with LLVM instrumentation, trained on the
phone's real Adreno 642L through the Android Vulkan HAL, rebuilt with the
resulting profile, and finally laid out with BOLT using a `perf` profile
recorded from that exact binary.

Nothing in the pipeline uses synthetic counts. Every profile file shipped or
used for a build was produced by executing `tools/turnip-train` on the device.

## Results at a glance

| stage | artifact | notes |
| --- | --- | --- |
| baseline | `artifacts/libvulkan_freedreno.so` | `-O3 -mcpu=cortex-a78` |
| PGO | `pgo/artifacts-use/libvulkan_freedreno.so` | `-fprofile-use=merged.profdata` |
| PGO+BOLT | `artifacts/libvulkan_freedreno.so` | BOLT layout, then stripped |

Profile provenance is recorded in `pgo/PROFILE_INFO.txt` and in the release
notes.

## Why a chroot

`-fprofile-generate` writes counters when the instrumented code runs. The
driver is an Android bionic shared object, so it has to run in an Android
userspace with the real KGSL device node. The phone is rooted and the `super`
partition is readable, so the real `system`/`vendor` images can be mounted
read-only and entered with `chroot`; the Android runtime APEX provides the
bionic linker.

The container already has `/dev/kgsl-3d0` and the GPU is idle, so no emulation
or remote device is involved. See `docs/DEVICE.md` for the device details.

## 0. Prepare the Android userspace

On the device (root shell), with the `super` block device readable:

```sh
# super is /dev/sda20 on taoyao; use lpdump/lpunpack from AOSP tools or any
# liblp reader. Extract the active slot's system and vendor images.
lpunpack --partition=system_a /dev/sda20 /root/android-img
lpunpack --partition=vendor_a /dev/sda20 /root/android-img

mkdir -p /root/android-root
mount -o loop,ro /root/android-img/system_a.img /root/android-root
mount -o loop,ro /root/android-img/vendor_a.img /root/android-root/vendor
mount -t tmpfs -o size=64m tmpfs /root/android-root/apex

# bionic lives in the runtime APEX
unzip -o -q /root/android-root/system/apex/com.android.runtime.apex \
      apex_payload.img -d /root/android-img/runtime-apex
mkdir -p /root/android-root/apex/com.android.runtime
mount -o loop,ro /root/android-img/runtime-apex/apex_payload.img \
      /root/android-root/apex/com.android.runtime

mkdir -p /root/android-data /root/android-etc/linkerconfig
mount --bind /dev  /root/android-root/dev
mount -t proc proc /root/android-root/proc
mount --bind /sys  /root/android-root/sys
mount --bind /root/android-data /root/android-root/data
mount --bind /root/android-etc/linkerconfig /root/android-root/linkerconfig

# smoke test
chroot /root/android-root /system/bin/linker64 /system/bin/toybox echo ok
```

The linker prints a warning about a missing generated `ld.config.txt`; the
default search paths still cover `/system/lib64` and `/vendor/lib64`, which is
all the HAL needs. `lpunpack` is not packaged by Ubuntu; the repository was
built with a small read-only liblp reader that produces the same images.

The header and library paths are passed to the build explicitly:

```sh
export ANDROID_SYSTEM_LIB64=/root/android-root/system/lib64
```

## 1. Build the instrumented driver

```sh
PGO_MODE=generate \
PGO_DIR=/data/local/tmp/pgo \
BUILD_DIR=$PWD/pgo/build-gen \
ARTIFACT_DIR=$PWD/pgo/artifacts-gen \
LOGS_DIR=$PWD/pgo/logs-gen \
scripts/build.sh
```

`PGO_DIR` is the path **inside the Android chroot** where the runtime writes
`*.profraw` files. Using the Android path keeps the profile path independent of
the host mount point.

## 2. Train on the GPU

Build and install the trainer into the Android userspace:

```sh
tools/build-train.sh                       # -> pgo/android/local/tmp/turnip-train
install -D -m644 pgo/artifacts-gen/libvulkan_freedreno.so \
        /root/android-data/local/tmp/libvulkan_freedreno_pgo.so
mkdir -p /root/android-data/local/tmp/pgo

MESA_SHADER_CACHE_DISABLE=true \
chroot /root/android-root /system/bin/linker64 \
  /data/local/tmp/turnip-train \
  --so /data/local/tmp/libvulkan_freedreno_pgo.so --iterations 128
```

`tools/turnip-train` is not a benchmark: it creates and destroys 12 graphics
pipelines (4 fragment shaders × blend/depth/cull states), records an MSAA
render pass with indexed draws and texture sampling, runs storage-buffer and
storage-image compute with shared-memory reduction and atomics, and copies every
result back. Each iteration verifies the SSBO pattern, the storage-image pixels
and the rendered image on the CPU; a mismatch aborts the run. The exit status is
therefore proof that the profiled code actually executed on the GPU.

`MESA_SHADER_CACHE_DISABLE=true` forces shader compilation instead of hitting a
disk cache, so the compiler paths get real execution counts.

## 3. Merge the raw profiles

```sh
scripts/pgo-merge.sh /root/android-data/local/tmp/pgo pgo/merged.profdata
```

The merged file contains 7688 functions and millions of block counts. Keep it
with the release artifacts; `BUILD_INFO.txt` records its SHA-256.

## 4. Rebuild with the profile

```sh
PGO_MODE=use \
PGO_PROFILE=$PWD/pgo/merged.profdata \
BUILD_DIR=$PWD/pgo/build-use \
ARTIFACT_DIR=$PWD/pgo/artifacts-use \
LOGS_DIR=$PWD/pgo/logs-use \
EMIT_RELOCS=1 KEEP_SYMBOLS=1 \
scripts/build.sh
```

`EMIT_RELOCS=1` adds `-Wl,--emit-relocs` and `KEEP_SYMBOLS=1` keeps `.symtab`;
BOLT needs both. Compiler and optimisation flags are otherwise identical to the
instrumented build, which is what makes its profile match this build's functions.

## 5. Record the BOLT profile

BOLT needs a profile of the *optimized* binary, because it rewrites that exact
code layout. Run the trainer under `perf` against the PGO driver:

```sh
install -D -m644 pgo/artifacts-use/libvulkan_freedreno.so \
        /root/android-data/local/tmp/libvulkan_freedreno.so

scripts/perf-record.sh pgo/artifacts-use/libvulkan_freedreno.so \
                       pgo/perf.data pgo/android/local/tmp/turnip-train
```

The script records `cycles:u` at 4 kHz and refuses to continue unless the
resulting profile carries the driver's build id.

That check matters because of how the chroot interacts with `perf`: the mmap
events store the path the Android loader used (`/data/local/tmp/...`,
`/system/lib64/...`), and `perf` resolves build ids by opening those paths on
the host. Without a host path they silently resolve to nothing and the profile
ends up with no driver build id, which BOLT then cannot use. `perf-record.sh`
creates the needed symlinks (`/system`, `/vendor`, `/apex`,
`/data/local/tmp` -> the chroot backing directories) without overwriting real
directories, then verifies `perf buildid-list` against `readelf -n`.

`perf` is the host `perf` (6.8 works on the phone's 5.4 kernel). If `perf`
cannot read the build-id list, set `BOLT_IGNORE_BUILD_ID=1` and record the
reason in the release notes.

ARM has no LBR, so the profile contains sampled instruction pointers but no
branch stacks. BOLT runs in `-nl` (no LBR) mode. What that means in practice:
function execution counts are exact sample sums, so *function ordering* is
driven by real data (`-reorder-functions=exec-count`), while the branch-edge
frequencies that `hfsort`, `ext-tsp` and `profile2` splitting would need are
absent. This is a real profile, but it cannot provide the edge frequencies an
x86 LBR profile gives; the release notes say so instead of implying otherwise.

## 6. Apply BOLT

```sh
scripts/bolt.sh \
  pgo/artifacts-use/libvulkan_freedreno.so \
  pgo/perf.data \
  pgo/libvulkan_freedreno.bolt.so
```

The script runs the NDK `llvm-bolt` (x86_64) under `qemu-x86_64-static` with a
small Debian sysroot when the host is aarch64, and checks that every `LOAD`
segment still satisfies the 16 KB page rule and that all program headers stay
congruent. BOLT places rewritten code in a 2 MB aligned segment, so the output
keeps the original 4 KB/16 KB compatible segments and adds one.

Two details matter on aarch64:

* Because there is no LBR, the pipeline uses `-reorder-functions=exec-count` and
  `-reorder-blocks=normal`. Block layout still works: BOLT derives block counts
  from the sampled instruction pointers, and it reported reordering the blocks
  of 147 functions for this build.
* `--use-gnu-stack` is required for the output to survive stripping. Without it,
  `llvm-strip` rewrites the file section by section and moves the appended hot
  text without updating `p_offset`, which breaks `p_offset % p_align ==
  p_vaddr % p_align`; the linker then rejects the file with `missing
  PT_DYNAMIC`. `scripts/check-elf-layout.sh` verifies the congruence and is
  called by both `bolt.sh` and `finalize-bolt.sh`.

Then strip and verify (both steps run by `scripts/finalize-bolt.sh`):

```sh
scripts/finalize-bolt.sh \
  pgo/artifacts-use/libvulkan_freedreno.so \
  pgo/artifacts-use/BUILD_INFO.txt \
  pgo/perf.data \
  artifacts/libvulkan_freedreno.so
```

The finalizer strips the BOLT output, re-checks the ELF layout, runs
`scripts/verify.sh`, appends the BOLT facts (`bolt_perf_sha256`,
`bolt_perf_samples`) to `BUILD_INFO.txt` and refreshes `SHA256SUMS`.

## 7. Validate

Run the trainer against the final artifact once more. It must print
`verification: ok`:

```sh
install -D -m644 artifacts/libvulkan_freedreno.so \
        /root/android-data/local/tmp/libvulkan_freedreno.so
chroot /root/android-root /system/bin/linker64 \
  /data/local/tmp/turnip-train --iterations 16
```

`scripts/package.sh` and `scripts/package-adrenotools.sh` consume the artifact
and `BUILD_INFO.txt` unchanged, so the Magisk and AdrenoTools zips are built the
same way as the stable release.

## 8. Benchmark

`tools/bench-drivers.sh` runs the same trainer against several driver builds,
interleaving them round by round, and reports min/median/max wall time for two
modes: `runtime` (shader cache enabled) and `compile` (cache disabled, so
NIR/ir3 compilation is part of the work).

Measured on the phone with `ROUNDS=5`, 4000 runtime iterations and 3000 compile
iterations:

| driver | runtime min | runtime median | compile min | compile median |
| --- | --- | --- | --- | --- |
| stable r3 | 5382 ms | 5571 ms | 4066 ms | 4187 ms |
| PGO | 5261 ms | 6236 ms | 3963 ms | 6650 ms |
| PGO+BOLT r1 | 5305 ms | 5787 ms | 4083 ms | 4312 ms |

The minima are within ~2.5% of each other and the spread between rounds is
larger than that; the PGO rows also had multi-second outliers. The trainer
spends most of its CPU time verifying results, which further dilutes driver-side
differences. **No speedup is claimed.** The reproducible facts are structural:
427 functions carry a profile, 147 functions have reordered blocks, and the hot
text lives at 0xa00000-0xaa3490 in a 2 MB aligned segment.

## Reproducibility notes

* Mesa is pinned to `8314cf0c2f04e05c8fc757abedd54feb815dc768` and the three
  project patches are applied by `scripts/build.sh`.
* `PGO_MODE`, `PGO_PROFILE`, `PGO_DIR`, `EMIT_RELOCS`, `KEEP_SYMBOLS`,
  `BUILD_DIR`, `ARTIFACT_DIR` and `LOGS_DIR` are the only knobs.
* Profile counts depend on the workload. If you change
  `tools/turnip-train.c`, regenerate the shaders with
  `tools/build-shaders.sh` and recollect from the instrumented driver; do not
  reuse an old profile.
* The stable branch and the published `r3` release are untouched by this
  branch.

#!/usr/bin/env bash
# Compare driver builds with the same trainer workload.
#
# The trainer verifies every frame/compute result on the CPU, so a large part of
# the wall time is identical work in all builds. The comparison therefore says
# something about the driver + GPU part only insofar as that constant overhead
# dilutes it: differences below the run-to-run spread should be treated as "not
# measurable with this workload", not as a win.
#
# Two modes:
#   runtime  shader cache enabled  - mostly queue submission / draw paths
#   compile  shader cache disabled - also exercises NIR/ir3 compilation
#
# Usage: tools/bench-drivers.sh <name=path.so>...
# Env:  ROUNDS (default 5), ITERS_RUNTIME (20000), ITERS_COMPILE (4000)
set -euo pipefail

[ "$#" -gt 0 ] || { echo "usage: tools/bench-drivers.sh <name=path.so>..." >&2; exit 1; }
ROUNDS="${ROUNDS:-5}"
ITERS_RUNTIME="${ITERS_RUNTIME:-20000}"
ITERS_COMPILE="${ITERS_COMPILE:-4000}"
ANDROID_ROOT="${ANDROID_ROOT:-/root/android-root}"
ANDROID_DATA="${ANDROID_DATA:-/root/android-data}"
TRAINER="${TRAINER:-/data/local/tmp/turnip-train}"

NAMES=()
PATHS=()
for spec in "$@"; do
   NAMES+=("${spec%%=*}")
   PATHS+=("${spec#*=}")
   [ -f "${spec#*=}" ] || { echo "missing driver: ${spec#*=}" >&2; exit 1; }
done

now_ms() { date +%s%N | cut -c1-13; }

run_once() { # so iterations cache_mode -> ms
   local so=$1 iters=$2 cache=$3 start end out
   install -D -m755 "$so" "$ANDROID_DATA/local/tmp/libvulkan_freedreno.so"
   start=$(now_ms)
   if [ "$cache" = disabled ]; then
      out=$(MESA_SHADER_CACHE_DISABLE=true timeout 900 \
            chroot "$ANDROID_ROOT" /system/bin/linker64 "$TRAINER" \
            --iterations "$iters" 2>&1)
   else
      out=$(timeout 900 chroot "$ANDROID_ROOT" /system/bin/linker64 "$TRAINER" \
            --iterations "$iters" 2>&1)
   fi
   end=$(now_ms)
   grep -q '^verification: ok$' <<<"$out" || {
      echo "run failed for $so:" >&2; tail -5 <<<"$out" >&2; exit 1; }
   echo $((end - start))
}

stats() { # list of ms on stdin
   tr '\n' ' ' | awk '{n=NF; for(i=1;i<=NF;i++) v[i]=$i;
      for(i=1;i<=n;i++) for(j=i+1;j<=n;j++) if(v[j]<v[i]){t=v[i];v[i]=v[j];v[j]=t}
      printf "min=%d median=%d max=%d", v[1], v[int((n+1)/2)], v[n]}'
}

bench_mode() { # mode iterations
   local mode=$1 iters=$2 cache
   [ "$mode" = compile ] && cache=disabled || cache=enabled
   echo
   echo "## $mode ($iters iterations, cache $cache, $ROUNDS rounds)"
   local i n
   for n in "${!NAMES[@]}"; do
      echo "warmup ${NAMES[$n]}"
      run_once "${PATHS[$n]}" "$iters" "$cache" >/dev/null
   done
   declare -A results
   for ((i=0;i<ROUNDS;i++)); do
      for n in "${!NAMES[@]}"; do
         results[$n]+="$(run_once "${PATHS[$n]}" "$iters" "$cache")"$'\n'
      done
   done
   printf '%-16s %8s %10s %10s %10s\n' driver runs min_ms median_ms max_ms
   for n in "${!NAMES[@]}"; do
      local s
      s=$(printf '%s' "${results[$n]}" | stats)
      printf '%-16s %8d %10s\n' "${NAMES[$n]}" "$ROUNDS" "$s"
   done
}

echo "trainer: $TRAINER"
bench_mode runtime "$ITERS_RUNTIME"
bench_mode compile "$ITERS_COMPILE"

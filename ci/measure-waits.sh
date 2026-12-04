#!/bin/sh
# The three measurements of issue #11 that decide spare workers (change 3) and per-thread arenas
# (change 6), and say where the analysis time of 8 threads goes. Only means something on a quiet
# machine with 8 or more cores and a ReleaseFast compiler built with LLVM.
#
# 1. --debug-sema-stats at 1 and at 8 threads. Compare claim_wait_ready_ns with 8 times the wall
#    time: above 5% means a spare worker would have had work.
# 2. perf record at 1 and at 8 threads, same binary: compare the flat profiles. Allocator locking
#    above 2% at 8 threads is the trigger for per-thread arenas.
# 3. perf stat for both: cycles, instructions, cache misses, context switches.
#
# Usage: ci/measure-waits.sh <zig> <options.zig> [out-dir]
#   options.zig   the build_options module for src/main.zig (`zig build` writes one to .zig-cache/o/*/options.zig)
# Nothing here was run by its author.
set -eu
zig=${1:?usage: ci/measure-waits.sh <zig> <options.zig> [out-dir]}
opts=${2:?usage: ci/measure-waits.sh <zig> <options.zig> [out-dir]}
out=${3:-measurements/waits}
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$out"

# The compiler analyzing itself, without code generation. $1: analysis threads.
analyze() {
    "$zig" build-exe -fno-emit-bin -fno-llvm -fno-lld -j9 --sema-threads="$1" --debug-sema-stats \
        --zig-lib-dir "$root/lib" --dep build_options "-Mroot=$root/src/main.zig" "-Mbuild_options=$opts"
}

echo "cores: $(nproc), threads per core: $(lscpu 2>/dev/null | awk -F: '/Thread\(s\) per core/ { gsub(/ /, "", $2); print $2 }')" \
    >"$out/machine.txt"
for threads in 1 8; do
    analyze "$threads" >"$out/stats-$threads.txt" 2>&1
    if command -v perf >/dev/null 2>&1; then
        perf stat -e cycles,instructions,cache-misses,context-switches -o "$out/perf-stat-$threads.txt" \
            -- "$zig" build-exe -fno-emit-bin -fno-llvm -fno-lld -j9 --sema-threads="$threads" \
            --zig-lib-dir "$root/lib" --dep build_options "-Mroot=$root/src/main.zig" "-Mbuild_options=$opts" \
            >/dev/null 2>&1
        perf record -g -o "$out/perf-$threads.data" \
            -- "$zig" build-exe -fno-emit-bin -fno-llvm -fno-lld -j9 --sema-threads="$threads" \
            --zig-lib-dir "$root/lib" --dep build_options "-Mroot=$root/src/main.zig" "-Mbuild_options=$opts" \
            >/dev/null 2>&1
        perf report -i "$out/perf-$threads.data" --no-children --sort symbol --stdio 2>/dev/null |
            head -60 >"$out/perf-flat-$threads.txt"
    else
        echo "perf not found: only the counters were recorded" >>"$out/machine.txt"
    fi
done
grep -H -E '^(claims|claim_waits|claim_wait_ns|claim_waits_ready|claim_wait_ready_ns|idle_ns|graph_lock_ns|side_lock_ns) ' \
    "$out/stats-1.txt" "$out/stats-8.txt"
echo "results are in $out"

#!/usr/bin/env bash
# Measurements for issue #2 (P1). Usage: ci/measure.sh <zig> [runs]
# Writes measurements/<host>-<commit>.json with the fastest of [runs] runs of each workload.
# The numbers only mean something on a machine with 8 or more cores; the correctness tests do
# not need this script.
set -euo pipefail

zig=${1:?usage: ci/measure.sh <zig> [runs]}
runs=${2:-10}
root=$(cd "$(dirname "$0")/.." && pwd)
out="$root/measurements/$(hostname)-$(git -C "$root" rev-parse --short HEAD).json"
mkdir -p "$root/measurements"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$root"

# Analysis threads, if this compiler has the flag (added by issue #7).
sema_flag=()
if "$zig" build-exe --help 2>/dev/null | grep -q -- '--sema-threads'; then
  sema_flag=(--sema-threads="$(nproc)")
fi

# Fastest of N runs, in milliseconds. Every run starts from an empty cache.
best_ms() {
  local best=
  for i in $(seq "$runs"); do
    local s e ms
    rm -rf "$tmp/cache-$i"
    s=$(date +%s%N)
    ZIG_GLOBAL_CACHE_DIR="$tmp/cache-$i" ZIG_LOCAL_CACHE_DIR="$tmp/cache-$i" "$@" >/dev/null 2>&1
    e=$(date +%s%N)
    ms=$(( (e - s) / 1000000 ))
    if [ -z "$best" ] || [ "$ms" -lt "$best" ]; then best=$ms; fi
  done
  echo "$best"
}

{
  echo "{"
  printf '  "cores": %s,\n' "$(nproc)"
  printf '  "zig": "%s",\n' "$("$zig" version 2>/dev/null || echo unknown)"
  printf '  "compiler_self_build_ms": %s,\n' \
    "$(best_ms "$zig" build -Dno-lib -Denable-llvm=false --prefix "$tmp/out")"
  printf '  "std_tests_no_emit_ms": %s,\n' \
    "$(best_ms "$zig" test -fno-emit-bin --zig-lib-dir lib lib/std/std.zig "${sema_flag[@]}")"
  printf '  "runs": %s\n' "$runs"
  echo "}"
} > "$out"

echo "$out"

#!/bin/sh
# The counters of --debug-sema-stats that issue #11's decisions read: they are printed, and the
# waits that began while work was ready are a part of all waits. What the numbers are only means
# something on a quiet machine (ci/measure-waits.sh). Prints one `ok` or `FAIL` line.
#
# Usage: test/sema_stats.sh <zig>
set -eu
zig=$1
dir=$(cd "$(dirname "$0")" && pwd)
log=$(mktemp)
trap 'rm -f "$log"' EXIT

if ! "$zig" build-exe -fno-emit-bin -fno-llvm --zig-lib-dir "$dir/../lib" -j5 --sema-threads=4 \
    --debug-sema-stats "$dir/llvm_parts/main.zig" >"$log" 2>&1; then
    echo "FAIL --debug-sema-stats: the build failed: $(head -1 "$log")"
    exit 1
fi
if awk '
    $1 == "claim_waits" { waits = $2; seen += 1 }
    $1 == "claim_wait_ns" { wait_ns = $2; seen += 1 }
    $1 == "claim_waits_ready" { ready = $2; seen += 1 }
    $1 == "claim_wait_ready_ns" { ready_ns = $2; seen += 1 }
    END { exit !(seen == 4 && ready <= waits && ready_ns <= wait_ns) }
' "$log"; then
    echo "ok   --debug-sema-stats prints the waits that began while work was ready"
else
    echo "FAIL --debug-sema-stats: counters missing or inconsistent"
    grep -E '^claim_wait' "$log" || true
    exit 1
fi

#!/bin/sh
# Random edits under incremental compilation (issue #10): generated test cases, each run with one
# analysis thread and with eight. Every step's expected output comes from the generator.
#
# Usage: test/incremental_random.sh <zig> [seed]...
set -u
zig=$(realpath "${1:?usage: test/incremental_random.sh <zig> [seed]...}")
shift
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export ZIG_GLOBAL_CACHE_DIR="$tmp/global" ZIG_LOCAL_CACHE_DIR="$tmp/local"
fail=0

mkdir "$tmp/cases"
python3 "$root/tools/gen_incremental_random_edits.py" "$tmp/cases" "$@" || { echo "FAIL generator"; exit 1; }
"$zig" build-exe -OReleaseSafe -femit-bin="$tmp/runner" "$root/test/src/Runner.zig" || { echo "FAIL test runner"; exit 1; }

cd "$tmp" || exit 1
for case in cases/*; do
    for threads in 1 8; do
        # 0.17.1's runner takes the target string that `test/tests.zig` (`incremental_matrix`) builds.
        if ZIG_SEMA_THREADS=$threads ZIG_SEMA_PARALLEL_UPDATE_MIN=1 timeout 300 ./runner \
            --zig="$zig" --lib="$root/lib" \
            --target x86_64-linux-none-incremental-selfhosted-new-nopic "$case" >log 2>&1; then
            echo "ok   $(basename "$case"), $threads threads"
        else
            echo "FAIL $(basename "$case"), $threads threads"; head -20 log; fail=1
        fi
    done
done
exit $fail

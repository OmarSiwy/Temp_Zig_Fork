#!/bin/sh
# Random edits under incremental compilation (issue #10): generated test cases, each run with one
# analysis thread and with eight. Every step's expected output comes from the generator.
#
# This snapshot's test runner (test/src/Runner.zig) only runs under `zig build`, which takes its
# cases from test/incremental. So the generated cases are put there for the run, as
# test/incremental/random_edits_<seed>, and removed afterwards.
#
# Usage: test/incremental_random.sh <zig> [seed]...
set -u
zig=$(realpath "${1:?usage: test/incremental_random.sh <zig> [seed]...}")
shift
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
export ZIG_GLOBAL_CACHE_DIR="$tmp/global"
fail=0

mkdir "$tmp/cases"
python3 -I "$root/tools/gen_incremental_random_edits.py" "$tmp/cases" "$@" || { echo "FAIL generator"; exit 1; }
for case in "$tmp"/cases/*; do
    if [ -e "$root/test/incremental/$(basename "$case")" ]; then
        echo "FAIL test/incremental/$(basename "$case") exists already"; exit 1
    fi
done
cp "$tmp"/cases/* "$root/test/incremental/"
trap 'for case in "$tmp"/cases/*; do rm -f "$root/test/incremental/$(basename "$case")"; done; rm -rf "$tmp"' EXIT

cd "$root" || exit 1
for case in "$tmp"/cases/*; do
    name=$(basename "$case")
    for threads in 1 8; do
        # A cache of its own per run: `zig build` would otherwise answer the second run from the
        # first, whose environment it does not hash.
        if ZIG_SEMA_THREADS=$threads ZIG_SEMA_PARALLEL_UPDATE_MIN=1 timeout 300 "$zig" build \
            test-incremental --cache-dir "$tmp/local-$name-$threads" --summary none \
            -Dtest-filter="$name" -Dtest-target-filter=x86_64-linux-none-incremental-selfhosted \
            >"$tmp/log" 2>&1; then
            echo "ok   $name, $threads threads"
        else
            echo "FAIL $name, $threads threads"; head -20 "$tmp/log"; fail=1
        fi
    done
done
exit $fail

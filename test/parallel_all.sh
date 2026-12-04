#!/bin/sh
# Runs every check of the parallel-compilation work that a compiler can run on its own, in an order
# that puts the cheap and the fundamental ones first. Prints one `ok`, `FAIL` or `skip` line per
# check; everything else a check prints goes to a log directory, which is kept and named on standard
# error if anything fails.
#
# Usage: test/parallel_all.sh <zig> [reference-zig]
#   <zig>            a compiler built from this tree with LLVM
#   [reference-zig]  a compiler from before the change (or upstream): outputs of the default
#                    settings must have the same bytes
# Exit status: 0 if no line is FAIL.
set -u
zig=${1:?usage: test/parallel_all.sh <zig> [reference-zig]}
ref=${2:-}
root=$(cd "$(dirname "$0")/.." && pwd)
logs=$(mktemp -d)
status=0

# $1: name. The rest is the command. Its `ok`, `FAIL` and `skip` lines are passed on.
run() {
    name=$1
    shift
    log="$logs/$name.log"
    "$@" >"$log" 2>&1
    code=$?
    grep -E '^(ok|FAIL|skip)( |$)' "$log" | sed "s|^\([a-zA-Z]*\) *|\1 $name: |; s|^ok |ok   |"
    if grep -q '^FAIL' "$log"; then
        status=1
    elif [ "$code" -ne 0 ]; then
        status=1
        echo "FAIL $name: exit status $code without a FAIL line, log: $log"
    fi
}

# Analysis: order independence and names (issues #3, #5, #8).
run sema_order "$root/test/sema_order/run.sh" "$zig" $ref
# The counters that decide spare workers (issue #11).
run sema_stats "$root/test/sema_stats.sh" "$zig"
# Incremental updates after random edits (issue #10).
run incremental_random "$root/test/incremental_random.sh" "$zig"
# N LLVM builders (issue #9).
run llvm_parts "$root/test/llvm_parts/run.sh" "$zig"
# LTO modes and -fllvm-split (issue #9).
run lto "$root/test/lto/run.sh" "$zig" $ref

# The new ELF linker: the TLS fix, and reproducible output (issue #12). Its checks of dynamic
# linking (E6) print `skip` until `reproducible_enabled.elf2_dynamic` is switched on.
run elf_repro "$root/test/elf_repro/run.sh" "$zig"

# Mach-O through the LLVM backend and the old Mach-O linker, cross-compiled: same bytes on every
# run (issue #12). Slow: every group is three builds. The macOS runner does the native half.
# Off unless PARALLEL_ALL_MACHO=1: Mach-O output is not reproducible yet, even with one thread
# (upstream records a randomly named directory). .github/workflows/macho-repro.yml runs it by hand.
if [ "${PARALLEL_ALL_MACHO:-0}" = 1 ]; then
    run macho_repro env MACHO_REPRO_RUNS=3 "$root/ci/macho-repro.sh" "$zig" aarch64-macos
else
    echo "skip macho_repro: set PARALLEL_ALL_MACHO=1 to run it"
fi

if [ "$status" -eq 0 ]; then rm -rf "$logs"; else echo "logs are in $logs" >&2; fi
exit $status

#!/bin/sh
# Tests for the LTO modes and `-fllvm-split` (fork issue #9). Needs a compiler built with LLVM and
# LLD; runs natively on ELF. Prints one `ok`, `FAIL` or `skip` line per check.
#
# The modes, as `doc/parallel-sema.md` lists them:
#   no LTO      one object, or one per part
#   -flto=full  LLD optimizes one module that holds the whole Zig program
#   -flto=thin  with several parts, LLD runs ThinLTO over the Zig parts and the C objects
#
# Usage: test/lto/run.sh <zig> [reference-zig]
# With a reference compiler, the stripped output of every one-part mode must have the same bytes as
# the reference's. Set LTO_SKIP_CROSS=1 to leave out the Windows and WASI links (they build a libc).
set -eu
zig=$1
ref=${2:-}
dir=$(cd "$(dirname "$0")" && pwd)
lib="$dir/../../lib"
parts="$dir/../llvm_parts"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0

ok() { echo "ok   $*"; }
bad() {
    echo "FAIL $*"
    fail=1
}
skip() { echo "skip $*"; }

# $1: compiler, $2: build-exe, build-lib or build-obj, $3: output path. The rest are options.
# Leaves the choice of backend to the compiler.
build_any() {
    compiler=$1
    command=$2
    out=$3
    shift 3
    "$compiler" "$command" --zig-lib-dir "$lib" --global-cache-dir "$tmp/global" --cache-dir "$tmp/local" \
        -j9 -femit-bin="$out" "$@" >"$tmp/build.log" 2>&1
}
build() {
    compiler=$1
    command=$2
    out=$3
    shift 3
    build_any "$compiler" "$command" "$out" -fllvm "$@"
}
# $1: text that the compiler must print when it rejects the options that follow.
rejects() {
    want=$1
    shift
    label="rejected: $*"
    if build_any "$zig" build-exe "$tmp/exe" "$@" "$parts/inline_main.zig"; then
        bad "$label (it built)"
    elif grep -q -e "$want" "$tmp/build.log"; then
        ok "$label"
    else
        bad "$label (other message: $(head -1 "$tmp/build.log"))"
    fi
}
# Builds both test programs with 4 parts and the options given, with 1 and 4 analysis threads, in
# Debug and ReleaseFast. Each must print what it prints without LTO and with one part.
many_parts() {
    for mode in Debug ReleaseFast; do
        for threads in 1 4; do
            label="4 parts, $* $mode threads=$threads"
            if build "$zig" build-exe "$tmp/exe" -O$mode -fllvm-parts=4 --sema-threads=$threads "$@" \
                "$parts/main.zig" && "$tmp/exe" 2>"$tmp/actual" && cmp -s "$tmp/expected" "$tmp/actual"; then
                ok "$label"
            else
                bad "$label"
            fi
            if build "$zig" build-exe "$tmp/exe" -O$mode -fllvm-parts=4 --sema-threads=$threads "$@" \
                "$dir/main.zig" "$dir/add.c" && "$tmp/exe" 2>"$tmp/actual" &&
                cmp -s "$tmp/expected_c" "$tmp/actual"; then
                ok "$label, with C"
            else
                bad "$label, with C"
            fi
        done
    done
}
lto_flag() {
    case $1 in
    none) echo -fno-lto ;;
    *) echo "-flto=$1" ;;
    esac
}
find_tool() {
    for candidate in "$@"; do
        if command -v "$candidate" >/dev/null 2>&1; then
            command -v "$candidate"
            return
        fi
    done
    # Where the LLVM that this fork is built against keeps its tools.
    for candidate in "$@"; do
        if [ -x "/nix/store/2xg7imvvp50886y621l5654s22qnv78c-llvm-23.1.5/bin/$candidate" ]; then
            echo "/nix/store/2xg7imvvp50886y621l5654s22qnv78c-llvm-23.1.5/bin/$candidate"
            return
        fi
    done
}
bcanalyzer=$(find_tool llvm-bcanalyzer)
objdump=$(find_tool objdump llvm-objdump)
nm=$(find_tool nm llvm-nm)

# 1. One part: every mode builds, runs and prints the same, and nothing changed against the reference.
if ! build "$zig" build-exe "$tmp/exe" -ODebug -fno-lto "$parts/main.zig" || ! "$tmp/exe" 2>"$tmp/expected"; then
    bad "the program does not build or run without LTO"
    cat "$tmp/build.log"
    exit 1
fi
for lto in none full thin; do
    for mode in Debug ReleaseFast; do
        label="one part, lto=$lto $mode"
        if build "$zig" build-exe "$tmp/exe" -O$mode -fstrip "$(lto_flag $lto)" "$parts/main.zig" &&
            "$tmp/exe" 2>"$tmp/actual" && cmp -s "$tmp/expected" "$tmp/actual"; then
            ok "$label"
        else
            bad "$label"
        fi
        [ -n "$ref" ] || continue
        cp "$tmp/exe" "$tmp/exe.new"
        if build "$ref" build-exe "$tmp/exe" -O$mode -fstrip "$(lto_flag $lto)" "$parts/main.zig" &&
            cmp -s "$tmp/exe" "$tmp/exe.new"; then
            ok "$label: same bytes as the reference"
        else
            bad "$label: differs from the reference"
        fi
    done
done

# 2. `-flto=thin` with one part writes bitcode without a module summary, as upstream does (decision
# D2 of the plan: one part stays byte-identical).
if [ -z "$bcanalyzer" ]; then
    skip "one part, lto=thin: no summary (llvm-bcanalyzer not found)"
elif build "$zig" build-obj "$tmp/thin.o" -OReleaseFast -flto=thin "$parts/inline_main.zig" &&
    "$bcanalyzer" -dump "$tmp/thin.o" >"$tmp/thin.dump" 2>&1; then
    if grep -q GLOBALVAL_SUMMARY_BLOCK "$tmp/thin.dump"; then
        bad "one part, lto=thin: the bitcode has a summary"
    else
        ok "one part, lto=thin: bitcode without a summary"
    fi
else
    bad "one part, lto=thin: build-obj did not give bitcode"
fi

# 3. Zig and C together, natively.
if ! build "$zig" build-exe "$tmp/exe" -ODebug -fno-lto "$dir/main.zig" "$dir/add.c" ||
    ! "$tmp/exe" 2>"$tmp/expected_c"; then
    bad "the program with C does not build or run without LTO"
    cat "$tmp/build.log"
    exit 1
fi
for lto in none full thin; do
    for mode in Debug ReleaseFast; do
        label="one part with C, lto=$lto $mode"
        if build "$zig" build-exe "$tmp/exe" -O$mode "$(lto_flag $lto)" "$dir/main.zig" "$dir/add.c" &&
            "$tmp/exe" 2>"$tmp/actual" && cmp -s "$tmp/expected_c" "$tmp/actual"; then
            ok "$label"
        else
            bad "$label"
        fi
    done
done

# 4. Other object formats that LLD links: link only.
if [ -n "${LTO_SKIP_CROSS:-}" ]; then
    skip "links for x86_64-windows-gnu and wasm32-wasi (LTO_SKIP_CROSS)"
else
    for target in x86_64-windows-gnu wasm32-wasi; do
        for lto in full thin; do
            label="one part, lto=$lto, link for $target"
            if build "$zig" build-exe "$tmp/cross" -target $target -OReleaseFast "$(lto_flag $lto)" \
                "$dir/main.zig" "$dir/add.c"; then
                ok "$label"
            else
                bad "$label"
            fi
        done
    done
fi

# 5. `-flto` selects the LLVM backend. A Debug build used to pick the self-hosted one and fail an
# assertion in the linker.
if build_any "$zig" build-exe "$tmp/exe" -flto "$parts/main.zig" && "$tmp/exe" 2>"$tmp/actual" &&
    cmp -s "$tmp/expected" "$tmp/actual"; then
    ok "-flto in Debug without -fllvm"
else
    bad "-flto in Debug without -fllvm"
fi
rejects 'LTO requires the LLVM backend' -flto -fno-llvm
rejects 'contradict' -flto=full -fllvm-split=thin
rejects 'contradict' -flto=thin -fllvm-parts=4 -fllvm-split=codegen
rejects 'expected codegen or thin' -fllvm-split=both

# 6. Full LTO with several parts: they are joined into the one module that the linker gets with one
# part, so LTO no longer costs the analysis threads.
many_parts -flto=full
if build "$zig" build-exe "$tmp/exe" -OReleaseFast -flto=full -fllvm-parts=4 --sema-threads=4 \
    --debug-sema-stats "$parts/main.zig" &&
    awk '$1 == "claims" && $2 > 0 { found = 1 } END { exit !found }' "$tmp/build.log"; then
    ok "4 parts, -flto=full: analysis ran on several threads"
else
    bad "4 parts, -flto=full: no unit was claimed, so analysis ran on one thread"
fi

exit $fail

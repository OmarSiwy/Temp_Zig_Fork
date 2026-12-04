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
# Analysis threads default to -j minus one; "default output" here means stock Zig's, one thread.
# Checks that want threads pass --sema-threads, which overrides this.
export ZIG_SEMA_THREADS=1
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
# $1: label. The rest are options. Gate 4 of issue #9: `inline_sum` of `inline_main.zig`, built as a
# dynamic library with 4 parts, must not call anything, although its helpers are in other parts.
no_calls() {
    label=$1
    shift
    if [ -z "$objdump" ]; then
        skip "$label (objdump not found)"
        return
    fi
    if ! build "$zig" build-lib "$tmp/libinline.so" -dynamic -OReleaseFast -fllvm-parts=4 "$@" \
        "$parts/inline_main.zig"; then
        bad "$label (does not build)"
        return
    fi
    case $objdump in
    *llvm-objdump) "$objdump" -d --disassemble-symbols=inline_sum "$tmp/libinline.so" ;;
    *) "$objdump" -d --disassemble=inline_sum "$tmp/libinline.so" ;;
    esac >"$tmp/sum.s" 2>&1
    if ! grep -Eq '[[:space:]]ret' "$tmp/sum.s"; then
        bad "$label (did not find the function)"
    elif grep -Eq '[[:space:]](call|callq|bl|blr|jal)[[:space:]]' "$tmp/sum.s"; then
        bad "$label"
    else
        ok "$label"
    fi
}
has_symbol() { "$nm" "$1" | grep -q " $2\$"; }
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
    # Where the LLVM that this compiler is built against keeps its tools (LLVM 22 for 0.17.1),
    # for example `LLVM_BIN=$(nix build --no-link --print-out-paths nixpkgs#llvmPackages_22.llvm)/bin`.
    if [ -n "${LLVM_BIN:-}" ]; then
        for candidate in "$@"; do
            if [ -x "$LLVM_BIN/$candidate" ]; then
                echo "$LLVM_BIN/$candidate"
                return
            fi
        done
    fi
}
bcanalyzer=$(find_tool llvm-bcanalyzer)
objdump=$(find_tool objdump llvm-objdump)
nm=$(find_tool nm llvm-nm)
objcopy=$(find_tool objcopy llvm-objcopy)

# $1, $2: executables. Same bytes once the compiler's version string (.comment) and the build id,
# which hashes it, are left out: the reference is another build of Zig.
same_as_reference() {
    if [ -z "$objcopy" ]; then cmp -s "$1" "$2"; return; fi
    for f in "$1" "$2"; do
        "$objcopy" --remove-section=.comment --remove-section=.note.gnu.build-id "$f" "$f.cmp" || return 1
    done
    cmp -s "$1.cmp" "$2.cmp"
}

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
            same_as_reference "$tmp/exe" "$tmp/exe.new"; then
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

no_calls "4 parts, -flto=full: calls across parts are inlined" -flto=full

# 7. `-flto=thin` with several parts: each part is a thin module, so LLD imports between the Zig
# parts and the C objects, and runs its backends in parallel, on at most `-j` threads.
many_parts -flto=thin
no_calls "4 parts, -flto=thin: calls across parts are inlined" -flto=thin
if build "$zig" build-exe "$tmp/exe" -OReleaseFast -flto=thin -fllvm-parts=4 -j3 --verbose-link \
    "$parts/inline_main.zig" && grep -q -e '--thinlto-jobs=3' "$tmp/build.log"; then
    ok "4 parts, -flto=thin: LLD is given the job limit"
else
    bad "4 parts, -flto=thin: no --thinlto-jobs=3 in the linker command"
fi
# With one part the Zig module has no summary, so `lto_c_add` cannot be imported into its Zig
# caller and stays a function. That control shows that the check can fail.
if [ -z "$nm" ]; then
    skip "4 parts, -flto=thin: a C function is inlined into Zig (nm not found)"
elif build "$zig" build-exe "$tmp/exe" -OReleaseFast -flto=thin --gc-sections "$dir/main.zig" "$dir/add.c" &&
    has_symbol "$tmp/exe" lto_c_add; then
    if build "$zig" build-exe "$tmp/exe" -OReleaseFast -flto=thin -fllvm-parts=4 --gc-sections \
        "$dir/main.zig" "$dir/add.c" && ! has_symbol "$tmp/exe" lto_c_add; then
        ok "4 parts, -flto=thin: a C function is inlined into Zig"
    else
        bad "4 parts, -flto=thin: lto_c_add was not inlined into its Zig caller"
    fi
else
    skip "4 parts, -flto=thin: a C function is inlined into Zig (the control has no such function)"
fi
if [ -n "${LTO_SKIP_CROSS:-}" ]; then
    skip "4 parts, -flto=thin: links for x86_64-windows-gnu and wasm32-wasi (LTO_SKIP_CROSS)"
else
    for target in x86_64-windows-gnu wasm32-wasi; do
        label="4 parts, -flto=thin, link for $target"
        if build "$zig" build-exe "$tmp/cross" -target $target -OReleaseFast -flto=thin -fllvm-parts=4 \
            "$dir/main.zig" "$dir/add.c"; then
            ok "$label"
        else
            bad "$label"
        fi
    done
fi

# 8. `-fllvm-split=thin` without LTO: the compiler runs the thin link itself, over the Zig parts, and
# writes object files, so any linker will do. The only way to optimize across parts on Mach-O.
many_parts -fllvm-split=thin
many_parts -fllvm-split=thin -fno-lld
no_calls "4 parts, -fllvm-split=thin: calls across parts are inlined" -fllvm-split=thin
if [ -n "${LTO_SKIP_CROSS:-}" ]; then
    skip "4 parts, -fllvm-split=thin: link for aarch64-macos (LTO_SKIP_CROSS)"
elif build "$zig" build-exe "$tmp/cross" -target aarch64-macos -OReleaseFast -fllvm-parts=4 \
    -fllvm-split=thin "$dir/main.zig" "$dir/add.c"; then
    ok "4 parts, -fllvm-split=thin: link for aarch64-macos"
else
    bad "4 parts, -fllvm-split=thin: link for aarch64-macos"
fi

# 9. A dynamic library has the same dynamic symbols in every mode: the exports, and not the hidden
# export or anything the parts share.
dyn_symbols() {
    build "$zig" build-lib "$tmp/libmodes.so" -dynamic -OReleaseFast "$@" "$dir/lib.zig" &&
        "$nm" -D --defined-only "$tmp/libmodes.so" | sed 's/^[0-9a-f]* *//' | sort
}
if [ -z "$nm" ]; then
    skip "dynamic symbols of a library (nm not found)"
elif dyn_symbols -fllvm-parts=1 >"$tmp/want" && grep -q ' lto_lib_visible$' "$tmp/want" &&
    grep -q ' lto_lib_var$' "$tmp/want" && ! grep -q 'lto_lib_hidden' "$tmp/want"; then
    for flags in "-fllvm-parts=4" "-fllvm-parts=4 -fllvm-split=thin" "-fllvm-parts=4 -flto=full" \
        "-fllvm-parts=4 -flto=thin"; do
        # shellcheck disable=SC2086 # several options in one word
        if dyn_symbols $flags >"$tmp/got" && cmp -s "$tmp/want" "$tmp/got"; then
            ok "dynamic symbols of a library, $flags"
        else
            bad "dynamic symbols of a library, $flags"
        fi
    done
else
    bad "dynamic symbols of a library with one part"
fi

exit $fail

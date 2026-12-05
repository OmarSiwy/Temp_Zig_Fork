#!/bin/sh
# Tests for -fllvm-parts (issue #9). Needs a compiler built with LLVM; runs natively on ELF.
#
# 1. Each program prints the same with 1, 2, 4 and 16 parts, with and without analysis threads, in
#    Debug, ReleaseSafe and ReleaseFast, with and without debug info.
# 2. In ReleaseFast, every function in the optimized IR is the same on every run with threads.
# 3. Gate 4: a call across parts is still inlined in ReleaseFast.
# 4. In Debug, where each part becomes its own object file, the executable has the same bytes on every
#    run (issue #12), with one analysis thread and with eight.
# 5. Two symbols with one name (issue #8) are an error, and no executable is written. Needs a
#    compiler with debug extensions, which can make that happen.
#
# Usage: test/llvm_parts/run.sh <zig>
set -eu
# Analysis threads default to -j minus one; "default output" here means stock Zig's, one thread.
# Checks that want threads pass --sema-threads, which overrides this.
export ZIG_SEMA_THREADS=1
zig=$1
dir=$(cd "$(dirname "$0")" && pwd)
lib="$dir/../../lib"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0

build() { "$zig" build-exe --zig-lib-dir "$lib" -fllvm -j9 -femit-bin="$tmp/exe" "$@"; }

debug_info_why="debug info names a shared reified type after the first instance (doc/remaining-gaps.md 3.13)"

# Optimized IR and debug info are only sorted where -freproducible is switched on for LLVM output
# (`reproducible_enabled.llvm`); until then those two checks are skipped, not failed.
if build -ODebug -fstrip -fllvm-parts=2 -freproducible "$dir/main.zig" >"$tmp/probe.log" 2>&1; then
    llvm_repro=1
elif grep -q 'freproducible.*is not implemented' "$tmp/probe.log"; then
    llvm_repro=0
else
    echo "FAIL -freproducible probe: $(head -1 "$tmp/probe.log")"
    exit 1
fi

for name in main asm; do
    for mode in Debug ReleaseSafe ReleaseFast; do
        for strip in -fno-strip -fstrip; do
            build -O$mode $strip -fllvm-parts=1 "$dir/$name.zig"
            "$tmp/exe" 2> "$tmp/expected"
            for parts in 2 4 16; do
                for threads in 1 4; do
                    label="$name $mode $strip parts=$parts threads=$threads"
                    if build -O$mode $strip -fllvm-parts=$parts --sema-threads=$threads "$dir/$name.zig" &&
                        "$tmp/exe" 2> "$tmp/actual" && cmp -s "$tmp/expected" "$tmp/actual"; then
                        echo "ok   $label"
                    else
                        echo "FAIL $label"
                        fail=1
                    fi
                done
            done
        done
    done
done

# Same bytes on every run with several parts (issue #12, doc/llvm-determinism.md). Only where
# -freproducible is switched on for LLVM output. Nothing is normalized: with several parts a struct
# type is a literal type, so there are no type names left to hide.
# $1: label, $2: file to hash, relative to $tmp, $3: source. The rest are options. Six builds. An IR
# file is hashed without its module name and source file name, which hold the cache directory. When
# runs differ, the first two different outputs are kept under $TMPDIR/llvm_parts_diffs for diffing
# (CI uploads them).
# sh has no local variables: every name here starts with `sf_`.
same_file() {
    sf_label=$1 sf_file=$2 sf_src=$3
    shift 3
    sf_keep=${TMPDIR:-/tmp}/llvm_parts_diffs/$(printf '%s' "$sf_label" | tr -c 'A-Za-z0-9_-' '_')
    sf_hashes=
    for sf_i in 1 2 3 4 5 6; do
        build "$@" "$sf_src" || { sf_hashes="$sf_hashes build-failed"; continue; }
        sf_hash=$(grep -av -e '^; ModuleID' -e '^source_filename' "$tmp/$sf_file" | sha256sum | cut -c1-16)
        case " $sf_hashes " in
            *" $sf_hash "*) ;;
            *) mkdir -p "$sf_keep" && cp "$tmp/$sf_file" "$sf_keep/$sf_i-$sf_hash" ;;
        esac
        sf_hashes="$sf_hashes $sf_hash"
    done
    sf_count=$(printf '%s\n' $sf_hashes | sort -u | wc -l)
    if [ "$sf_count" -eq 1 ] && [ "${sf_hashes#*build-failed}" = "$sf_hashes" ]; then
        echo "ok   $sf_label"
        rm -rf "$sf_keep"
    else
        echo "FAIL $sf_label: $sf_count different outputs in 6 runs (kept in $sf_keep)"
        fail=1
    fi
}
# Debug information is not the same on every run yet: a reified type that several generic instances
# share (std.meta.FieldEnum of two structs with the same field names) is named after whichever
# instance made it first (doc/remaining-gaps.md 3.13). Checks with debug information skip until then.
if [ "$llvm_repro" -eq 0 ]; then
    echo "skip same bytes on every run with several parts (-freproducible is not switched on for LLVM yet)"
else
    for name in main shapes; do
        # What the optimizer is given: -femit-llvm-ir joins the parts, and Debug changes nothing.
        same_file "$name: joined module before optimization" ir.ll "$dir/$name.zig" \
            -ODebug -fstrip -fllvm-parts=8 --sema-threads=8 -femit-llvm-ir="$tmp/ir.ll"
        echo "skip $name: joined module before optimization, with debug info ($debug_info_why)"
        same_file "$name: optimized IR" ir.ll "$dir/$name.zig" \
            -OReleaseFast -fstrip -fllvm-parts=8 --sema-threads=8 -femit-llvm-ir="$tmp/ir.ll"
    done
    # The executable in each mode of the table in doc/parallel-sema.md.
    for mode in "-OReleaseFast -fstrip" "-OReleaseSafe -fstrip" \
        "-OReleaseFast -fstrip -fllvm-split=thin" "-OReleaseFast -fstrip -flto=full" \
        "-OReleaseFast -fstrip -flto=thin" "-ODebug -fstrip -flto=thin"; do
        for name in main shapes; do
            # shellcheck disable=SC2086 # the mode is several words
            same_file "$name $mode, 8 parts: same executable" exe "$dir/$name.zig" $mode -fllvm-parts=8 --sema-threads=8
        done
    done
    # 1 job = N jobs. The thread count is left automatic: given as 1 explicitly, made-up names use
    # stock Zig's counters, and with N hashes (doc/parallel-sema.md, difference 5).
    one_job() {
        env -u ZIG_SEMA_THREADS "$zig" build-exe --zig-lib-dir "$lib" -fllvm -femit-bin="$tmp/exe" \
            -fllvm-parts=8 "$@" "$dir/shapes.zig" && sha256sum <"$tmp/exe"
    }
    for mode in "-ODebug -fstrip" "-OReleaseFast -fstrip"; do
        # shellcheck disable=SC2086 # the mode is several words
        if [ "$(one_job -j1 $mode)" = "$(one_job -j9 $mode)" ]; then
            echo "ok   $mode, 8 parts: -j1 and -j9 give the same executable"
        else
            echo "FAIL $mode, 8 parts: -j1 and -j9 give different executables"
            fail=1
        fi
    done
fi

# More parts than `-j` allows threads: the split still gives every part its object.
build -OReleaseFast -fllvm-parts=1 "$dir/main.zig" && "$tmp/exe" 2>"$tmp/expected"
if build -OReleaseFast -fllvm-parts=8 -j2 "$dir/main.zig" && "$tmp/exe" 2>"$tmp/actual" &&
    cmp -s "$tmp/expected" "$tmp/actual"; then
    echo "ok   ReleaseFast, 8 parts with -j2"
else
    echo "FAIL ReleaseFast, 8 parts with -j2"
    fail=1
fi

# With several parts functions reach each part in the order the threads finish them, also with one
# analysis thread. Each part is sorted before it is compiled, so that order must not show.
# $1: label. The rest are options.
same_bytes() {
    label=$1
    shift
    count=$(for i in 1 2 3 4 5 6 7 8 9 10; do
        build "$@" "$dir/main.zig" && sha256sum <"$tmp/exe"
    done | sort -u | wc -l)
    if [ "$count" -eq 1 ]; then echo "ok   $label"; else
        echo "FAIL $label: $count different executables in 10 runs"
        fail=1
    fi
}
for threads in 1 8; do
    same_bytes "Debug, stripped, 8 parts, threads=$threads: same bytes on every run" \
        -ODebug -fstrip -fllvm-parts=8 --sema-threads=$threads
done
# The same with debug information: a compile unit's lists of globals and enumerations are sorted.
for threads in 1 8; do
    if [ "$llvm_repro" -eq 0 ]; then
        echo "skip Debug, with debug info, 8 parts, threads=$threads (-freproducible is not switched on for LLVM yet)"
        continue
    fi
    if [ "$threads" -gt 1 ]; then
        echo "skip Debug, with debug info, 8 parts, threads=$threads ($debug_info_why)"
        continue
    fi
    same_bytes "Debug, with debug info, 8 parts, threads=$threads: same bytes on every run" \
        -ODebug -fno-strip -fllvm-parts=8 --sema-threads=$threads
done

build -OReleaseFast -fstrip -fllvm-parts=8 -femit-llvm-ir="$tmp/inline.ll" "$dir/inline_main.zig"
# The function keeps its own name, or takes that of its alias.
sed -n '/^define .*@"*inline_\(main\.\)*sum/,/^}/p' "$tmp/inline.ll" > "$tmp/sum.ll"
if grep -q 'ret i32' "$tmp/sum.ll"; then
    if grep -v '@llvm\.' "$tmp/sum.ll" | grep -q 'call '; then
        echo "FAIL a call across parts was not inlined"
        fail=1
    else
        echo "ok   calls across parts are inlined"
    fi
else
    echo "FAIL did not find the function to check"
    fail=1
fi

# Two different things with one content hash get one symbol name. `--debug-llvm-name-clash` makes
# that happen at the last moment it can, while the parts are flushed, where an error no longer
# stops the build by itself.
rm -f "$tmp/exe"
if build -ODebug -fllvm-parts=4 --debug-llvm-name-clash "$dir/main.zig" 2>"$tmp/clash.log"; then
    if grep -q 'has no effect' "$tmp/clash.log"; then
        echo "skip an LLVM name clash is an error and leaves no output (no debug extensions)"
    else
        echo "FAIL an LLVM name clash did not fail the build"
        fail=1
    fi
elif ! grep -q "got the LLVM symbol name '__zig_debug_name_clash'" "$tmp/clash.log"; then
    echo "FAIL an LLVM name clash failed the build with another error: $(head -1 "$tmp/clash.log")"
    fail=1
elif [ -e "$tmp/exe" ]; then
    echo "FAIL an LLVM name clash left an executable"
    fail=1
else
    echo "ok   an LLVM name clash is an error and leaves no output"
fi
exit $fail

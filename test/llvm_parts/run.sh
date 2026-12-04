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

# Names of struct types are not covered by the guarantee: LLVM numbers duplicates. They do not matter
# to the optimizer, so drop them. Debug info is not covered either (P11), so build without it.
if [ "$llvm_repro" -eq 0 ]; then
    echo "skip optimized IR is the same on every run (-freproducible is not switched on for LLVM yet)"
else
hashes=$(for i in 1 2 3 4 5 6; do
    build -OReleaseFast -fstrip -fllvm-parts=8 --sema-threads=8 -femit-llvm-ir="$tmp/$i.ll" "$dir/main.zig"
    grep -v -e '^source_filename' -e '^; ModuleID' -e '^%.* = type ' "$tmp/$i.ll" |
        sed -E 's/%"[^"]*"/%T/g; s/%[A-Za-z_][A-Za-z0-9_.$-]*/%T/g' | md5sum
done | sort -u | wc -l)
if [ "$hashes" -eq 1 ]; then echo "ok   optimized IR is the same on every run"; else
    echo "FAIL optimized IR: $hashes different outputs in 6 runs"
    fail=1
fi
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

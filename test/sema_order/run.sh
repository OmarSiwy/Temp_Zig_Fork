#!/bin/sh
# Order-independence tests for parallel semantic analysis (issues #3, #5, #8).
#
# For each example, the compiler's output (errors and @compileLog text, line:column removed) must
# be the same under 16 shuffled analysis orders and under 6 runs with 4 analysis threads.
# If it compiles with default settings, it must compile under every order as well: comparing the
# orders only with each other misses a mistake that all of them make.
# With default settings the output must match a reference compiler, if one is given.
#
# Usage: test/sema_order/run.sh <zig> [reference-zig]
set -eu
# Analysis threads default to -j minus one; "default output" here means stock Zig's, one thread.
# Checks that want threads pass --sema-threads, which overrides this.
export ZIG_SEMA_THREADS=1
zig=$1
ref=${2:-}
dir=$(cd "$(dirname "$0")" && pwd)
lib="$dir/../../lib"
fail=0

out() { "$@" 2>&1 | sed -E 's/[0-9]+:[0-9]+/L:C/g' | md5sum | cut -d' ' -f1; }

for f in "$dir"/*.zig; do
    name=$(basename "$f")
    if [ -n "$ref" ]; then
        a=$(out "$ref" build-obj -fno-emit-bin --zig-lib-dir "$lib" "$f")
        b=$(out "$zig" build-obj -fno-emit-bin --zig-lib-dir "$lib" "$f")
        if [ "$a" != "$b" ]; then echo "FAIL $name: default output differs from reference"; fail=1; fi
    fi
    results=$(
        for s in $(seq 1 16); do out "$zig" build-obj -fno-emit-bin --zig-lib-dir "$lib" --debug-sema-order=shuffle:$s "$f"; done
        for r in $(seq 1 6); do out "$zig" build-obj -fno-emit-bin --zig-lib-dir "$lib" -j4 --sema-threads=4 "$f"; done
    )
    n=$(echo "$results" | sort -u | wc -l)
    if [ "$n" -ne 1 ]; then
        echo "FAIL $name: $n different outputs"; fail=1
    elif "$zig" build-obj -fno-emit-bin --zig-lib-dir "$lib" "$f" >/dev/null 2>&1 &&
        ! "$zig" build-obj -fno-emit-bin --zig-lib-dir "$lib" --debug-sema-order=shuffle:1 "$f" >/dev/null 2>&1; then
        echo "FAIL $name: compiles with default settings, but not under another order"; fail=1
    else
        echo "ok   $name"
    fi
done

# Symbol names (issue #8), from the self-hosted ELF linker: same set for every order.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# $1: name of the example. The rest are options.
symbols() {
    src=$1
    shift
    "$zig" build-obj -target x86_64-linux -fno-llvm -fno-lld -fnew-linker --zig-lib-dir "$lib" \
        -femit-bin="$tmp/symbols.o" "$@" "$dir/$src.zig" || { echo "build failed: $*"; return; }
    nm "$tmp/symbols.o" | sed -E 's/^[0-9a-f]* *//' | sort
}
check_symbols() {
    symbols "$@" >"$tmp/got"
    if ! cmp -s "$tmp/want" "$tmp/got"; then
        echo "FAIL symbols: $* differs"; fail=1; symbols_ok=0
        diff "$tmp/want" "$tmp/got" | head -20
    fi
}
# $1: name of the example. The rest are kinds of names that must have a hash.
compare_symbols() {
    example=$1
    shift
    symbols_ok=1
    symbols "$example" --debug-sema-order=shuffle:1 >"$tmp/want"
    for kind in "$@"; do
        grep -Eq "${kind}([a-z_]+_)?[0-9a-f]{16}\$" "$tmp/want" ||
            { echo "FAIL symbols: no hashed $kind name in $example"; fail=1; symbols_ok=0; }
    done
    for s in $(seq 2 16); do check_symbols "$example" --debug-sema-order=shuffle:$s; done
    for r in $(seq 1 6); do check_symbols "$example" -j4 --sema-threads=4; done
    if [ "$symbols_ok" -eq 1 ]; then echo "ok   symbol names of $example"; fi
}
compare_symbols symbols __anon_ __lazy_
compare_symbols deep_list __anon_ byValue__func_ byType__func_

# Reified types are found by a hash (issue #8). If two of them collide, a Debug compiler must panic
# instead of making them one type. Without the collision each program must compile.
# $1: name, $2: an expression for a type made from `names`.
check_reify() {
    cat >"$tmp/reify.zig" <<EOF
fn T(comptime names: []const []const u8) type {
    return $2;
}
comptime {
    if (T(&.{ "ab", "c" }) == T(&.{ "a", "bc" })) @compileError("types with different fields are equal");
}
EOF
    for order in default shuffle:1; do
        "$zig" build-obj -fno-emit-bin --zig-lib-dir "$lib" --debug-sema-order=$order "$tmp/reify.zig" ||
            { echo "FAIL reify $1: does not compile, order $order"; fail=1; return; }
        "$zig" build-obj -fno-emit-bin --zig-lib-dir "$lib" --debug-sema-order=$order \
            --debug-reify-hash-collide "$tmp/reify.zig" >"$tmp/reify.log" 2>&1 || true
        if grep -q 'reify-hash-collide has no effect' "$tmp/reify.log"; then
            echo "skip reify $1: not a Debug compiler"; return
        elif ! grep -q "two reified types have the same type_hash: 'reify.T" "$tmp/reify.log"; then
            echo "FAIL reify $1: collision not noticed, order $order"; head -3 "$tmp/reify.log"; fail=1; return
        fi
    done
    echo "ok   reify $1"
}
check_reify enum '@Enum(u8, .exhaustive, names, &.{ 0, 1 })'
check_reify struct '@Struct(.auto, null, names, &.{ u8, u8 }, &@splat(.{}))'
check_reify union '@Union(.auto, null, names, &.{ u8, u8 }, &@splat(.{}))'
check_reify "anonymous struct" '@TypeOf(.{ .names = names })'
exit $fail

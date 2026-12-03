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
symbols() {
    "$zig" build-obj -target x86_64-linux -fno-llvm -fno-lld -fnew-linker --zig-lib-dir "$lib" \
        -femit-bin="$tmp/symbols.o" "$@" "$dir/symbols.zig" || { echo "build failed: $*"; return; }
    nm "$tmp/symbols.o" | sed -E 's/^[0-9a-f]* *//' | sort
}
symbols --debug-sema-order=shuffle:1 >"$tmp/want"
for kind in __anon_ __lazy_; do
    grep -Eq "${kind}([a-z_]+_)?[0-9a-f]{16}\$" "$tmp/want" || { echo "FAIL symbols: no hashed $kind name"; fail=1; }
done
symbols_ok=1
check_symbols() {
    symbols "$@" >"$tmp/got"
    if ! diff "$tmp/want" "$tmp/got"; then echo "FAIL symbols: $* differs"; fail=1; symbols_ok=0; fi
}
for s in $(seq 2 16); do check_symbols --debug-sema-order=shuffle:$s; done
for r in $(seq 1 6); do check_symbols -j4 --sema-threads=4; done
if [ "$symbols_ok" -eq 1 ]; then echo "ok   symbol names"; fi
exit $fail

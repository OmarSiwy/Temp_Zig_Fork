#!/bin/sh
# Tests of the new ELF linker (`-fnew-linker`) with the self-hosted x86_64 backend: the TLS fix, and
# the same bytes on every run with analysis threads (fork issue #12). Prints one `ok`, `FAIL` or
# `skip` line per check.
#
# The reproducibility checks skip themselves while the compiler still refuses `-freproducible` for
# this configuration (`Zcu.SemaParallel.reproducibleSupported`). Those of dynamic linking (5 to 7)
# need `reproducible_enabled.elf2_dynamic`. On the d924f83bf branch the new ELF linker has no
# reproducible layout, so all of them skip and only the TLS check runs.
#
# Usage: test/elf_repro/run.sh <zig>
set -eu
zig=$1
dir=$(cd "$(dirname "$0")" && pwd)
lib="$dir/../../lib"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
runs=${ELF_REPRO_RUNS:-10}

ok() { echo "ok   $*"; }
bad() {
    echo "FAIL $*"
    fail=1
}
skip() { echo "skip $*"; }

# $1: build-exe or build-lib, $2: output path. The rest are options.
build() {
    command=$1
    out=$2
    shift 2
    "$zig" "$command" --zig-lib-dir "$lib" --global-cache-dir "$tmp/global" --cache-dir "$tmp/local" \
        -fno-llvm -fno-lld -fnew-linker -j9 -femit-bin="$out" "$@" >"$tmp/build.log" 2>&1
}
# The self-hosted backend this linker is tested with. Its programs only run on such a host.
target="-target x86_64-linux"
if [ "$(uname -s)-$(uname -m)" = Linux-x86_64 ]; then can_run=1; else can_run=0; fi
unsupported() { grep -q -e 'freproducible.*is not implemented' "$tmp/build.log"; }

# $1: label, $2: what the program must print, or `-` if it cannot run here. The rest are options
# and sources. Builds with 8 analysis threads $runs times: one executable, and it still works.
same_bytes() {
    label=$1
    want=$2
    shift 2
    # shellcheck disable=SC2086 # two words
    if ! build build-exe "$tmp/exe" $target -freproducible --sema-threads=8 "$@"; then
        if unsupported; then skip "$label (-freproducible is not switched on for this output yet)"; else
            bad "$label (does not build: $(head -1 "$tmp/build.log"))"
        fi
        return
    fi
    if [ "$want" != - ] && [ "$can_run" -eq 1 ] && [ "$("$tmp/exe" 2>&1)" != "$want" ]; then
        bad "$label (wrong output)"
        return
    fi
    count=$(for i in $(seq 1 "$runs"); do
        # shellcheck disable=SC2086
        build build-exe "$tmp/exe" $target -freproducible --sema-threads=8 "$@" && sha256sum <"$tmp/exe"
    done | sort -u | wc -l)
    if [ "$count" -eq 1 ]; then ok "$label"; else bad "$label: $count different files in $runs runs"; fi
}

# 1. Both GOT entries of a TLSGD pair are counted and written. Uses the host's C library and its
# dynamic loader, which not every host lets the compiler find.
if [ "$can_run" -eq 1 ] &&
    build build-lib "$tmp/libtls.so" -dynamic -fPIC -lc -cflags -ftls-model=global-dynamic -- "$dir/tls.c" &&
    build build-exe "$tmp/tls" -lc "$dir/tls_main.zig" "$tmp/libtls.so"; then
    status=0
    output=$(LD_LIBRARY_PATH="$tmp" "$tmp/tls" 2>&1) || status=$?
    if [ "$output" = "a: 11, b: 22" ]; then
        ok "general-dynamic TLS through a dynamic library"
    elif [ "$status" -eq 126 ] || [ "$status" -eq 127 ]; then
        skip "general-dynamic TLS through a dynamic library (the program cannot be started here)"
    else
        bad "general-dynamic TLS through a dynamic library (printed: $output)"
    fi
else
    skip "general-dynamic TLS through a dynamic library (cannot link libc dynamically here)"
fi

# 2. A static, stripped executable.
same_bytes "static executable: same bytes on every run" "sections 11 31 51" -fstrip "$dir/sections.zig"

# 3. Sections that a `linksection` creates: their headers are in the order of their names.
# shellcheck disable=SC2086
if ! command -v readelf >/dev/null 2>&1; then
    skip "linksection sections are in name order (readelf not found)"
elif build build-exe "$tmp/exe" $target -freproducible --sema-threads=8 -fstrip "$dir/sections.zig"; then
    names=$(readelf -SW "$tmp/exe" | grep -o '\.repro_[a-z_]*' | tr '\n' ' ')
    want=".repro_alpha .repro_alpha_text .repro_mid .repro_mid_text .repro_zeta .repro_zeta_text "
    if [ "$names" = "$want" ]; then ok "linksection sections are in name order"; else
        bad "linksection sections are in the order: $names"
    fi
elif unsupported; then
    skip "linksection sections are in name order (-freproducible is not switched on yet)"
else
    bad "linksection sections are in name order (does not build)"
fi

# 4. Objects compiled from C reach the linker in the order in which they were finished. With
# -freproducible they are held until all are there, and loaded by name; these two have one name.
same_bytes "two C objects with one basename: same bytes on every run" "util 5 12" -fstrip \
    "$dir/c_main.zig" "$dir/a/util.c" "$dir/b/util.c"

# $1: what "$tmp/out" must print. The rest is its environment. A program that cannot be started here
# (no dynamic loader for it) passes.
prints() {
    want_out=$1
    shift
    status=0
    output=$(env "$@" "$tmp/out" 2>&1) || status=$?
    [ "$output" = "$want_out" ] || [ "$status" -eq 126 ] || [ "$status" -eq 127 ]
}

# $1: label, $2: build-exe or build-lib, $3: what the program must print, or `-` if it is not run,
# $4: where it finds its shared library. The rest are options and sources.
#
# The tables of dynamic linking are built again when the file is written, so the file must not show
# in which order the linker heard of things. Eight threads give orders that depend on timing. One
# thread with analysis reversed or shuffled gives chosen ones. All of them must write the same bytes.
no_history() {
    label=$1
    command=$2
    want=$3
    libdir=$4
    shift 4
    if ! build "$command" "$tmp/out" "$@"; then
        skip "$label (cannot be built here, with or without -freproducible)"
        return
    fi
    if ! build "$command" "$tmp/out" -freproducible --sema-threads=8 "$@"; then
        if unsupported; then skip "$label (-freproducible is not switched on for this output yet)"; else
            bad "$label (does not build: $(head -1 "$tmp/build.log"))"
        fi
        return
    fi
    if [ "$want" != - ] && [ "$can_run" -eq 1 ]; then
        if ! prints "$want" LD_LIBRARY_PATH="$libdir" || ! prints "$want" LD_LIBRARY_PATH="$libdir" LD_BIND_NOW=1; then
            bad "$label (wrong output: $output)"
            return
        fi
    fi
    count=$({
        for order in reverse shuffle:1 shuffle:2 shuffle:3 shuffle:4; do
            build "$command" "$tmp/out" -freproducible --debug-sema-order=$order "$@" &&
                sha256sum <"$tmp/out" || echo "$order does not build"
        done
        for i in $(seq 1 "$runs"); do
            build "$command" "$tmp/out" -freproducible --sema-threads=8 "$@" &&
                sha256sum <"$tmp/out" || echo "run $i does not build"
        done
    } | sort -u | wc -l)
    if [ "$count" -ne 1 ]; then
        bad "$label: $count different files in $((runs + 5)) builds"
    elif command -v readelf >/dev/null 2>&1 && readelf -rW "$tmp/out" | grep -q '_NONE'; then
        bad "$label: a free entry is left in a relocation table"
    else
        ok "$label"
    fi
}

# 5. A static PIE: `.dynsym` and relative relocations, no shared library.
# shellcheck disable=SC2086
no_history "static PIE: no trace of arrival order" build-exe "sections 11 31 51" "$tmp" \
    $target -fstrip -fPIE "$dir/sections.zig"

# 6. A shared library, and executables that use it, without libc. Not run: without libc nothing sets
# up thread-local storage for the library.
# shellcheck disable=SC2086
no_history "shared library: no trace of arrival order" build-lib - "$tmp" \
    $target -fstrip -dynamic "$dir/dyn_lib.zig"
# shellcheck disable=SC2086
if build build-lib "$tmp/libdyn_lib.so" $target -fstrip -dynamic "$dir/dyn_lib.zig"; then
    for pie in -fno-PIE -fPIE; do
        no_history "dynamic executable, $pie: no trace of arrival order" build-exe - "$tmp" \
            $target -fstrip $pie "$dir/dyn.zig" "$tmp/libdyn_lib.so"
    done
else
    skip "dynamic executable: no trace of arrival order (the shared library does not build here)"
fi

# 7. The same with the host's C library, where the program also runs: symbol versions, and `atoi`,
# which libc defines as well.
mkdir "$tmp/c"
if [ "$can_run" -eq 1 ] && build build-lib "$tmp/c/libdyn_lib.so" -fstrip -dynamic -lc "$dir/dyn_lib.zig"; then
    for pie in -fno-PIE -fPIE; do
        no_history "dynamic executable with libc, $pie: no trace of arrival order" build-exe \
            "dyn 107 5 41 6 5" "$tmp/c" -fstrip $pie -lc "$dir/dyn.zig" "$tmp/c/libdyn_lib.so"
    done
else
    skip "dynamic executable with libc: no trace of arrival order (cannot link libc dynamically here)"
fi

exit $fail

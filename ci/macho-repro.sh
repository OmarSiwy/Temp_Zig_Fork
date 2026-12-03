#!/bin/sh
# Mach-O output has the same bytes on every run (fork issue #12). Runs on Linux by cross-compiling
# and on macOS natively. Prints one `ok`, `FAIL` or `skip` line per group of builds.
#
# A group is one program in one mode with one number of analysis threads and LLVM parts, built
# several times, every time with an empty local cache, so that the program is really compiled again,
# and a shared global cache, so that compiler-rt is built once. A group passes if all its builds
# have one sha256. On macOS without a target, each build is also checked with `codesign -v` and run,
# and must print what the first build of that program printed.
#
# Usage: ci/macho-repro.sh <zig> [target]
#   target   for example aarch64-macos: cross-compile, do not run. Default: the host, which must be
#            macOS.
# Environment:
#   MACHO_REPRO_RUNS     builds per group (default 6)
#   MACHO_REPRO_CONFIGS  groups as threads:parts or threads:parts:thin (default
#                        "1:1 1:3 3:3 3:3:thin"); `thin` is -fllvm-split=thin, ReleaseFast only
#   MACHO_REPRO_STRIP    if set, build with -fstrip: the bytes then do not contain source paths, so
#                        two hosts can be compared
#   MACHO_REPRO_HASHES   a file that receives one "sha256 group" line per passing group
#   MACHO_REPRO_BREAK    if set, a random byte is appended to every output. Every group must then
#                        fail: this tests the test.
set -eu
zig=${1:?usage: ci/macho-repro.sh <zig> [target]}
target=${2:-}
root=$(cd "$(dirname "$0")/.." && pwd)
runs=${MACHO_REPRO_RUNS:-6}
configs=${MACHO_REPRO_CONFIGS:-1:1 1:3 3:3 3:3:thin}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0

if [ -z "$target" ] && [ "$(uname -s)" != Darwin ]; then
    echo "skip all groups: without a target this script needs macOS"
    exit 0
fi
if [ -n "${MACHO_REPRO_HASHES:-}" ]; then : >"$MACHO_REPRO_HASHES"; fi

sha() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1
}

# $1: output, $2: local cache directory. The rest: the command (build-exe or build-lib) and options.
build() {
    out=$1
    cache=$2
    shift 2
    rm -rf "$cache"
    # shellcheck disable=SC2086 # the options are words
    "$zig" "$@" --zig-lib-dir "$root/lib" --global-cache-dir "$tmp/global" --cache-dir "$cache" \
        ${target:+-target $target} ${MACHO_REPRO_STRIP:+-fstrip} -fllvm -j4 -femit-bin="$out" \
        >"$tmp/build.log" 2>&1 || return 1
    if [ -n "${MACHO_REPRO_BREAK:-}" ]; then head -c 1 /dev/urandom >>"$out"; fi
}

# $1: name of the program, $2: `run` if it is an executable. The rest: command, options and sources.
# One group per mode and configuration.
program() {
    name=$1
    kind=$2
    shift 2
    for mode in Debug ReleaseFast; do
        for config in $configs; do
            threads=${config%%:*}
            rest=${config#*:}
            parts=${rest%%:*}
            split=
            case $rest in *:thin)
                [ "$mode" = ReleaseFast ] || continue
                split=-fllvm-split=thin
                ;;
            esac
            group="$name $mode threads=$threads parts=$parts${split:+ thin}"
            : >"$tmp/hashes"
            state=ok
            for i in $(seq 1 "$runs"); do
                # shellcheck disable=SC2086
                if ! build "$tmp/out" "$tmp/local" "$@" -O$mode --sema-threads="$threads" \
                    -fllvm-parts="$parts" $split; then
                    if grep -q 'freproducible.*is not implemented' "$tmp/build.log"; then
                        state="skip (-freproducible is not switched on for Mach-O yet)"
                    else
                        state="FAIL (build $i: $(head -1 "$tmp/build.log"))"
                    fi
                    break
                fi
                sha "$tmp/out" >>"$tmp/hashes"
                [ -z "$target" ] || continue
                if command -v codesign >/dev/null 2>&1 && ! codesign -v "$tmp/out" 2>/dev/null; then
                    state="FAIL (build $i: codesign -v)"
                    break
                fi
                [ "$kind" = run ] || continue
                "$tmp/out" >"$tmp/printed" 2>&1 || {
                    state="FAIL (build $i: the program failed)"
                    break
                }
                [ -f "$tmp/expected-$name" ] || cp "$tmp/printed" "$tmp/expected-$name"
                cmp -s "$tmp/printed" "$tmp/expected-$name" || {
                    state="FAIL (build $i: the program printed something else)"
                    break
                }
            done
            count=$(sort -u "$tmp/hashes" | wc -l | tr -d ' ')
            if [ "$state" = ok ] && [ "$count" -ne 1 ]; then
                state="FAIL ($count different files in $runs builds)"
            fi
            case $state in
            ok)
                echo "ok   $group"
                if [ -n "${MACHO_REPRO_HASHES:-}" ]; then
                    echo "$(head -1 "$tmp/hashes") $group" >>"$MACHO_REPRO_HASHES"
                fi
                ;;
            skip*) echo "skip $group ${state#skip }" ;;
            *)
                echo "FAIL $group ${state#FAIL }"
                fail=1
                ;;
            esac
        done
    done
}

program parts run build-exe "$root/test/llvm_parts/main.zig"
program zig_and_c run build-exe "$root/test/lto/main.zig" "$root/test/lto/add.c"
# Two objects with one basename: only -freproducible orders them (the tie-break in MachO.flush).
program same_basename run build-exe -freproducible "$root/test/elf_repro/c_main.zig" \
    "$root/test/elf_repro/a/util.c" "$root/test/elf_repro/b/util.c"
program dylib lib build-lib -dynamic "$root/test/lto/lib.zig"

exit $fail

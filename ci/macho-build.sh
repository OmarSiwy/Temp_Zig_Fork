#!/bin/sh
# Builds the two compilers the Mach-O check needs, on Linux (fork issue #12, step A3):
#   $OUT/native/bin/zig   runs here, and cross-compiles the test programs
#   $OUT/macos/bin/zig    for aarch64-macos, to be run on a macOS runner
# The macOS runner has too little memory to build the compiler itself.
#
# Both link against upstream's prebuilt LLVM, which is downloaded once and checked against a
# sha256 before anything is unpacked. The hashes come from the caller: the workflow states them.
#
# Usage: ci/macho-build.sh
# Environment (all required):
#   DEPS_DIR            where the archives are kept and unpacked (cached between runs)
#   OUT                 where the two compilers go
#   DEPS_LINUX_SHA256   of zig+llvm+lld+clang-x86_64-linux-musl-$DEPS_VERSION.tar.xz
#   DEPS_MACOS_SHA256   of zig+llvm+lld+clang-aarch64-macos-none-$DEPS_VERSION.tar.xz
set -eu
: "${DEPS_DIR:?}" "${OUT:?}" "${DEPS_LINUX_SHA256:?}" "${DEPS_MACOS_SHA256:?}"
# The version the scripts in ci/ use.
DEPS_VERSION="0.18.0-dev.92+1e1964473"
MCPU=baseline
root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$DEPS_DIR" "$OUT"

# $1: target of the archive, $2: its sha256. Prints the directory it unpacks to.
fetch() {
    name="zig+llvm+lld+clang-$1-$DEPS_VERSION"
    if [ ! -d "$DEPS_DIR/$name" ]; then
        archive="$DEPS_DIR/$name.tar.xz"
        [ -f "$archive" ] || curl --fail --location --silent --show-error \
            --output "$archive" "https://ziglang.org/deps/$name.tar.xz"
        # Nothing is unpacked, let alone run, before this passes.
        echo "$2  $archive" | sha256sum --check --status || {
            echo "sha256 of $archive is not $2" >&2
            rm -f "$archive"
            exit 1
        }
        tar -x -f "$archive" -C "$DEPS_DIR"
        rm -f "$archive"
    fi
    echo "$DEPS_DIR/$name"
}
linux_prefix=$(fetch x86_64-linux-musl "$DEPS_LINUX_SHA256")
macos_prefix=$(fetch aarch64-macos-none "$DEPS_MACOS_SHA256")
bootstrap_zig="$linux_prefix/bin/zig"

export ZIG_GLOBAL_CACHE_DIR="$root/zig-global-cache"
export ZIG_LOCAL_CACHE_DIR="$root/zig-local-cache"

# The native compiler, as ci/x86_64-linux-release.sh builds it.
TARGET=x86_64-linux-musl
mkdir -p "$root/build-release"
cd "$root/build-release"
cmake .. \
    -DCMAKE_INSTALL_PREFIX="stage3-release" \
    -DCMAKE_PREFIX_PATH="$linux_prefix" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$bootstrap_zig;cc;-target;$TARGET;-mcpu=$MCPU" \
    -DCMAKE_CXX_COMPILER="$bootstrap_zig;c++;-target;$TARGET;-mcpu=$MCPU" \
    -DZIG_TARGET_TRIPLE="$TARGET" \
    -DZIG_TARGET_MCPU="$MCPU" \
    -DZIG_STATIC=ON \
    -DZIG_NO_LIB=ON
cmake --build . --target install --parallel "$(nproc)"
mkdir -p "$OUT/native/bin"
cp stage3-release/bin/zig "$OUT/native/bin/zig"

# The runner's disk holds two archives and one build tree, not two.
cd "$root"
rm -rf "$root/build-release" "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"

# The same source for macOS. Must be set only now: `zig cc` above has its own lib directory.
export ZIG_LIB_DIR="$root/lib"
"$OUT/native/bin/zig" build \
    --prefix "$OUT/macos" \
    --search-prefix "$macos_prefix" \
    -Dtarget=aarch64-macos-none \
    -Dcpu=$MCPU \
    -Doptimize=ReleaseFast \
    -Dstrip \
    -Denable-llvm \
    -Dno-lib \
    -Duse-zig-libcxx
rm -rf "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"
test -x "$OUT/macos/bin/zig"

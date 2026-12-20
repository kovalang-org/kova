#!/bin/sh
# Run inside an isolated source copy with vendor/aro alongside src.
set -eu
export ZIG_LOCAL_CACHE_DIR=$PWD/local-cache ZIG_GLOBAL_CACHE_DIR=$PWD/global-cache
test "$(zig version)" = 0.17.1
prefix=
archive=raw.a
case "$1" in
    linux-x86_64) set -- -target x86_64-linux-gnu.2.34 -mcpu baseline ;;
    linux-arm64) prefix=aarch64-linux-gnu-; set -- -target aarch64-linux-gnu.2.34 -mcpu baseline ;;
    # Zig already emits deterministic Darwin members with basename-only names.
    macos-arm64) archive=libkova_cread.a; set -- -target aarch64-macos.15.0 -mcpu baseline -j1 ;;
    linux-x86_64-native) set -- ;;
    *) exit 2 ;;
esac
zig translate-c "$@" -lc -Ofast vendor/aro/kova_cread.h > binding.zig
zig build-lib "$@" -fstrip -fPIC -Ofast --dep cread_c --dep aro --dep aro_headers \
    -Mroot=src/c_header_shim.zig -Ofast -Mcread_c=binding.zig \
    -Ofast --dep build_options --dep system_defaults -Maro=vendor/aro/aro.zig \
    -Maro_headers=vendor/aro/builtin_headers.zig -Mbuild_options=vendor/aro/build_options.zig \
    -Msystem_defaults=vendor/aro/system_defaults.zig -lc --name kova_cread -static \
    -fcompiler-rt -femit-bin="$archive"
if [ "$archive" = raw.a ]; then sh pack.sh "$prefix"; fi
cp vendor/aro/kova_cread.h .
sha256sum binding.zig libkova_cread.a kova_cread.h

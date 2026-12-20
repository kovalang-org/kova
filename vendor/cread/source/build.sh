#!/bin/sh
# Run inside an isolated source copy with vendor/aro alongside src.
set -eu
export ZIG_LOCAL_CACHE_DIR=$PWD/local-cache ZIG_GLOBAL_CACHE_DIR=$PWD/global-cache
test "$(zig version)" = 0.17.1
prefix=
case "$1" in
    linux-x86_64) set -- -target x86_64-linux-gnu.2.34 -mcpu baseline ;;
    linux-arm64) prefix=aarch64-linux-gnu-; set -- -target aarch64-linux-gnu.2.34 -mcpu baseline ;;
    linux-x86_64-native) set -- ;;
    *) exit 2 ;;
esac
zig translate-c "$@" -lc -Ofast vendor/aro/kova_cread.h > binding.zig
zig build-lib "$@" -fstrip -fPIC -Ofast --dep cread_c --dep aro --dep aro_headers \
    -Mroot=src/c_header_shim.zig -Ofast -Mcread_c=binding.zig \
    -Ofast --dep build_options --dep system_defaults -Maro=vendor/aro/aro.zig \
    -Maro_headers=vendor/aro/builtin_headers.zig -Mbuild_options=vendor/aro/build_options.zig \
    -Msystem_defaults=vendor/aro/system_defaults.zig -lc --name kova_cread -static \
    -fcompiler-rt -femit-bin=raw.a
sh pack.sh "$prefix"
cp vendor/aro/kova_cread.h .
sha256sum binding.zig libkova_cread.a kova_cread.h

#!/bin/sh
# Run inside an isolated source copy with vendor/aro and src/c_table/kova_cread.h alongside src.
set -eu
export ZIG_LOCAL_CACHE_DIR=$PWD/local-cache ZIG_GLOBAL_CACHE_DIR=$PWD/global-cache
test "$(zig version)" = 0.17.1
prefix=
archive=raw.a
target=$1
case "$1" in
    linux-x86_64) set -- -target x86_64-linux-gnu.2.34 -mcpu baseline ;;
    linux-arm64) prefix=aarch64-linux-gnu-; set -- -target aarch64-linux-gnu.2.34 -mcpu baseline ;;
    # Zig already emits deterministic Darwin members with basename-only names.
    macos-arm64) archive=libkova_cread.a; set -- -target aarch64-macos.15.0 -mcpu baseline -j1 ;;
    # The object is the same under either Windows ABI; Zig brings MinGW's headers.
    windows-x86_64) set -- -target x86_64-windows-gnu -mcpu baseline -j1 ;;
    windows-arm64) set -- -target aarch64-windows-gnu -mcpu baseline -j1 ;;
    *) exit 2 ;;
esac
zig translate-c "$@" -lc -Ofast kova_cread.h > binding.zig
zig build-lib "$@" -fstrip -fPIC -Ofast --dep cread_c --dep aro --dep aro_headers \
    -Mroot=src/c_header_shim.zig -Ofast -Mcread_c=binding.zig \
    -Ofast --dep build_options --dep system_defaults -Maro=vendor/aro/aro.zig \
    -Maro_headers=vendor/aro/builtin_headers.zig -Mbuild_options=vendor/aro/build_options.zig \
    -Msystem_defaults=vendor/aro/system_defaults.zig -lc --name kova_cread -static \
    -fcompiler-rt -femit-bin="$archive"
case "$archive-$target" in
    raw.a-windows-*)
        # Its members' names hold the caches' paths. One worker has numbered the constants already.
        set -- $(zig ar t raw.a)
        test "$#" = 2 && test "${1##*/}" = kova_cread_zcu.obj && test "${2##*/}" = compiler_rt.obj
        for member; do zig ar pP raw.a "$member" > "${member##*/}"; done
        zig ar rcsD libkova_cread.a kova_cread_zcu.obj compiler_rt.obj ;;
    raw.a-*) sh pack.sh "$prefix" ;;
esac
sha256sum binding.zig libkova_cread.a kova_cread.h

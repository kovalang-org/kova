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
# Apply the reader's target restrictions only to these private copies.
cp -R "$(zig env | sed -n 's/^    \.lib_dir = "\(.*\)",$/\1/p')" lib
git apply --no-index targets.patch
zig build-lib "$@" --zig-lib-dir lib -fstrip -fPIC -Ofast --dep cread_c --dep aro --dep aro_headers \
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

# The reader needs compiler support, but its libc definitions would supply
# byte loops to the whole executable. Keep the support object's own calls
# together and let the host resolve the program's, including fortified calls.
member=compiler_rt.o
prefix=
case "$target" in
    macos-arm64) prefix=_ ;;
    windows-*) member=compiler_rt.obj ;;
esac
for name in bcmp memcmp memcpy memmove memset strlen \
    __memcpy_chk __memmove_chk __memset_chk __strcat_chk __strcpy_chk __strncat_chk __strncpy_chk
do
    echo "$prefix$name"
done > libc.names
zig ar p libkova_cread.a "$member" > support.raw
case "$target" in
    windows-*)
        # COFF has weak externals, not ELF's local binding. Rename their
        # fallback definitions as well so that two archives cannot share one.
        awk '{print $1, "kova_cread_rt_" $1; print ".weak." $1 ".default", ".weak.kova_cread_rt_" $1 ".default"}' \
            libc.names > libc.map
        llvm-objcopy --redefine-syms=libc.map support.raw "$member" ;;
    *) llvm-objcopy --localize-symbols=libc.names support.raw "$member" ;;
esac
zig ar rD libkova_cread.a "$member"
llvm-nm -gj --defined-only libkova_cread.a > exports
if grep -Fxf libc.names exports; then
    echo 'C reader archive still supplies libc routines' >&2
    exit 1
fi
sha256sum binding.zig libkova_cread.a kova_cread.h

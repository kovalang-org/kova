#!/usr/bin/env bash
# needs: cc ar nm readelf
# linux-only: checks the glibc system link's allocator symbols and TLS relocations
set -euo pipefail
kova=$1
fixtures=$(realpath "$(dirname "$0")/../../cases/c-abi")
runtime=$(dirname "$kova")/kova-runtime/$(uname -m)-linux-gnu
cd "$3"

# The package links C by calling its header alone. It still uses mimalloc for Kova blocks.
cp -R "$fixtures/c_pointers" program
for tier in dev release; do
    flags=()
    if [[ $tier == release ]]; then flags+=(--release); fi
    "$kova" build "${flags[@]}" --out-dir=. program
    nm --defined-only ./pointers > program.syms
    grep -Eq ' [tT] kova__mi_malloc$' program.syms
    nm -D ./pointers > program.dynamic
    grep -Eq ' U write@GLIBC_' program.dynamic
    if grep -Eq ' (malloc|calloc|realloc|free|posix_memalign|aligned_alloc)$' program.syms ||
        grep -Eq ' kova__' program.dynamic; then
        echo 'allocator symbols interposed or exported' >&2
        exit 1
    fi
    readelf -Wr ./pointers > program.relocs
    if grep -Eq 'TLSDESC|DTPMOD|DTPOFF|DTPREL' program.relocs; then
        echo 'executable still uses dynamic TLS for its own heap' >&2
        exit 1
    fi
    ./pointers

    # The allocator's own TLS access in a library is dynamic, so its .so needs no static TLS
    # space: x86-64's traditional call (c-library-linkers checks every linker takes it),
    # arm64's descriptor.
    readelf -Wr "$runtime/kova-runtime-$tier-threads-library.o" > runtime.relocs
    awk '/^Relocation section/ { heap = /[.]text[.]kova__mi_malloc[^_[:alnum:]]/ }
         heap && /R_X86_64_TLS(LD|GD)|R_AARCH64_TLSDESC_CALL/ { found = 1 }
         END { exit !found }' runtime.relocs
done
"$kova" test --release program

# Both library products contain the allocator, but neither exposes it to its C host.
cp -R "$fixtures/c_library_dlclose" unload
"$kova" build --release --out-dir=. unload
for lib in libunload.a libunload.so; do
    nm --defined-only "$lib" > library.syms
    grep -Eq ' t kova__mi_malloc$' library.syms
done
nm -g --defined-only -j libunload.a > archive.exports
nm -D --defined-only -j libunload.so > shared.exports
printf '%s\n' unload_add unload_tasks > expected.exports
diff -u expected.exports archive.exports
diff -u expected.exports shared.exports
readelf -Wr libunload.so > relocations
grep -Eq 'R_(X86_64_DTPMOD64|AARCH64_TLSDESC)\b' relocations
readelf -Wd libunload.so > dynamic
grep -q '\bNODELETE\b' dynamic
if grep -q '\bSTATIC_TLS\b' dynamic; then
    echo 'shared library requires static TLS' >&2
    exit 1
fi

cc -DEXPECT_RESIDENT unload/host.c -pthread -ldl -o host
MIMALLOC_ALLOW_THP=0 ./host

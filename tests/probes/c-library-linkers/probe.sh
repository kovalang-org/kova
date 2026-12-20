#!/usr/bin/env bash
# requires: zig
# needs: cc
# A C library links with each linker a host may use, with only the flags its header names:
# the C driver's (GNU ld or Apple's ld), LLD, and Zig's own. The runtime's thread-locals and
# its heap's must use an access every one of them resolves: Zig's linker, for one, defines no
# `_TLS_MODULE_BASE_`, which x86-64's TLS descriptors for a library's own thread-locals name.
set -euo pipefail
kova=$1
zig=$2
fixture=$(realpath "$(dirname "$0")/../../cases/c-abi/c_library_dlclose")
cd "$3"

# Its exports start threads and allocate, so the archive holds the runtime's thread-locals
# and the heap's.
cp -R "$fixture" unload
"$kova" build --release --out-dir=. unload
if [[ $(uname -s) == Darwin ]]; then shared=libunload.dylib; else shared=libunload.so; fi
grep -Fx "// Link libunload.a with -lm, or $shared." unload.h

cat >host.c <<'C'
#include "unload.h"
int main(void) {
    return unload_add(2, 3) != 5 || unload_tasks(10) != 42;
}
C
cat >host.zig <<'ZIG'
extern fn unload_add(a: u64, b: u64) u64;
extern fn unload_tasks(n: u32) u32;

pub fn main() u8 {
    return @intFromBool(unload_add(2, 3) != 5 or unload_tasks(10) != 42);
}
ZIG

cc host.c libunload.a -lm -o host-cc
./host-cc
# Zig's default for a Debug build: its own backend and linker on x86-64 Linux, its own linker
# on macOS, LLD on arm64 Linux.
"$zig" build-exe host.zig libunload.a -lc -lm -femit-bin=host-zig
./host-zig
if [[ $(uname -s) == Linux ]]; then
    # Zig's linker on arm64 too, and LLD on x86-64 too. macOS has no LLD in Zig.
    "$zig" build-exe -fno-lld host.zig libunload.a -lc -lm -femit-bin=host-zig-ld
    ./host-zig-ld
    "$zig" build-exe -fllvm -flld host.zig libunload.a -lc -lm -femit-bin=host-lld
    ./host-lld
fi
"$zig" build-exe host.zig "$shared" -lc -rpath "$PWD" -femit-bin=host-zig-shared
./host-zig-shared

#!/usr/bin/env bash
# requires: linux:zig
# needs:
# The checking heap sizes guarded mappings by the system's page: over-aligned blocks give their
# alignment slack back, and a fault anywhere in a freed block's first page names the block. On
# 4 KiB pages a heap that counts in 4 KiB passes too; the arm64 Linux VM lanes also run this
# probe (tools/target_cases.py vm), on 4 KiB and 16 KiB pages, and the Mac on its 16 KiB pages,
# linked by its `cc` against macOS's runtime archive.
set -euo pipefail
kova=$1 zig=$2 scratch=$3/heap-pages
here=$(dirname "$(realpath "$0")")
mkdir -p "$scratch"
echo "$(getconf PAGESIZE)-byte pages"
if [[ $(uname -s) == Darwin ]]; then
    lib="$(dirname "$kova")/kova-runtime/aarch64-macos"
    cc -O2 "$here/heap_pages.c" "$lib/libkova-runtime-dev-threads.a" "$lib/libkova-std.a" -o "$scratch/heap_pages"
else
    arch=$(uname -m)
    bundle="$(dirname "$kova")/kova-runtime/$arch-linux-musl"
    "$zig" cc -target "$arch-linux-musl" -O2 -c "$here/heap_pages.c" -o "$scratch/heap_pages.o"
    "$zig" ld.lld -static -nostdlib --gc-sections -o "$scratch/heap_pages" "$bundle/crt1.o" "$scratch/heap_pages.o" \
        "$bundle/libkova-runtime-dev.a" "$bundle/libkova-std.a" \
        "$bundle/libc.a" "$bundle/libzigc.a" "$bundle/libcompiler_rt.a"
fi
"$scratch/heap_pages" 0
rc=0
("$scratch/heap_pages" 1 >"$scratch/fault.out" 2>&1; exit $?) 2>/dev/null || rc=$?
cat "$scratch/fault.out"
[[ $rc == 134 ]]
grep -Fq 'panic: read or write of freed memory (a block of 1 byte allocated at a freed byte)' "$scratch/fault.out"

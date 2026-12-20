#!/usr/bin/env bash
# needs:
# The checking heap sizes guarded mappings by the system's page: over-aligned blocks give their
# alignment slack back, and a fault anywhere in a freed block's first page names the block. On
# 4 KiB pages a heap that counts in 4 KiB passes too; the arm64 Linux VM lanes also run this
# probe (tools/target_cases.py vm), on 4 KiB and 16 KiB pages, and the Mac on its 16 KiB pages,
# linked by its `cc` against macOS's runtime archive.
set -euo pipefail
kova=$1 scratch=$3/heap-pages
here=$(dirname "$(realpath "$0")")
mkdir -p "$scratch"
echo "$(getconf PAGESIZE)-byte pages"
if [[ $(uname -s) == Darwin ]]; then
    lib="$(dirname "$kova")/kova-runtime/aarch64-macos"
    cc -O2 "$here/heap_pages.c" "$lib/libkova-runtime-dev-threads.a" "$lib/libkova-std.a" -o "$scratch/heap_pages"
else
    # Match the installed runtime's baseline and header order without host search paths.
    arch=$(uname -m)
    target=$arch-linux-musl
    support=$(dirname "$kova")/kova-runtime
    bundle=$support/$target
    case $arch in
        x86_64) baseline=(-march=x86-64); linux_headers=x86-linux-any ;;
        aarch64) baseline=(-march=armv8-a -mno-outline-atomics); linux_headers=aarch64-linux-any ;;
        *) echo "unsupported musl target: $target" >&2; exit 1 ;;
    esac
    resource=$(clang --no-default-config -print-resource-dir)
    cc=(env -i PATH="$PATH" clang --no-default-config --target="$target" "${baseline[@]}"
        -fno-pic -fno-pie -ffunction-sections -fdata-sections -UNDEBUG -nostdinc -isystem "$resource/include")
    for dir in "$target" generic-musl "$linux_headers" any-linux-any; do
        cc+=(-isystem "$support/include/$dir")
    done
    "${cc[@]}" -O2 -c "$here/heap_pages.c" -o "$scratch/heap_pages.o"
    ld.lld -static -nostdlib --gc-sections -o "$scratch/heap_pages" "$bundle/crt1.o" "$scratch/heap_pages.o" \
        "$bundle/libkova-runtime-dev.a" "$bundle/libkova-std.a" \
        "$bundle/libc.a" "$bundle/libzigc.a" "$bundle/libcompiler_rt.a"
fi
"$scratch/heap_pages" 0
rc=0
("$scratch/heap_pages" 1 >"$scratch/fault.out" 2>&1; exit $?) 2>/dev/null || rc=$?
cat "$scratch/fault.out"
[[ $rc == 134 ]]
grep -Fq 'panic: read or write of freed memory (a block of 1 byte allocated at a freed byte)' "$scratch/fault.out"

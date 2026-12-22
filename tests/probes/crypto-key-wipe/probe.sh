#!/usr/bin/env bash
# needs: cc:cc
# linux-only: reads each freed block through GNU ld's --wrap
# std's key types wipe their bytes before the heap gets them back. Every `free` of the program
# goes through `__wrap_free` (probe.c), which looks in the block for a key's bytes.
set -euo pipefail
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/crypto-key-wipe
mkdir "$work"
cp -r "$here"/{kova.toml,c.h,probe.c,src} "$work"
# The linker wraps only the calls of objects built here, so the runtime is compiled from source.
export KOVA_INTERNAL_RUNTIME_SOURCE=1
for mode in dev release; do
    flags=(); [[ $mode == dev ]] || flags+=(--release)
    CC="${CC:-cc} -Wl,--wrap=free" "$kova" test ${flags[@]+"${flags[@]}"} "$work" > "$work/$mode.out" 2>&1 \
        || { cat "$work/$mode.out"; exit 1; }
    grep -Fx 'pass  src/wipe.test.kova "wiped"' "$work/$mode.out"
done

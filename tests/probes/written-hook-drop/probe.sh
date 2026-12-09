#!/usr/bin/env bash
# needs: readelf cc:clang
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/written-hook-drop

mkdir -p "$work/pkg" "$work/dev" "$work/release"
cp "$here/written_hook_drop.kova" "$work/pkg/main.kova"
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    (
        cd "$work/$tier"
        CC=/dev/null "$kova" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} "$work/pkg/main.kova"
        if readelf -lWd ./main | grep -E "INTERP|NEEDED"; then exit 1; fi
        (ulimit -s 512; ./main)
        "$kova" build --out-dir=. --sanitize ${flags[@]+"${flags[@]}"} "$work/pkg/main.kova"
        (ulimit -s 512; ./main)
    )
done

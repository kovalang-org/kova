#!/usr/bin/env bash
# needs: readelf
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
set -eu
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/written-closure

mkdir -p "$work/src/closure"
cp "$here/written_closure.kova" "$work/src/closure/closure.kova"
cd "$work"
export CC=/bin/false
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    "$kova" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} src/closure/closure.kova
    elf=$(readelf -lWd closure)
    [[ $elf != *INTERP* && $elf != *NEEDED* ]]
    ./closure
    rm closure
done

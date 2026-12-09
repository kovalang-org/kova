#!/usr/bin/env bash
# needs: python3 readelf cc:cc
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/recursive-format

mkdir -p "$work/pkg"
cp "$here/recursive_format.kova" "$work/pkg/main.kova"
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    mkdir -p "$work/$tier/native"
    (
        cd "$work/$tier/native"
        CC=/dev/null "$kova" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} "$work/pkg/main.kova"
        if readelf -lWd ./main | grep -E "INTERP|NEEDED"; then exit 1; fi
        ulimit -s 512
        ./main 10000 > shallow
        ./main 200001 > deep
        python3 -E "$here/recursive-format.py" 10000 shallow
        python3 -E "$here/recursive-format.py" 200001 deep
    )
done

#!/usr/bin/env bash
# needs: readelf
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/drop-control-flow

mkdir -p "$work/pkg" "$work/dev" "$work/release"
cp "$here/drop_control_flow.kova" "$work/pkg/main.kova"
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    (
        cd "$work/$tier"
        CC=/dev/null "$kova" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} "$work/pkg/main.kova"
        if readelf -lWd ./main | grep -E "INTERP|NEEDED"; then exit 1; fi
        ulimit -s 512
        ./main
        rc=0
        ./main panic >stdout 2>stderr || rc=$?
        [[ $rc == 134 && ! -s stdout ]]
        grep -F "panic: cleanup stopped" stderr
    )
done

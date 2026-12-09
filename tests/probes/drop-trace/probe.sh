#!/usr/bin/env bash
# needs: readelf
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/drop-trace

mkdir -p "$work/pkg" "$work/dev" "$work/release"
cp "$here/drop_trace.kova" "$work/pkg/main.kova"
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    (
        cd "$work/$tier"
        CC=/dev/null "$kova" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} "$work/pkg/main.kova"
        if readelf -lWd ./main | grep -E "INTERP|NEEDED"; then exit 1; fi
        (ulimit -s 512; ./main ok)
        for mode in deep sibling outside reenter; do
            native_rc=0
            # Keep shell abort notices out of the program output.
            { (ulimit -s 512; exec ./main "$mode") >stdout 2>stderr || native_rc=$?; } 2>/dev/null
            cat stderr
            [[ $native_rc == 134 && ! -s stdout ]]
            grep -Fq "panic: cleanup trace" stderr
            frames=""
            if [[ $tier == dev ]]; then
                case $mode in
                    deep) frames="  … 82 frames in std" ;;
                    sibling) frames="  … 2 frames in std" ;;
                    reenter) frames=$(printf "  … 82 frames in std\n  … 2 frames in std") ;;
                esac
            fi
            [[ $(grep -E "^  … [0-9]+ frames? in std$" stderr || :) == "$frames" ]]
        done
    )
done

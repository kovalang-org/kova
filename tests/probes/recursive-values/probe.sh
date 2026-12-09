#!/usr/bin/env bash
# needs: readelf diff
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/recursive-values

mkdir -p "$work/pkg" "$work/bin"
cp "$here/recursive_values.kova" "$work/pkg/main.kova"
cd "$work/bin"
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    CC=/dev/null "$kova" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} "$work/pkg/main.kova"
    if readelf -lWd ./main | grep -E "INTERP|NEEDED"; then exit 1; fi
    for depth in 10000 200001; do
        (ulimit -s 512; ./main "$depth") > actual
        diff -u <(printf "%s levels checked\n" "$depth") actual
    done
done

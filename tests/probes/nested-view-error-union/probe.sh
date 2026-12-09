#!/usr/bin/env bash
# needs:
set -e
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/nested-view-error-union

mkdir -p "$work/view_union" "$work/bin"
cp "$here/../../cases/memory/dev_nested_view_error_union/main.kova" "$work/view_union/main.kova"
cd "$work/bin"
printf "a heap-allocated error message\n22\na heap-allocated backing string\n" >"$work/expected"
for mode in dev release; do
    flags=()
    [[ $mode == release ]] && flags+=(--release)
    "$kova" build --out-dir=. --internal-checked-heap ${flags[@]+"${flags[@]}"} "$work/view_union/main.kova"
    ./main >"$work/written.out"
    diff -u "$work/expected" "$work/written.out"
done

#!/usr/bin/env bash
# Both tiers report the same first panic kind and site after narrowed loads
# of list items: a leaf feeding an overflow, an index past the end in a loop,
# and leaves read before their item is overwritten.
set -eu
output=$(dirname "$(realpath "$0")")/../../../tools/kova_output.py
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/lanes-sites
mkdir -p "$work/pkg"
cp "$here/lanes_sites.test.kova" "$work/pkg/"
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    rc=0
    "$kova" test ${flags[@]+"${flags[@]}"} "$work/pkg/lanes_sites.test.kova" >"$work/$tier.out" 2>"$work/$tier.err" || rc=$?
    [[ $rc == 1 ]]
    python3 -B "$output" "$work/$tier.out" rows --detail "panic: " >"$work/$tier.lines"
done
cmp "$work/dev.lines" "$work/release.lines"
grep -Fxq '      panic: integer overflow at lanes_sites.test.kova:40:30' "$work/release.lines"
grep -Fxq '      panic: index 4 is out of range for a length of 4 at lanes_sites.test.kova:37:25' "$work/release.lines"
python3 -B "$output" "$work/release.out" counts 2 2

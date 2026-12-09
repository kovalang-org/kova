#!/usr/bin/env bash
# Both tiers give the same results and first panic with tagged lanes:
# every variant of an enum with f64 and bool payloads read from list
# items through locals, a ?bool, a result whose error is an enum, and a payload
# feeding an overflow.
set -eu
output=$(dirname "$(realpath "$0")")/../../../tools/kova_output.py
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/lanes-variants
mkdir -p "$work/pkg"
cp "$here/lanes_variants.test.kova" "$work/pkg/"
for tier in dev release; do
    flags=(); [[ $tier == dev ]] || flags+=(--release)
    rc=0
    "$kova" test ${flags[@]+"${flags[@]}"} "$work/pkg/lanes_variants.test.kova" >"$work/$tier.out" 2>"$work/$tier.err" || rc=$?
    [[ $rc == 1 ]]
    python3 -B "$output" "$work/$tier.out" rows --detail "panic: " >"$work/$tier.lines"
done
cmp "$work/dev.lines" "$work/release.lines"
grep -Fxq '      panic: integer overflow at lanes_variants.test.kova:56:38' "$work/release.lines"
python3 -B "$output" "$work/release.out" counts 2 1

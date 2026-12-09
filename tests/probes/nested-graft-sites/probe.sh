#!/usr/bin/env bash
# needs:
# Panics through nested calls keep their sites in both tiers (C's own line;
# a std panic names the call from outside std), and recursion and generic
# instances compute the same values.
set -e
output=$(dirname "$(realpath "$0")")/../../../tools/kova_output.py
kova=$1
here=$(dirname -- "$(realpath -- "$0")")
work=$3/nested-graft-sites

mkdir -p "$work/sites"
cp "$here/sites.kova" "$here/sites.test.kova" "$work/sites/"
for tier in dev release; do
    flag=; [[ $tier == release ]] && flag=--release
    "$kova" test $flag "$work/sites/sites.test.kova" >"$work/$tier.out" && exit 1
    python3 -B "$output" "$work/$tier.out" counts 1 2
    python3 -B "$output" "$work/$tier.out" rows --detail "panic: " >"$work/$tier.lines"
    grep -Fx "pass  sites.test.kova \"values through grafted variants\"" "$work/$tier.lines"
    grep -Fx "      panic: c: 2000 is too big at sites.kova:8:9" "$work/$tier.lines"
    grep -Fx "      panic: starts_with([]): a run holds at least one item at sites.kova:22:12" "$work/$tier.lines"
done
cmp "$work/dev.lines" "$work/release.lines"

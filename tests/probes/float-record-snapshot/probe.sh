#!/usr/bin/env bash
# needs:
# Exercise both written native tiers with the same bit checks.
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
for fixture in float_record float_layouts; do
    cp "$here/$fixture.kova" .
    for tier in dev release; do
        flags=()
        if [[ $tier == release ]]; then flags+=(--release); fi
        "$kova" build ${flags[@]+"${flags[@]}"} --out-dir="$tier" "$fixture.kova"
        "$tier/$fixture" || { code=$?; echo "$fixture ($tier) exited $code" >&2; exit "$code"; }
    done
done

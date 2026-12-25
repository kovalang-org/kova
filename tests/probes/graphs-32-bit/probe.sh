#!/usr/bin/env bash
# needs: find
# variants: std dev release
# The graphs of `std` and of the packages in `bench/` for a target with 32-bit words. Nothing makes
# code from them yet: kova verifies each one, and again after every pass, and writes no output.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
export KOVA_INTERNAL_LOWER=1
if [ "$4" = std ]; then
    # From the checkout's sources, not the snapshot the gate pins beside the compiler. A pack is
    # written from the checkout's root: what it holds is listed in a file named from there.
    unset KOVA_SELFHOST_STD_SNAPSHOT KOVA_SELFHOST_STD_PREFIX KOVA_SELFHOST_RUNTIME_ID
    cd "$here/../../.."
    export KOVA_SELFHOST_STD_SOURCE="$PWD/lib/std"
    for form in hosted written release; do
        "$1" --internal-std-pack "$form" "$3/$form" browser-wasm
    done
else
    mode=()
    [ "$4" = dev ] || mode=(--release)
    find "$here/../../../bench" -name kova.toml -printf '%h\n' | sort > "$3/packages"
    [ -s "$3/packages" ]
    while read -r package; do
        "$1" build "${mode[@]}" --target=browser-wasm --out-dir="$3/out" "$package"
    done < "$3/packages"
fi
left=$(find "$3" -type f ! -name packages ! -name log -print)
if [ -n "$left" ]; then
    echo "a build without code wrote: $left"
    exit 1
fi

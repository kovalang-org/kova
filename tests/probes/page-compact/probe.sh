#!/usr/bin/env bash
# needs:
# x86-64-only: the browser target has the same inliner on every host
# A compact build must not affect the next ordinary release in the same directory.
set -eu
root=$(realpath "$(dirname "$0")/../../..")
build=("$1" build --out-dir="$3/out" "$root/bench/sieve/kova")
compact=--internal-wasm-compact
for wrong in --release --target=browser-wasm; do
    if "${build[@]}" "$wrong" "$compact" 2> "$3/error"; then exit 1; fi
    grep -F 'only for a pure Kova `--release --target=browser-wasm` build' "$3/error"
done
build+=(--release --target=browser-wasm)
"${build[@]}"
cp "$3/out/app.wasm" "$3/plain"
"${build[@]}" "$compact"
if cmp -s "$3/plain" "$3/out/app.wasm"; then exit 1; fi
"${build[@]}"
cmp "$3/plain" "$3/out/app.wasm"

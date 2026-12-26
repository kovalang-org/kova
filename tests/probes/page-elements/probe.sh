#!/usr/bin/env bash
# needs: python3 google-chrome|google-chrome-stable|chromium|chromium-browser|firefox
# x86-64-only: every host writes the same bytes, and other machines need no browser
# variants: dev release
# `std::browser` in the browsers there are: each function, what is refused and why, what is left alone as it is so
# already, elements that `js.js` takes and gives, and a library that uses it, whose functions wait.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
mode=()
[ "$4" = dev ] || mode=(--release)
KOVA_INTERNAL_WASM=1 "$1" build "${mode[@]}" --target=browser-wasm --out-dir="$3/page" "$here/page"
for library in library rows; do
    KOVA_INTERNAL_WASM=1 "$1" build "${mode[@]}" --target=browser-wasm --out-dir="$3/page/$library" "$here/$library"
done
python3 -B "$here/run.py" "$3/page" "$here/expected.txt"

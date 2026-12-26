#!/usr/bin/env bash
# needs: python3 google-chrome|google-chrome-stable|chromium|chromium-browser|firefox
# x86-64-only: every host writes the same bytes, and other machines need no browser
# variants: dev release
# Fetch against a local server in every available browser.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
mode=()
[ "$4" = dev ] || mode=(--release)
"$1" build "${mode[@]}" --target=browser-wasm --out-dir="$3/page" "$here"
"$1" build "${mode[@]}" --target=browser-wasm --out-dir="$3/page/library" "$here/library"
python3 -B "$here/run.py" "$3/page"

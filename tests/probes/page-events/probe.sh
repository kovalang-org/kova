#!/usr/bin/env bash
# needs: python3 google-chrome|google-chrome-stable|chromium|chromium-browser|firefox
# x86-64-only: every host writes the same bytes, and other machines need no browser
# variants: dev release
# Listeners, queue pressure, task wakes and teardown on a real page.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
mode=()
[ "$4" = dev ] || mode=(--release)
"$1" build "${mode[@]}" --target=browser-wasm --out-dir="$3/page" "$here/page"
python3 -B "$here/run.py" "$3/page"

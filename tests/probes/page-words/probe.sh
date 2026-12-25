#!/usr/bin/env bash
# needs: node
# x86-64-only: every host writes the same bytes, and other machines need no node
# variants: dev release
# What code written for 64 bits may get wrong in a page: `isize` and `usize` past 2^31, small integers through calls and
# callbacks, `u64` beside words, and memory above 2^31.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
mode=()
[ "$4" = dev ] || mode=(--release)
KOVA_INTERNAL_WASM=1 "$1" build "${mode[@]}" --target=browser-wasm --out-dir="$3/out" "$here"
[ "$(node "$here/../../../tools/wasm_run.mjs" "$3/out/page_words")" = done ]

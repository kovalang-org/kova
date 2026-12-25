#!/usr/bin/env bash
# needs: node
# x86-64-only: every host writes the same bytes, and other machines need no node
# variants: dev release
# A library for a page (`export js fn`): each type both ways, and each misuse of `app.js`, in node.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
mode=()
[ "$4" = dev ] || mode=(--release)
KOVA_INTERNAL_WASM=1 "$1" build "${mode[@]}" --target=browser-wasm --out-dir="$3/out" "$here" > /dev/null
[ "$(ls "$3/out")" = "$(printf 'app.d.ts\napp.js\napp.wasm')" ]
diff "$here/app.d.ts" "$3/out/app.d.ts"
cp "$here/check.mjs" "$3/out/"
cd "$3/out"
node --expose-gc --input-type=module -e '
import { run } from "./check.mjs";
await run(await import("./app.js"), { development: process.argv[1] === "dev" });
' "$4"

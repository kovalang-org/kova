#!/usr/bin/env bash
# needs: node
# x86-64-only: every host writes the same bytes, and other machines need no node
# variants: dev release
# A library for a page (`export js fn`): each type both ways, and each misuse of `app.js`, in node.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
mode=()
[ "$4" = dev ] || mode=(--release)
"$1" build "${mode[@]}" --target=browser-wasm --out-dir="$3/out" "$here" > /dev/null
[ "$(ls "$3/out")" = "$(printf 'app.d.ts\napp.js\napp.wasm')" ]
if [ "$4" = release ]; then
    # Places travel as records, and different functions share a fixed reason.
    python3 - "$3/out/app.wasm" <<'PYTHON'
import sys
from pathlib import Path
wasm = Path(sys.argv[1]).read_bytes()
assert b'table.kova:318:17' not in wasm
assert wasm.count(b'src/table.kova\0') == 1
assert wasm.count(b'integer overflow\0') == 1
assert wasm.count(b'division by zero\0') == 1
PYTHON
fi
diff "$here/app.d.ts" "$3/out/app.d.ts"
cp "$here/check.mjs" "$3/out/"
cd "$3/out"
node --expose-gc --input-type=module -e '
import { run } from "./check.mjs";
await run(await import("./app.js"), { development: process.argv[1] === "dev" });
' "$4"

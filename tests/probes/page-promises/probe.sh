#!/usr/bin/env bash
# needs: node
# x86-64-only: every host writes the same bytes, and other machines need no node
# variants: dev release
# Kova waits for the promises and streams of `js.js`: many at once, ended early, failed, wrong, dropped. In node; the
# same page runs in browsers by `tools/browser_lane.py`.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
mode=()
[ "$4" = dev ] || mode=(--release)
KOVA_INTERNAL_WASM=1 "$1" build "${mode[@]}" --target=browser-wasm --out-dir="$3/page" "$here" > "$3/build.txt"
node --expose-gc --experimental-wasm-jspi --input-type=module - "$3/page" "$here" > "$3/said.txt" <<'EOF'
const [directory, here] = process.argv.slice(2);
const { check, MODES } = await import(`${here}/check.mjs`);
process.stdout.write(await check(directory, MODES));
EOF
diff "$here/expected.txt" "$3/said.txt"

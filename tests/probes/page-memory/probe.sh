#!/usr/bin/env bash
# needs: node
# x86-64-only: every host writes the same bytes, and other machines need no node
# variants: dev release
# A ceiling in one build must not affect the next link into the same directory.
set -eu
mode=()
[ "$4" = dev ] || mode=(--release)
echo 'fn main() {}' > "$3/main.kova"
build=("$1" build "${mode[@]}" --out-dir="$3/out" "$3/main.kova")
limit=--internal-wasm-maximum-pages
for bad in many -1 0 65537 4294967296; do
    if "${build[@]}" --target=browser-wasm "$limit=$bad" 2> "$3/error"; then exit 1; fi
    grep -E 'page count|choose .* pages' "$3/error"
done
"${build[@]}" --target=browser-wasm
cp "$3/out/app.wasm" "$3/plain"
"${build[@]}" --target=browser-wasm "$limit=65536"
"${build[@]}" --target=browser-wasm "$limit=2048"
node --input-type=module - "$3/out/app.wasm" <<'JS'
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
const compiled = new WebAssembly.Module(readFileSync(process.argv[2]));
const imports = {};
for (const { module, name } of WebAssembly.Module.imports(compiled)) (imports[module] ??= {})[name] = () => {};
const { memory } = new WebAssembly.Instance(compiled, imports).exports;
memory.grow(2048 - memory.buffer.byteLength / 65536);
assert.throws(() => memory.grow(1), RangeError);
JS
"${build[@]}" --target=browser-wasm
cmp "$3/plain" "$3/out/app.wasm"
if "${build[@]}" "$limit=2048" 2> "$3/error"; then exit 1; fi
grep 'only for a pure Kova' "$3/error"

# A failed growth through the allocator is a Kova panic, not a bad load or store.
cat > "$3/main.kova" <<'KOVA'
fn main() {
    let bytes = List<u8>.filled(8 * 1024 * 1024, 1)
    if bytes[0] != 1 {
        panic("bad allocation")
    }
}
KOVA
"${build[@]}" --target=browser-wasm "$limit=128"
node "$(dirname -- "$0")/oom.mjs" "$3/out/app.wasm" "$4"

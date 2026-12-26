#!/usr/bin/env bash
# needs: node
# x86-64-only: every host writes the same bytes, and other machines need no node
# variants: dev release
# Changing a struct's fields doesn't change its JavaScript interface or how its handle moves.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
mode=()
[ "$4" = dev ] || mode=(--release)
for kind in plain text held empty record; do
    package="$3/$kind/handles"
    out="$3/$kind/out"
    mkdir -p "$package/src"
    cp "$here/kova.toml" "$package"
    cp "$here/calls.kova" "$here/$kind.kova" "$package/src"
    if [ "$kind" != empty ]; then cp "$here/fields.kova" "$package/src"; fi
    if [ "$kind" = held ]; then cp "$here/js.js" "$package"; fi
    "$1" build "${mode[@]}" --target=browser-wasm --out-dir="$out" "$package" > /dev/null
    diff "$3/plain/out/app.d.ts" "$out/app.d.ts"
    cp "$here/check.mjs" "$out"
    (cd "$out" && node --experimental-wasm-jspi --input-type=module -e '
        import { run } from "./check.mjs";
        await run(process.argv[1]);
    ' "$kind")
done

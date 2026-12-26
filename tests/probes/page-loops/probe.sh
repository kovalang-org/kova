#!/usr/bin/env bash
# needs: cmp
# x86-64-only: every host writes the same WebAssembly
set -eu
export KOVA_INTERNAL_WASM=1
source_file=$(dirname "$(realpath "$0")")/app.kova
build() {
    "$kova" build --no-cache --release --target=browser-wasm --out-dir="$1" "$source_file"
}
kova=$1
cd "$3"
build normal
# Both once and outer have a single caller site. The calls inside their
# loops stay, including the call to outer when once is spliced into main.
KOVA_INTERNAL_OUT_OF_LINE=app::outer,app::inner build separate
cmp normal/app.wasm separate/app.wasm
# main calls once outside a loop. inner has two sites and can inline tiny.
for name in once tiny; do
    KOVA_INTERNAL_OUT_OF_LINE=app::$name build "$name"
    if cmp -s normal/app.wasm "$name/app.wasm"; then
        echo "expected $name to be inlined despite its loop" >&2
        exit 1
    fi
done

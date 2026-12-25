#!/usr/bin/env bash
# needs: node python3
# emscripten: the program's C is compiled and linked by it
# x86-64-only: every host writes the same bytes, and other machines need no node
# variants: dev release
# A page's program with C: random structs and variable arguments both ways, against what Emscripten compiles; C that
# waits, with the page calling into it meanwhile, which may end the program; and what the build says of C that a page's program can't have.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
kova=$1 scratch=$3
mode=()
[ "$4" = dev ] || mode=(--release)
export KOVA_INTERNAL_WASM=1
tools=$here/../../../tools
# Itself: a version manager's stand-in for it would end otherwise than by the program's signal.
node=$(node -p process.execPath)
KOVA_INTERNAL_RUNNER="$node $(realpath "$tools/wasm_run.mjs")" \
    python3 -B "$tools/c_record_fuzz.py" "$kova" --target=browser-wasm --keep="$scratch/records" --seeds=1..3 "${mode[@]}"

"$kova" build "${mode[@]}" --target=browser-wasm --out-dir="$scratch/out" "$here"
status=0
# Newer versions of node suspend WebAssembly without the option.
"$node" --experimental-wasm-jspi "$tools/wasm_run.mjs" "$scratch/out/page_c" > "$scratch/printed" 2> "$scratch/said" || status=$?
[ "$status" = 134 ]
[ "$(cat "$scratch/printed")" = "[2, 4, 6]" ]
grep -q "^panic: C that the page called while the program waited has to wait itself" "$scratch/said"
# A page goes on after an error that nothing catches: the program mustn't, though its wait ends.
status=0
"$node" --experimental-wasm-jspi -e 'process.on("uncaughtException", () => {}); require(process.argv[1])' \
    "$scratch/out/page_c" > "$scratch/printed" 2> "$scratch/said" || status=$?
[ "$status" = 1 ]
[ "$(cat "$scratch/printed")" = "[2, 4, 6]" ]

# `exit` in the page's call ends the whole program, as on a desktop.
mkdir "$scratch/exits"
cp -R "$here/c.h" "$here/kova.toml" "$here/src" "$scratch/exits"
cat > "$scratch/exits/waits.c" <<'C'
#include "c.h"
#include <emscripten.h>
#include <stdlib.h>
static void called(void *unused) { exit(5); }
int32_t across_wait(int32_t x, bool nested) {
    emscripten_async_call(called, 0, 10);
    emscripten_sleep(30);
    return x;
}
C
"$kova" build "${mode[@]}" --target=browser-wasm --out-dir="$scratch/out" "$scratch/exits"
status=0
"$node" --experimental-wasm-jspi "$tools/wasm_run.mjs" "$scratch/out/page_c" > "$scratch/printed" || status=$?
[ "$status" = 5 ]
[ ! -s "$scratch/printed" ]

# refused SAYS C: the program with this line in its C isn't built, and the error says why.
refused() {
    mkdir "$scratch/refused"
    cp -R "$here/c.h" "$here/kova.toml" "$here/src" "$scratch/refused"
    printf '#include "c.h"\n#include <emscripten.h>\n%s\n' "$2" > "$scratch/refused/waits.c"
    if "$kova" build "${mode[@]}" --target=browser-wasm "$scratch/refused" 2> "$scratch/said"; then exit 1; fi
    grep -qF "$1" "$scratch/said" || { cat "$scratch/said"; exit 1; }
    rm -r "$scratch/refused"
}
cat >> "$scratch/exits/kova.toml" <<'TOML'
libs = ["nowhere"]
TOML
if "$kova" build "${mode[@]}" --target=browser-wasm --out-dir="$scratch/out" "$scratch/exits" 2> "$scratch/said"; then exit 1; fi
grep -qF 'as in `EMCC_CFLAGS=-L' "$scratch/said"
refused 'the `EM_ASYNC_JS` function `later`' \
    'EM_ASYNC_JS(int, later, (int x), { return x; }); int32_t across_wait(int32_t x, bool n) { return later(x); }'
refused '`emscripten_wget_data` suspends C' \
    'int32_t across_wait(int32_t x, bool n) { return emscripten_wget("a", "b"), 0; }'

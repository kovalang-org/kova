#!/usr/bin/env bash
# needs: node
# x86-64-only: every host writes the same bytes, and other machines need no node
# variants: dev release
# Kova calls the functions of `js.js`: each type both ways, throws, wrong results and handles, in node; and from
# tasks that wait. A library whose exports wait for its promises and streams.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
mode=()
[ "$4" = dev ] || mode=(--release)
for package in rows library waits follow names; do
    "$1" build "${mode[@]}" --target=browser-wasm --out-dir="$3/$package" "$here/$package" > "$3/$package.txt"
done

# The files of each package are as they were, in a directory of its own.
(cd "$3/rows" && find . -type f | LC_ALL=C sort) | diff - <(printf './%s\n' app.js app.wasm index.html js/kit/js.js js/kit/js/deep/name.js \
    js/rows/js.js js/rows/js/crate.js)
[ "$(ls "$3/library")" = "$(printf 'app.d.ts\napp.js\napp.wasm\njs')" ]
for package in rows kit; do diff -r "$here/$package/js" "$3/rows/js/$package/js"; done
diff "$here/rows/js.js" "$3/rows/js/rows/js.js"

node "$3/rows/app.js" | diff "$here/expected.txt" -
node --expose-gc "$here/check.mjs" "$3/library" "$4"
node --experimental-wasm-jspi "$here/follow.mjs" "$3/follow"

# A throw in one task ends the program, whose other tasks wait.
[ "$(node --experimental-wasm-jspi "$3/waits/app.js" pass)" = "all done, and the page ran: true" ]
! node --experimental-wasm-jspi "$3/waits/app.js" fail > "$3/waits.out" 2> "$3/waits.err"
[ ! -s "$3/waits.out" ]
grep -q 'panic: `js::fail` threw RangeError: from a task' "$3/waits.err"

# Keep every name TypeScript accepts. A missing name gives way to a written one.
grep -Fq 'default(eval: number, eval_: number, this_: number): Object;' "$3/names/app.d.ts"
grep -Fq 'words(await: number, arguments: number, argument_3_: number, argument_3: number, delete_: number): number;' "$3/names/app.d.ts"
grep -Fq 'await(at: Instance, options: number, options_: number, options__?: { signal?: AbortSignal }): Promise<number>;' "$3/names/app.d.ts"
cp "$here/names.mjs" "$3/names/"
node --experimental-wasm-jspi "$3/names/names.mjs"

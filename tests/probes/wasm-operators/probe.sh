#!/usr/bin/env bash
# needs: node
# x86-64-only: every host writes the same bytes, and other machines need no node
# Each operation that src/wasm writes for numbers and vectors, on each lane: run by node on edge values and random ones,
# and compared with what the same operation gives natively. The test sees the private parts of src/wasm, so it runs
# in a copy of the compiler's package. `graphs.test.kova` does the same for whole functions: random graphs, compared
# with what a walk over each graph gives.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
root=$here/../../..
# The compiler's package links its C reader.
LIBRARY_PATH=$(python3 "$root/tools/cread.py" "linux-$(uname -m)")${LIBRARY_PATH:+:$LIBRARY_PATH}
export LIBRARY_PATH
mkdir "$3/compiler"
cp -R "$root/kova.toml" "$root/c.h" "$root/src" "$3/compiler"
mkdir "$3/compiler/src/wasm/testdata"
cp "$here/run.mjs" "$3/compiler/src/wasm/testdata"
cp "$here"/*.test.kova "$3/compiler/src/wasm"
for file in "$here"/*.test.kova; do
    "$1" test --no-cache "$3/compiler/src/wasm/${file##*/}"
done

#!/usr/bin/env bash
# needs: node python3
# x86-64-only: every host writes the same bytes, and other machines need no node
# variants: dev release
# The line that each kind of panic prints in a page's program, whose release build keeps a place as a record and not as
# text: a file name that isn't ASCII, lines and columns of one, two and three bytes, places that `std` and tasks are
# given, and the checking heap's, which has to have texts. Also that equal builds have equal bytes, reused code or not.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
python3 "$here/check.py" "$1" "$3" "$4" "$here/../../../tools/wasm_run.mjs"

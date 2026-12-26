#!/usr/bin/env bash
# needs: node
# x86-64-only: one release producer, and other machines need no node
# The manifest and every file have to agree, across fresh productions too.
set -eu
here=$(dirname -- "$(realpath -- "$0")")
mkdir "$3/one" "$3/two"
if "$1" --internal-browser-std > "$3/error"; then exit 1; fi
grep 'DIRECTORY' "$3/error"
if "$1" --internal-browser-std "$3/missing" > "$3/error"; then exit 1; fi
grep 'create an empty, writable output directory' "$3/error"
if KOVA_SELFHOST_STD_SOURCE="$3" "$1" --internal-browser-std "$3/one" > "$3/error"; then exit 1; fi
grep 'unset KOVA_SELFHOST_STD_SOURCE' "$3/error"
"$1" --internal-browser-std "$3/one"
"$1" --internal-browser-std "$3/two"
if "$1" --internal-browser-std "$3/one" > "$3/error"; then exit 1; fi
grep 'directory is not empty' "$3/error"
diff -qr "$3/one" "$3/two"
node "$here/check.mjs" "$3/one" "$(dirname -- "$1")/kova-runtime/std.inputs"

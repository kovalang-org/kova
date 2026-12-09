#!/usr/bin/env bash
# needs: objdump
# x86-64-only: x86-64 copies (`movups`) around an out-of-line call
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
"$kova" build --out-dir=. --release app.kova
[[ $(./app) == '9 99 999 27' ]]

# Use demand order through specialise, without inlining the tested call.
KOVA_INTERNAL_OPT=simplify,promote,specialise,forward-snapshots \
    "$kova" build --out-dir=. --release --internal-symbols app.kova
[[ $(./app) == '9 99 999 27' ]]
objdump -d --no-show-raw-insn --disassemble=app::private app > private.asm
# Five vector loads and five stores snapshot the slice item. The read-only
# input uses that home directly, even though the callee writes another input.
awk '/[[:space:]]movups[[:space:]]/ { copies++ }
     /[[:space:]]callq?[[:space:]].*<app::Row.read>/ { call_seen = 1; exit }
     END { exit (!call_seen || copies != 10) }' private.asm

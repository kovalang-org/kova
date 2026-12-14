#!/usr/bin/env bash
# needs: objdump
# x86-64-only: x86-64 copies (`movups`) around an out-of-line call
# out-of-line: app::Row.scaled
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
"$kova" build --out-dir=. --release --internal-symbols app.kova
[[ $(./app) == 122 ]]
objdump -d --no-show-raw-insn --disassemble=app::main app > main.asm
# The aggregate producer is out of line. Its two inputs do not
# need copies: the loop passes each item where it lies.
awk '/[[:space:]]imul[[:space:]]+\$0x48,/ { item = 1; copied = 0 }
     item && /[[:space:]]movups[[:space:]]/ { copied = 1 }
     item && /[[:space:]]callq?[[:space:]].*<app::Row.scaled>/ { call_seen = 1; exit }
     END {
         if (!call_seen) print "main: no call of Row.scaled after an item'"'"'s address" > "/dev/stderr"
         else if (copied) print "main: the item is copied before Row.scaled" > "/dev/stderr"
         exit (!call_seen || copied)
     }' main.asm
if grep -Eq 'movups[[:space:]].*0x38\(' main.asm; then
    echo 'main: an overlapping 16-byte tail in a 72-byte copy' >&2
    exit 1
fi

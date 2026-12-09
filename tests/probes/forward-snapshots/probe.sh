#!/usr/bin/env bash
# needs: objdump
# x86-64-only: x86-64 copies (`movups`) around an out-of-line call
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
"$kova" build --out-dir=. --release --internal-symbols app.kova
[[ $(./app) == 122 ]]
objdump -d --no-show-raw-insn --disassemble=app::main app > main.asm
# The aggregate producer is deliberately out of line. Its two inputs do not
# need copies. The input array construction still copies 72-byte rows.
awk '/[[:space:]]imul[[:space:]]+\$0x48,/ { item = 1; copied = 0 }
     item && /[[:space:]]movups[[:space:]]/ { copied = 1 }
     item && /[[:space:]]callq?[[:space:]].*<app::Row.scaled>/ { call_seen = 1; exit }
     END { exit (!call_seen || copied) }' main.asm
grep -Eq '[[:space:]]mov[[:space:]]+0x40\(' main.asm
if grep -Eq 'movups[[:space:]].*0x38\(' main.asm; then
    echo 'main: an overlapping 16-byte tail in a 72-byte copy' >&2
    exit 1
fi

#!/usr/bin/env bash
# needs: objdump
# x86-64-only: x86-64 copies and compares (`movups`, `ucomisd`) in the disassembly
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
"$kova" build --release --internal-symbols --out-dir=. app.kova
[[ $(./app) == 22 ]]
objdump -d --no-show-raw-insn --disassemble=app::sum app > sum.asm
# The method is spliced and its first test reads the array item in place.
# The present result can still need a wide copy after the test.
if grep -Eq '[[:space:]]callq?[[:space:]].*<app::Row.shift>' sum.asm; then
    echo 'sum: Row.shift stayed out of line' >&2
    exit 1
fi
awk '/[[:space:]]movups[[:space:]]/ { copied = 1 }
     /[[:space:]]u?comisd[[:space:]]/ { test_seen = 1; exit }
     END { exit (!test_seen || copied) }' sum.asm

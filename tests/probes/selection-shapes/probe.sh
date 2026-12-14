#!/usr/bin/env bash
# needs: objdump python3
# x86-64-only: reads x86-64 constants and stores in the disassembly
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
"$kova" build --out-dir=. --release --internal-symbols app.kova
[[ $(./app) == "174" ]]
objdump -d --no-show-raw-insn app > app.asm
python3 "$here/check.py" app.asm

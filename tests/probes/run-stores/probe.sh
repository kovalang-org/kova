#!/usr/bin/env bash
# needs: objdump python3
# out-of-line: app::little app::big app::half app::made app::moved
# x86-64-only: reads x86-64 stores in the disassembly
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
"$kova" build --out-dir=. --release --internal-symbols app.kova
[[ $(./app) == "14527888388986156769" ]]
objdump -d --no-show-raw-insn app > app.asm
python3 "$here/check.py" app.asm

#!/usr/bin/env bash
# needs: objdump
# x86-64-only: reads x86-64 frame accesses (`(%rbp)`) and calls in the disassembly
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
"$kova" build --release --internal-symbols --out-dir=. app.kova
[[ $(./app) == '2 3' ]]
objdump -d --no-show-raw-insn --disassemble=app::Machine.walk app > walk.asm
# The loop's values live across the rare call to grow `seen`. They stay in registers: the
# frame is read and written only on a path that calls, to save and restore them there.
awk -f "$here/loop_frame.awk" walk.asm >&2

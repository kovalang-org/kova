#!/usr/bin/env bash
# needs: objdump
# x86-64-only: a frame's size read from x86-64's prologue (`sub $N,%rsp`)
# The frame of a function whose temporaries live one after another: frame homes, spill
# slots and places share bytes across disjoint live ranges. One home per value
# made `total` reserve 2368 bytes; the ceiling below is today's frame, lower it when it shrinks.
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
mkdir app out
cp "$here/main.kova" app/app.kova
cd out
"$kova" build --out-dir=. --release --internal-symbols ../app/app.kova
[[ $(./app) == 132 ]]
objdump -d --no-show-raw-insn --disassemble=app::total app > total.asm
# The bytes below rbp: `sub $N,%rsp`, or a page-probe loop to `lea -N(%rsp),%r11` and its tail.
frame=0
probed=0
while read -r line; do
    case $line in
        *call*|*ret*) break ;;
        *'(%rsp),%r11'*) [[ $line =~ -0x([0-9a-f]+) ]] && probed=$((16#${BASH_REMATCH[1]})) ;;
        *',%rsp'*sub*|*sub*',%rsp'*)
            [[ $line =~ \$0x([0-9a-f]+) ]] || continue
            n=$((16#${BASH_REMATCH[1]}))
            (( probed && n == 4096 )) || frame=$((frame + n)) ;;
    esac
done < total.asm
frame=$((frame + probed))
ceiling=176
if (( frame == 0 || frame > ceiling )); then
    echo "frame sharing: app::total reserves $frame bytes, over the ceiling of $ceiling" >&2
    exit 1
fi
if grep -qE '[[:space:]]callq?[[:space:]].*<app::entry>' total.asm; then
    echo 'frame sharing: app::entry was not inlined into app::total' >&2
    exit 1
fi
echo "frame sharing: app::total reserves $frame bytes (ceiling $ceiling; 2368 with one home per value)"

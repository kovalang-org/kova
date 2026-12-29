#!/usr/bin/env bash
# needs: objdump python3
# x86-64-only: reads x86-64 frame sizes in the disassembly
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
"$kova" build --release --internal-symbols --out-dir=. app.kova
[[ $(./app) == 12 ]]
# An array that comes first in its struct starts where the struct does, and its bounds receipt must still name the array.
# Only the verifier sees the difference.
cp "$here/../../cases/native/aggregate_arm_destination/arms.test.kova" .
"$kova" test --release --no-cache --internal-verify-lowered arms.test.kova
objdump -d --no-show-raw-insn app > app.asm
# Each `by_*` finds a 512-byte struct and reads one item of its array. It reads the item where the struct lies, so its
# frame has no room for a copy.
python3 - app.asm <<'PY'
import re, sys
frames, fn = {}, None
for line in open(sys.argv[1]):
    head = re.match(r'[0-9a-f]+ <(.*)>:$', line)
    if head:
        name = re.search(r'[:.](by_\w+)$', head.group(1))
        fn = name and name.group(1)
        if fn:
            frames[fn] = 0
        continue
    reserve = re.search(r'\tsub\s+\$0x([0-9a-f]+),%rsp', line)
    if fn and reserve:
        frames[fn] += int(reserve.group(1), 16)
copied = [f for f, size in frames.items() if size >= 512]
for f in copied:
    print(f'{f} copies the struct: a frame of {frames[f]} bytes', file=sys.stderr)
if len(frames) != 4:
    print(f'expected 4 functions, found {sorted(frames)}', file=sys.stderr)
sys.exit(1 if copied or len(frames) != 4 else 0)
PY

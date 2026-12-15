#!/usr/bin/env bash
# needs: objdump
# out-of-line: app::sum app::ends
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
"$kova" build --release --internal-symbols --out-dir=. app.kova
[[ $(./app) == 10 ]]
# The frame check reads x86-64 instructions; elsewhere the output is the check.
[[ $(uname -m) == x86_64 ]] || exit 0
objdump -d --no-show-raw-insn --disassemble=app::sum app > sum.asm
grep -Eq '[[:space:]]callq?[[:space:]].*<app::ends>' sum.asm
# The callee takes a slice. The frame may hold its descriptor and spills,
# but must be too small to stage a separate 61-byte array.
frame=$(sed -En 's/.*[[:space:]]subq?[[:space:]]+\$0x([0-9a-f]+),%rsp$/\1/p' sum.asm)
if (( 16#${frame:-0} >= 61 )); then
    echo 'sum: frame is large enough to stage the borrowed array' >&2
    cat sum.asm >&2
    exit 1
fi

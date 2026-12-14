#!/usr/bin/env bash
# needs: objdump
# x86-64-only: x86-64 zero fills (calls of `memset`, or a zeroed XMM register stored) counted in the disassembly
# out-of-line: app::sum app::first_miss
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
"$kova" build --release --internal-symbols --out-dir=. app.kova
[[ $(./app) == '99 true' ]]
for name in sum first_miss; do
    objdump -d --no-show-raw-insn --disassemble="app::$name" app > "$name.asm"
    if ! grep -Fq "<app::$name>:" "$name.asm"; then
        echo "$name: spliced into main despite \`# out-of-line\`" >&2
        exit 1
    fi
    if grep -Eq '[[:space:]]callq?[[:space:]].*<app::Row.shift>' "$name.asm"; then
        echo "$name: Row.shift stayed out of line" >&2
        exit 1
    fi
done
# A fill of up to 256 bytes is written in place: `xorps %xmm0,%xmm0`, then
# its stores.
fills() {
    awk '/[[:space:]]callq?[[:space:]].*<memset>/ { n++ }
         zeroed && /movups[[:space:]]+%xmm0,/ { n++ }
         { zeroed = /xorps[[:space:]]+%xmm0,%xmm0/ }
         END { print n + 0 }' "$1"
}
# The tag-only traversal needs no fill. The other loop copies the absent
# value out through its result ABI and must keep the fill inside the loop,
# as well as its own fill when the loop finishes without an early return.
if [[ $(fills sum.asm) != 0 ]]; then
    echo 'sum: a miss still clears the optional payload' >&2
    exit 1
fi
if [[ $(fills first_miss.asm) != 2 ]]; then
    echo 'first_miss: expected both whole-result fills' >&2
    exit 1
fi

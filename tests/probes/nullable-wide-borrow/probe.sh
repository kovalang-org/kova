#!/usr/bin/env bash
# needs: objdump
# x86-64-only: x86-64 calls of `memmove` counted in the disassembly
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
"$kova" build --release --internal-symbols --out-dir=. app.kova
[[ $(./app) == '6 6' ]]
copies() {
    objdump -d --no-show-raw-insn --disassemble="app::$1" app > "$1.asm"
    grep -Fq "<app::$1>:" "$1.asm"
    grep -Ec '[[:space:]]callq?[[:space:]].*<(memmove|memcpy)>' "$1.asm" || true
}
# A read-only `?Big` formal borrows the binding's payload: the one copy left
# builds the literal's array into the optional, none is made for the call.
if [[ $(copies direct) -gt 1 ]]; then
    echo 'direct: the borrowed optional argument is copied' >&2
    exit 1
fi
# A task copies the payload into its record once, beside that same build.
if [[ $(copies spawned) -gt 2 ]]; then
    echo 'spawned: the task record takes more than one copy of the payload' >&2
    exit 1
fi

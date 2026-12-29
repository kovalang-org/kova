#!/usr/bin/env bash
# needs: objdump
# x86-64-only: checks the displacement of a scaled x86-64 load
# out-of-line: app::previous app::narrow app::narrow_signed app::signed_offset app::disp_min app::disp_below_min app::scaled_wrap app::from_tables app::wraps_forward
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
mkdir -p src
cp "$here/main.kova" src/main.kova
cp "$here/kova.toml" kova.toml

"$kova" build --release --internal-symbols --out-dir=. .
[[ $(./app) == 23 ]]
# 768 + 0 and 256 + 0, then 768 + 511 and 256 + 255; 200 + 100 wraps to 44 as a byte.
[[ $(./app tables) == '10241790 7' ]]
objdump -d --no-show-raw-insn --disassemble=app::from_tables app >tables.asm
# Each table's start is in its load.
for at in 0x1800 0x800; do
    grep -Eq "[[:space:]]$at\(%r[a-z0-9]+,%r[a-z0-9]+,8\)" tables.asm
done
if ./app underflow >panic.log 2>&1; then
    echo 'expected checked index subtraction to panic' >&2
    exit 1
fi
grep -F 'panic: integer overflow' panic.log
if ./app bounds >panic.log 2>&1; then
    echo 'expected the negative offset to fail the bounds check' >&2
    exit 1
fi
grep -F 'panic: index 18446744073709551615 is out of range for a length of 4' panic.log

printf '\n[release]\nchecks = false\n' >>kova.toml
"$kova" build --release --internal-symbols --out-dir=. .
[[ $(./app) == 23 ]]
# Both narrow subtractions must wrap before the result becomes a word index.
[[ $(./app wrap) == '19 23' ]]
[[ $(./app displacements) == '23 23 23' ]]
[[ $(./app displacements next) == '47 47 47' ]]
objdump -d --no-show-raw-insn --disassemble=app::disp_min app >disp_min.asm
grep -Eq 'mov[[:space:]]+-0x80000000\(%r[a-z0-9]+,%r[a-z0-9]+,4\),%[a-z0-9]+' disp_min.asm
objdump -d --no-show-raw-insn --disassemble=app::previous app >previous.asm
# Three u32 elements back, in the load itself, with no separate subtraction.
grep -Eq 'mov[[:space:]]+-0xc\(%r[a-z0-9]+,%r[a-z0-9]+,4\),%[a-z0-9]+' previous.asm
if grep -E '[[:space:]]sub[ql]?[[:space:]]' previous.asm | grep -vE ',%rsp$'; then
    echo 'expected the whole index offset in the load' >&2
    exit 1
fi

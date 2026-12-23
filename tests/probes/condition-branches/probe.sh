#!/usr/bin/env bash
# needs: objdump
# x86-64-only: x86-64 `setcc` in the disassembly
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/app.kova" app.kova
"$kova" build --out-dir=. --internal-symbols app.kova
./app
objdump -d --no-show-raw-insn app > app.asm

# A comparison under a condition is a branch, also beside a live owner; one that is a value is a `setcc`.
awk '
    /^[[:xdigit:]]+ </ { name = $2; seen[name] = 1; next }
    $2 ~ /^set/ || ($2 ~ /^rex/ && $3 ~ /^set/) { made[name]++ }
    END {
        if (!seen["<app::tested>:"] || made["<app::tested>:"] != 0 || !made["<app::stored>:"]) {
            print "expected no bool made in app::tested and one in app::stored"
            exit 1
        }
    }
' app.asm

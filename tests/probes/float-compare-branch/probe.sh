#!/usr/bin/env bash
# needs: objdump
# x86-64-only: x86-64 flags branches after `ucomiss` and `ucomisd`
# variants: dev release
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/app.kova" app.kova
flags=()
if [[ $4 == release ]]; then
    flags+=(--release)
    # Keep named bodies for disassembly, without disabling branch simplification.
    export KOVA_INTERNAL_OPT=simplify,promote,select
fi
"$kova" build ${flags[@]+"${flags[@]}"} --out-dir=. --internal-symbols app.kova
./app
objdump -d --no-show-raw-insn app > app.asm

# The next instruction after each branch-only compare reads its flags.
# Equality/inequality must have a parity branch; a data use still needs SETcc.
awk '
    /^[[:xdigit:]]+ </ {
        if (cmp) bad = 1
        cmp = ""
        relations = $2 ~ /^<app::relations\$/
        observe = $2 == "<app::observe>:"
        next
    }
    (relations || observe) && $1 ~ /:$/ {
        if (cmp && relations) {
            if ($2 !~ /^j[a-z]+$/ || $2 == "jmp") bad = 1
            direct[cmp]++
            if ($2 == "jp" || $2 == "jpe") parity[cmp]++
        }
        if (cmp && observe) {
            if ($2 !~ /^set/ && !($2 ~ /^rex/ && $3 ~ /^set/)) bad = 1
            observed++
        }
        cmp = $2 ~ /^ucomis[sd]$/ ? $2 : ""
    }
    END {
        if (bad || cmp || direct["ucomiss"] != 6 || direct["ucomisd"] != 6 ||
            parity["ucomiss"] != 2 || parity["ucomisd"] != 2 || observed != 1) {
            print "expected direct f32/f64 flags branches and one materialized comparison"
            exit 1
        }
    }
' app.asm

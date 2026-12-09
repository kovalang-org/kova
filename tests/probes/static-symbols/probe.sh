#!/usr/bin/env bash
# needs: readelf objdump
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
mkdir src
cp -R "$here/../../cases/effects/process_self" src/program
export CC=/bin/false

functions() {
    readelf -sW "$1" > symbols
    awk -v name="$2" -v bind="$3" '
        $3 > 0 && $4 == "FUNC" && $5 == bind && $8 == name { found=1 }
        END { exit !found }
    ' symbols
}

"$kova" build --out-dir=. --release src/program
readelf -SW process_self > symbols
if grep -q '\.symtab' symbols; then exit 1; fi
./process_self env > plain.out
for command in check run test; do
    status=0
    "$kova" "$command" --internal-symbols src/program > reject.out 2>&1 || status=$?
    [[ $status == 2 ]]
done
reject_build() {
    local status=0
    "$kova" build --out-dir=. --release --internal-symbols "$@" > reject.out 2>&1 || status=$?
    [[ $status == 2 ]]
    grep -Fq 'requires a `build` executable written by the built-in linker' reject.out
}
reject_build --sanitize src/program
reject_build "$here/../../cases/c-abi/c_library"
reject_build "$here/../../cases/c-abi/c_small_ints"
for tier in dev release; do
    flags=()
    [[ $tier == dev ]] || flags+=(--release --internal-symbols)
    "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} src/program
    mv process_self first
    "$kova" build --out-dir=. ${flags[@]+"${flags[@]}"} src/program
    cmp first process_self
    readelf -lWd process_self > program.elf
    if grep -Eq 'INTERP|\(NEEDED\)' program.elf; then exit 1; fi
    ./process_self env > symbols.out
    cmp plain.out symbols.out
    functions process_self process_self::main GLOBAL
    functions process_self kova_start GLOBAL
    functions process_self _mi_malloc_generic GLOBAL
    functions process_self kova_diag_record LOCAL
    objdump --disassemble=process_self::main process_self > main.asm
    grep -Fq '<process_self::main>:' main.asm
    echo "static symbols $tier: sized Kova, runtime and heap functions; static ELF"
done

#!/usr/bin/env bash
# needs: objdump nm
# linux-only: reads what only an ELF executable has or the built-in ELF linker writes (readelf, objdump of a symbol, `--internal-symbols`, GNU ld options)
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cases=$here/../../cases/expressions
cd "$3"
cp -R "$cases/dev_operator_trace" src
cp -R "$here/client" "$here/measures" .
cp "$cases/dev_operator_spans/spans.kova" "$cases/dev_operator_vectors/vectors.kova" "$here/retained.kova" "$here/lanes.kova" .

build_pair() {
    "$kova" build --out-dir=inlined "$1"
    KOVA_INTERNAL_OPT=off "$kova" build --out-dir=called "$1"
}

same_panic() {
    for tier in inlined called; do
        status=0
        "./$tier/$@" >"$tier/out" 2>"$tier/err" || status=$?
        [[ $status == 134 ]]
    done
    cmp inlined/out called/out
    cmp inlined/err called/err
}

asm() {
    objdump -d --no-show-raw-insn --disassemble="$2" "$1"
}

# A direct call: x86-64's `call`, arm64's `bl`.
call='(callq?|bl)'
cold_call="[[:space:]]$call[[:space:]].*<kova_inline_panic>"

build_pair src
same_panic dev_operator_trace
grep -F 'in Count + Count' inlined/err
grep -F 'src/main.kova:15:29' inlined/err
asm inlined/dev_operator_trace dev_operator_trace::main > inlined.asm
grep -Eq "$cold_call" inlined.asm
asm called/dev_operator_trace dev_operator_trace::main > called.asm
if grep -Eq "$cold_call" called.asm; then
    echo 'operator spliced with optimisation disabled' >&2
    exit 1
fi

# The accumulating call and both nested calls actually splice. The standalone
# trace case exercises the inner overflow and outer divide-by-zero separately.
"$kova" build --out-dir=inlined spans.kova
asm inlined/spans app::accumulate > accumulate.asm
grep -Eq "$cold_call" accumulate.asm
asm inlined/spans app::divide > divide.asm
grep -Eq "$cold_call" divide.asm
if grep -Eq "[[:space:]]$call[[:space:]].*Duration_[_+/*-]" divide.asm; then
    echo 'nested duration operation was left as a call' >&2
    exit 1
fi

# f64 addition has no panic edge. Inspect its arithmetic rather than looking
# for a trace helper or merely checking the numerical answer.
"$kova" build --out-dir=inlined vectors.kova
asm inlined/vectors app::sum > vector.asm
grep -Eq '[[:space:]](addsd|fadd)[[:space:]]' vector.asm
if grep -Eq "[[:space:]]$call[[:space:]]" vector.asm; then
    echo 'generic vector addition was left as a call' >&2
    exit 1
fi
asm inlined/vectors app::checked_sum > checked_vector.asm
grep -Eq "$cold_call" checked_vector.asm

# Vector operations have no frame of their own. The image drops a body whose every call was spliced, and keeps
# the one that loops.
build_pair lanes.kova
same_panic lanes
grep -F 'lanes.kova:5:13' inlined/err
nm inlined/lanes > inlined.names
nm called/lanes > called.names
for symbol in u8x16.load u8x16.filled mask8x16.first; do
    grep -Eq "std::vectors::$symbol\$" called.names
    if grep -Eq "std::vectors::$symbol\$" inlined.names; then
        echo "$symbol was left as a call" >&2
        exit 1
    fi
done
grep -Fq std::vectors::u8x16.load_padded inlined.names

"$kova" build --out-dir=inlined retained.kova
./inlined/retained
asm inlined/retained app::main > retained.asm
for symbol in 'Calling_\+_Calling' 'Looping_\+_Looping' 'Cyclic_\+_Cyclic' 'Indexed_/_usize'; do
    grep -Eq "[[:space:]]$call[[:space:]].*$symbol>" retained.asm
done

build_pair client
same_panic client
grep -F 'measures/src/measures.kova:6:27' inlined/err
grep -F 'src/main.kova:6:37' inlined/err
asm inlined/client client::main > dependency.asm
grep -Eq "$cold_call" dependency.asm

# A warm development cache must not hide a change to an inlined dependency.
unset KOVA_TEST_FRESH
export XDG_CACHE_HOME="$PWD/cache"
"$kova" test client > first.txt
grep -F 'pass  src/sum.test.kova "count sum"' first.txt
"$kova" test client > warm.txt
grep -F 'cached  src/sum.test.kova "count sum"' warm.txt
sed -i 's/+% 0/+% 1/' measures/src/measures.kova
status=0
"$kova" test client > edited.txt || status=$?
[[ $status == 1 ]]
grep -F 'sum.n: 43' edited.txt

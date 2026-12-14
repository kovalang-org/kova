#!/usr/bin/env bash
# needs: objdump
# x86-64-only: x86-64 copies and compares (`movups`, `ucomisd`) in the disassembly
# out-of-line: app::sum
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
"$kova" build --release --internal-symbols --out-dir=. app.kova
[[ $(./app) == 22 ]]
objdump -d --no-show-raw-insn --disassemble=app::sum app > sum.asm
if ! grep -Fq '<app::sum>:' sum.asm; then
    echo 'sum: spliced into main despite `# out-of-line`' >&2
    exit 1
fi
# The method is spliced and its first test reads the array item in place.
# The present result can still need a wide copy after the test.
if grep -Eq '[[:space:]]callq?[[:space:]].*<app::Row.shift>' sum.asm; then
    echo 'sum: Row.shift stayed out of line' >&2
    exit 1
fi
# Where block layout puts the rest of the loop is not the question, so the
# check reads the test's own block, from the nearest branch target or jump
# before it: no wide copy there before the test, and one of the values it
# compares is loaded from the item, not from the frame (a copy) or through an
# address taken in the frame. Where the zero comes from is not checked.
awk -F'\t' '
    function frame(mem) { return mem ~ /\(%[re][bs]p[,)]/ }
    function base(mem) { sub(/^[^(]*\(/, "", mem); sub(/[,)].*$/, "", mem); return mem }
    # The instruction in the block, before `i`, that last writes `r`, or 0.
    function writer(r, i) {
        for (i--; i >= top; i--) if (dst[i] == r) return i
        return 0
    }
    # 1 where the operand `x`, at instruction `i`, comes from the item in
    # place, else 0.
    function source(x, i,    w, b) {
        if (x !~ /^%/) {
            if (frame(x) || x ~ /\(%rip\)/) return 0
            b = base(x)
            w = writer(b, i)
            return !(w && op[w] == "lea" && frame(src[w]))
        }
        w = writer(x, i)
        if (!w) return 0
        if (op[w] !~ /^movs[sd]$/ || src[w] ~ /^%/) return 0
        return source(src[w], w)
    }
    NF >= 2 && $1 ~ /:$/ {
        n++
        at[n] = $1
        gsub(/[ :]/, "", at[n])
        text = $2
        sub(/^(rex[.A-Z]* +)+/, "", text)
        op[n] = text
        sub(/ .*$/, "", op[n])
        args = text
        sub(/^[^ ]* */, "", args)
        sub(/ <.*$/, "", args)
        dst[n] = args
        sub(/^.*,/, "", dst[n])
        src[n] = args
        sub(/,[^,]*$/, "", src[n])
        if (op[n] ~ /^j/) target[args] = 1
        if (!test && op[n] ~ /^u?comisd$/) test = n
    }
    END {
        if (!test) {
            print "sum: no float test" > "/dev/stderr"
            exit 1
        }
        for (top = test; top > 1; top--) {
            if (at[top] in target || op[top - 1] ~ /^(j|ret)/) break
        }
        for (i = top; i < test; i++) {
            if (op[i] == "movups") {
                print "sum: a wide copy before the test, at " at[i] > "/dev/stderr"
                exit 1
            }
        }
        if (source(src[test], test) + source(dst[test], test) != 1) {
            print "sum: the test at " at[test] " does not compare the item in place" > "/dev/stderr"
            exit 1
        }
    }' sum.asm

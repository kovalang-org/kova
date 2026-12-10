# Reads `objdump -d --no-show-raw-insn` of one function. Finds its last backward branch (the
# loop) and splits the loop's code into straight-line runs at branches and their targets.
# Fails when a run reads or writes the frame (`(%rbp)`) and calls nothing: a value of the
# loop kept in memory on a path without a call.
# Addresses compare as hex strings of one width, as POSIX awk reads no hex.
function pad(x) { while (length(x) < 16) x = "0" x; return x }
$1 ~ /^[0-9a-f]+:$/ {
    addr = pad(substr($1, 1, length($1) - 1))
    n++; at[n] = addr; text[n] = $0; op[n] = $2
    target[n] = ""
    if ($2 ~ /^j/ && $3 ~ /^[0-9a-f]+$/) target[n] = pad($3)
}
END {
    for (i = 1; i <= n; i++) if (target[i] != "" && target[i] < at[i]) { top = target[i]; bottom = at[i] }
    if (bottom == "") { print "no loop found"; exit 1 }
    for (i = 1; i <= n; i++) if (target[i] != "" && target[i] >= top && target[i] <= bottom) leader[target[i]] = 1
    bad = 0; frame = 0; called = 0
    for (i = 1; i <= n; i++) {
        if (at[i] < top || at[i] > bottom) continue
        if (leader[at[i]]) { if (frame && !called) bad = 1; frame = 0; called = 0 }
        if (text[i] ~ /\(%rbp\)/) { frame = 1; line = text[i] }
        if (op[i] ~ /^call/) called = 1
        if (op[i] ~ /^j/) { if (frame && !called) bad = 1; frame = 0; called = 0 }
        if (bad) { print "frame access on a path without a call:" line; exit 1 }
    }
    if (frame && !called) { print "frame access on a path without a call:" line; exit 1 }
}

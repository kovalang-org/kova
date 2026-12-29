# Reads `objdump -d --no-show-raw-insn` of one function. Check every straight-line run in a
# loop: a frame access without a call there means a loop value was kept in memory. A rare
# call can follow the return and jump back to rejoin the loop, so an address interval would
# include the epilogue and could miss part of the loop.
$1 ~ /^[0-9a-f]+:$/ {
    addr = substr($1, 1, length($1) - 1)
    n++; row[addr] = n; text[n] = $0; op[n] = $2
    if ($2 ~ /^j/ && $3 ~ /^[0-9a-f]+$/) target[n] = $3
}
# Can a path from this instruction come back to start? Stamp the search with its starting row.
function cycles(i, start) {
    while (i && i <= n && seen[i] != start) {
        seen[i] = start
        if (i in target && cycles(row[target[i]], start)) return 1
        if (op[i] ~ /^(jmp|ret|ud2)/) return 0
        i++
    }
    return i == start
}
END {
    for (i in target) leader[row[target[i]]] = 1
    for (i = 1; i <= n; i++) {
        if (!cycles(i, i)) continue
        loop = 1
        if (text[i] ~ /\(%rbp\)/) frame = text[i]
        if (op[i] ~ /^call/) called = 1
        if (op[i] ~ /^j/ || (i + 1) in leader) {
            if (frame && !called) { print "frame access on a path without a call:" frame; exit 1 }
            frame = ""; called = 0
        }
    }
    if (!loop) { print "no loop found"; exit 1 }
}

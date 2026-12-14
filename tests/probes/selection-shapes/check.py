#!/usr/bin/env python3
"""Fail on the two-instruction shapes x86-64 release selection replaced, in the `app::` bodies of
objdump's disassembly (check.py APP.ASM): a constant extended again after it was written, and a
constant stored through a register.
"""
import re
import sys


def low(reg):
    """`eax`, `rax`, `al` and `r8d`, `r8` alike: the register's name without its width."""
    reg = re.sub(r'^r(\d+)[dwb]?$', r'r\1', reg)
    return re.sub(r'^[re]?([a-d])[xlh]$', r'\1', re.sub(r'^[re]?(si|di|bp|sp)l?$', r'\1', reg))


rows, fn = [], None
for line in open(sys.argv[1]).read().splitlines():
    head = re.match(r'[0-9a-f]+ <(.*)>:$', line)
    if head:
        fn = head.group(1)
        continue
    m = re.match(r'\s*[0-9a-f]+:\t(.*)$', line)
    if m and fn and fn.startswith('app::'):
        rows.append((fn, re.sub(r'^rex ', '', m.group(1).split('#')[0].strip())))

found = []
for k, (fn, ins) in enumerate(rows):
    nxt = rows[k + 1][1] if k + 1 < len(rows) and rows[k + 1][0] == fn else ''
    c = re.match(r'mov\s+\$0x[0-9a-f]+,%(\w+)$', ins)
    if c:
        ext = re.match(r'(?:mov|movzbq|movzwq)\s+%(\w+),%(\w+)$', nxt)
        if ext and low(ext.group(1)) == low(ext.group(2)) == low(c.group(1)):
            found.append(f'{fn}: a constant extended again: {ins}; {nxt}')
        store = re.match(r'mov[bwlq]?\s+%(\w+),\S*\)$', nxt)
        if store and low(store.group(1)) == low(c.group(1)):
            found.append(f'{fn}: a constant stored through a register: {ins}; {nxt}')
for f in found:
    print(f, file=sys.stderr)
sys.exit(1 if found else 0)

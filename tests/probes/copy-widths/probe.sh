#!/usr/bin/env bash
# needs: objdump python3
# x86-64-only: reads x86-64 stores and loads in the disassembly
set -euo pipefail
kova=$1
here=$(dirname "$(realpath "$0")")
cd "$3"
cp "$here/main.kova" app.kova
# In development and in release: a frame slot written by a store narrower than a word and read
# back by a word load that covers it, on a path with no join between them: the load can't take
# its bytes from the store and waits for it to reach the cache. Development puts such a word
# together from registers, which it does within a block: there a branch ends the path.
cat > check.py <<'PY'
import re, sys
store = re.compile(r'\t(?:rex )?mov([bwl]?)\s+(\S+),(-0x[0-9a-f]+)\(%rbp\)$')
load = re.compile(r'\t(?:rex )?mov\s+(-0x[0-9a-f]+)\(%rbp\),%r(?:[a-ds]x|[sd]i|[0-9]+)$')
narrow = {'b': 1, 'w': 2, 'l': 4}
ends = r'\t(jmp|call|ret)\b' if sys.argv[2] == 'release' else r'\t(j[a-z]+|call|ret)\b'
lines = open(sys.argv[1]).read().splitlines()
targets = {m.group(1) for m in map(re.compile(r'\tj[a-z]+\s+([0-9a-f]+) <').search, lines) if m}
fn, written, found = None, {}, []
for line in lines:
    if line.split(':')[0].strip() in targets:
        written = {}
    head = re.match(r'[0-9a-f]+ <(.*)>:$', line)
    if head:
        fn, written = head.group(1), {}
        continue
    if not fn or not fn.startswith('app::'):
        continue
    if re.search(ends, line):
        written = {}
        continue
    s = store.search(line)
    if s:
        suffix, source, at = s.groups()
        width = narrow.get(suffix) or (4 if re.fullmatch(r'%(e[a-z]{2}|r\d+d)', source) else
                                       2 if re.fullmatch(r'%([a-d]x|[sd]i|r\d+w)', source) else
                                       1 if re.fullmatch(r'%([a-d]l|[sd]il|r\d+b)', source) else 8)
        start = -int(at[1:], 16)
        for b in range(start, start + width):
            written[b] = width
        continue
    l = load.search(line)
    if l:
        start = -int(l.group(1)[1:], 16)
        if any(written.get(b, 8) < 8 for b in range(start, start + 8)):
            found.append(f'{fn}: {line.strip()}')
for f in found:
    print(f'a word load of narrower stores: {f}', file=sys.stderr)
sys.exit(1 if found else 0)
PY
for mode in development release; do
    flag=
    [[ $mode == development ]] || flag=--release
    "$kova" build --out-dir=. $flag --internal-symbols app.kova
    [[ $(./app) == "3635 29073 11698 123 37554 130666" ]]
    objdump -d --no-show-raw-insn app > app.asm
    python3 check.py app.asm $mode
done

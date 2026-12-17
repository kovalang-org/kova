#!/usr/bin/env python3
"""Generate a 26,116-line scalar program with 256 reachable private callees."""

from pathlib import Path
import sys


def source():
    for i in range(256):
        yield f'fn part_{i}(input: u8) u8 {{'
        yield '    var x = input'
        for j in range(96):
            mul = (i * 23 + j * 13) % 124 * 2 + 3
            inc = (i * 3 + j * 19) % 254 + 1
            yield f'    x = (x *% {mul}) +% {inc}'
        yield '    return x'
        yield '}'
        yield ''
    yield 'fn main() u8 {'
    yield '    var x: u8 = 1'
    for i in range(256):
        yield f'    x = part_{i}(x)'
    yield '    return x'
    yield '}'


text = '\n'.join(source()) + '\n'
if len(sys.argv) == 2:
    path = Path(sys.argv[1])
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
else:
    print(text, end='')

#!/usr/bin/env python3
"""Generate a scalar program with one reachable private callee per part."""

import argparse
from pathlib import Path


def source(parts, seed):
    for i in range(parts):
        yield f'fn part_{i}(input: u8) u8 {{'
        yield '    var x = input'
        for j in range(96):
            mul = (seed + i * 23 + j * 13) % 124 * 2 + 3
            inc = (seed + i * 3 + j * 19) % 254 + 1
            yield f'    x = (x *% {mul}) +% {inc}'
        yield '    return x'
        yield '}'
        yield ''
    yield 'fn main() u8 {'
    yield '    var x: u8 = 1'
    for i in range(parts):
        yield f'    x = part_{i}(x)'
    yield '    return x'
    yield '}'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', nargs='?', type=Path)
    parser.add_argument('--parts', type=int, default=256)
    parser.add_argument('--seed', type=int, default=0)
    args = parser.parse_args()
    if args.parts < 1:
        parser.error('--parts must be positive')
    text = '\n'.join(source(args.parts, args.seed)) + '\n'
    if args.output is None:
        print(text, end='')
    else:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(text)


if __name__ == '__main__':
    main()

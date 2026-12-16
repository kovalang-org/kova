#!/usr/bin/env python3
"""Write an accepted/rejected pair with one wrapping operator per source line."""

import argparse
from pathlib import Path


HEAD = """import std
import std::stdout

const STEP: u64 = 7

struct Guard implements std::Cleanup {}

fn (_: mut Guard)->cleanup() {}

fn walk(a: u64, b: u64, c: u64, choose: bool) u64 {
    if choose {
        hold (Guard{}) {
            return (
                a
"""
TAIL = """            )
        }
    }
    return a
}

fn main(io: std::Io) !std::IoError {
    try stdout::print("${walk(37, 11, 7, true)}\\n", io)
}
"""
OPS = ('+% b', '-% b', '+% c', '-% c')


def source(depth, bad):
    rows = [OPS[(i ^ (i >> 3) ^ (i >> 7)) & 3] for i in range(depth)]
    # Keep the accepted body and rejected sibling at the same logical span.
    # The last operand is visited after checking the hold and all inner turns.
    rows.append('+% step' if bad else '+% STEP')
    return HEAD + ''.join(f'                {op}\n' for op in rows) + TAIL


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('scratch', type=Path)
    cli.add_argument('--depth', type=int, default=32_768)
    args = cli.parse_args()
    if args.depth < 1:
        cli.error('--depth must be positive')
    for dirname, depth, bad in (
        ('accept', args.depth, False),
        ('reject', args.depth, True),
        ('small', 4, False),
    ):
        parent = args.scratch / dirname
        parent.mkdir(parents=True, exist_ok=True)
        (parent / 'branch.kova').write_text(source(depth, bad), encoding='utf-8')


if __name__ == '__main__':
    main()

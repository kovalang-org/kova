#!/usr/bin/env python3
"""Write the slice's packages: an accepted/rejected pair with one wrapping operator per
source line, an accepted/rejected pair of bodies with locals, assignments and scopes, and
an accepted/rejected pair of calls of the file's functions."""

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
LOCALS_HEAD = """import std
import std::stdout

const STEP: u64 = 7

"""

LOCALS = LOCALS_HEAD + """struct Guard implements std::Cleanup {}

fn (_: mut Guard)->cleanup() {}

fn locals(a: u64, b: u64) u64 {
    let sum: u64 = a +% b
    var total: u64 = sum -% STEP
    total = total +% a
    total +%= b
    total -%= STEP
    return total
}

fn scopes(a: u64, b: u64, first: bool, second: bool) u64 {
    var total: u64 = a
    if first {
        let inner: u64 = total +% b
        total = inner
    } else if second {
        let inner: u64 = total -% b
        total = inner
    } else {
        total -%= STEP
    }
    hold (Guard{}) {
        let held: u64 = total +% STEP
        total = held
    }
    return total
}

fn flags(first: bool, second: bool) bool {
    var seen: bool = first
    let start = true
    seen = start
    if second {
        return seen
    }
    return first
}

fn early(first: bool) {
    if first {
        return
    }
    let unread: u64 = 5
    var fixed: u64 = 9
    var written: u64 = fixed
    written = fixed
}

fn leaves(a: u64, first: bool) u64 {
    if first {
        return a
    } else {
        return STEP
    }
    let after: u64 = a
}

fn main(io: std::Io) !std::IoError {
    early(false)
    try stdout::print(
        "${locals(3, 4)} ${scopes(5, 6, true, false)} ${flags(true, false)} ${leaves(1, true)}\\n",
        io,
    )
}
"""

LOCALS_REJECTED = LOCALS_HEAD + """fn shadow(a: u64) u64 {
    let b: u64 = a +% STEP
    let a: u64 = b
    return a
}

fn fixed_let(a: u64) u64 {
    let fixed: u64 = a
    fixed = a +% STEP
    return fixed
}

fn read_only(a: u64) u64 {
    a = STEP
    return a
}

fn ended(a: u64, first: bool) u64 {
    var total: u64 = a
    if first {
        let inner: u64 = total +% STEP
        total = inner
    }
    return total +% inner
}

fn go_form(a: u64) u64 {
    x := a +% STEP
    return x
}

fn discarded(a: u64) u64 {
    let _ = a +% STEP
    return a
}

fn badly_named(a: u64) u64 {
    let wideValue: u64 = a
    return wideValue
}

fn late(a: u64, b: u64) u64 {
    var t: u64 = a
    t +%= b
    return t -% step
}

fn constant(a: u64) u64 {
    STEP = a
    return a
}

fn undeclared(a: u64) u64 {
    total = a
    return a
}

fn falls(a: u64, first: bool) u64 {
    if first {
        return a
    }
}

fn main(io: std::Io) !std::IoError {
    try stdout::print(
        "${falls(0, true)} ${shadow(1)} ${fixed_let(2)} ${read_only(3)} ${ended(4, true)} ${go_form(5)} ${discarded(6)} ${badly_named(7)} ${late(8, 9)} ${constant(10)} ${undeclared(11)}\\n",
        io,
    )
}
"""



CALLS_HEAD = """import std
import std::stdout

const STEP: u64 = 7

fn add(a: u64, b: u64) u64 {
    return a +% b
}

fn flag(on: bool) bool {
    return on
}

fn ping(_: u64) {}

fn seven() u64 {
    return STEP
}

"""

CALLS = CALLS_HEAD + """fn twice(x: u64) u64 {
    return add(x, x)
}

fn nested(x: u64, y: u64) u64 {
    let s: u64 = add(add(x, STEP), twice(y))
    var t: u64 = add(s, 1)
    t = add(t, seven())
    t +%= twice(t)
    return t -% add(s, (y))
}

fn lines(x: u64, on: bool) u64 {
    ping(x)
    twice(x)
    seven()
    if flag(on) {
        ping(add(x, x))
    } else if flag(true) {
        return 0
    }
    return x
}

fn kept(x: u64) u64 {
    let once: u64 = add(x, 1)
    let within: u64 = x +% twice(x)
    var changed: u64 = 0
    changed = add(x, STEP)
    return x
}

fn main(io: std::Io) !std::IoError {
    try stdout::print("${twice(3)} ${nested(1, 2)} ${lines(4, true)} ${kept(5)}\\n", io)
}
"""

CALLS_REJECTED = CALLS_HEAD + """fn few(x: u64) u64 {
    return add(x)
}

fn many(x: u64) u64 {
    return add(x, x, x)
}

fn none(x: u64) u64 {
    return seven(x)
}

fn literal(x: u64) u64 {
    return add(x, true)
}

fn convert(on: bool, x: u64) u64 {
    return add((on), x)
}

fn compare(x: u64) bool {
    return flag(x)
}

fn unnamed(on: bool) u64 {
    ping(on)
    return 0
}

fn nothing(x: u64) u64 {
    return ping(x)
}

fn misspelled(x: u64) u64 {
    return ad(x, x)
}

fn unknown(x: u64) u64 {
    return zzz(x)
}

fn void_arg(x: u64) u64 {
    return add(ping(x), x)
}

fn line(x: u64) u64 {
    add(x)
    return x
}

fn later(x: u64, on: bool) u64 {
    let y: u64 = add(on, x +% x)
    return add(y, flag(x))
}

fn spread(a_rather_long_first_value_name: u64, a_rather_long_flag_name: bool) u64 {
    return add(
        a_rather_long_first_value_name +% a_rather_long_first_value_name,
        a_rather_long_flag_name,
    )
}

fn discarded(x: u64) u64 {
    let _ = add(x, 1)
    let _ = x +% add(x, 1)
    return x
}

fn main(io: std::Io) !std::IoError {
    try stdout::print("${few(1)}\\n", io)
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
    # Each rejected body has its own error; a refused build's second check reports them all.
    for dirname, text in (('statements', LOCALS), ('statements-reject', LOCALS_REJECTED)):
        parent = args.scratch / dirname
        parent.mkdir(parents=True, exist_ok=True)
        (parent / 'locals.kova').write_text(text, encoding='utf-8')
    for dirname, text in (('calls', CALLS), ('calls-reject', CALLS_REJECTED)):
        parent = args.scratch / dirname
        parent.mkdir(parents=True, exist_ok=True)
        (parent / 'calls.kova').write_text(text, encoding='utf-8')


if __name__ == '__main__':
    main()

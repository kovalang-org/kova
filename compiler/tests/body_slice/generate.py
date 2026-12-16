#!/usr/bin/env python3
"""Write the slice's packages: an accepted/rejected pair with one wrapping operator per
source line, an accepted/rejected pair of bodies with locals, assignments and scopes, an
accepted/rejected pair of constants and bodies whose values are worked out, and an
accepted/rejected pair of calls of the file's functions."""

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

# Constants worked out from operators, conversions and other constants, and
# bodies over every integer width. `@SPINE@` and `@DEEP@` are the deep spines.
EXPRS = """import std
import std::stdout

const STEP: u64 = 7
const MASK: u64 = (1 << 20) - 1
const SMALL: u8 = 200 + 55
const SIGNED: i32 = -5 * 7
const WIDE: u64 = STEP * 1000 + MASK
const ON: bool = STEP > 3 && MASK != 0
const LOW: i8 = -128
const FLIP: u16 = ~0 ^ 255
const BYTE: u8 = u8(STEP * 30)
const WRAPS: u8 = BYTE *% 3
const HALF: i64 = -(i64(WIDE) / -2 % 1000)
const NEG_SHIFT: i32 = SIGNED >> 2
const REM: i32 = SIGNED % -4
const FLIPPED: i8 = ~LOW
const WRAPPED: i8 = LOW -% 1
const SHL: u8 = BYTE << 3
const MASKED: i16 = (i16(SIGNED) ^ -256) & 0x7ff
const QUOTIENT: i64 = HALF / -7
const DEEP: u64 = (
    STEP
@DEEP@)

fn mixed(a: u64, b: u64, x: i32, f: bool) u64 {
    let y: i32 = x * SIGNED - 4 / 2 % 3
    let z: u64 = ((a & MASK) | (b << 3)) ^ (WIDE >> 2)
    let n: i32 = -y + i32(LOW)
    let q: bool = (!f && ON) || (a >= b && x < n)
    if q {
        return z +% u64(SMALL) + u64(FLIP)
    }
    return a - STEP * 2 + b / 4 - (STEP * 3) + u64(WRAPS) + u64(HALF)
}

fn narrow(a: u8, b: i16) u8 {
    let c: u8 = ~a & 0x7f
    let d: i16 = b >> 2
    let e: bool = c != 3 && d <= -1
    if e || !(a < 4) {
        return c -% 1
    }
    return u8(STEP) + 1
}

fn folded(a: i64) i64 {
    let bits: i64 = i64(NEG_SHIFT) + i64(REM) + i64(FLIPPED) + i64(WRAPPED)
    return a + bits + i64(SHL) + i64(MASKED) + QUOTIENT + HALF
}

fn spine(a: u64, b: u64) u64 {
    return (
        a
@SPINE@    )
}

fn main(io: std::Io) !std::IoError {
    try stdout::print(
        "${mixed(1, 2, 3, true)} ${narrow(5, -6)} ${spine(1000, 3)} ${DEEP} ${folded(1)}\\n",
        io,
    )
}
"""

# Each constant and each body has one error of working out a value.
EXPRS_REJECTED = """import std
import std::stdout

const STEP: u64 = 7
const STEP_BYTE: u8 = 7
const OVER: u8 = 200 + 100
const BIG: u8 = u8(STEP) * 40
const ZERO: u64 = STEP / (STEP - 7)
const SHIFT: u32 = 1 << u32(STEP * 5)
const NEGATIVE: u64 = -STEP
const LOOP: u64 = LOOP + 1
const FIRST: u64 = SECOND * 2
const SECOND: u64 = FIRST
const LOW: i8 = -128 - 1
const UNDER: u64 = STEP - 8
const NARROW: u8 = u8(STEP * 40)
const NAMED: u64 = step
const LOW_BYTE: i8 = -128
const NEG_MIN: i8 = -LOW_BYTE
const LOW_WORD: i64 = -9223372036854775808
const DIV_MIN: i64 = LOW_WORD / -1
const TALL: u8 = (
    STEP_BYTE
@TALL@)

fn under(a: u64) u64 {
    let x: u64 = STEP - 8
    return a + x
}

fn by_zero(a: u64) u64 {
    return a / (STEP - STEP)
}

fn wide(a: u64) u64 {
    return a << 64
}

fn literal(a: u8) u8 {
    let y: u8 = 300
    return a + y
}

fn steps(a: u8) u8 {
    let y: u8 = 200 + 100 - 100
    return a + y
}

fn negate(a: u64) u64 {
    return -a
}

fn convert(a: u64) u64 {
    return a + u64(u8(STEP * 40))
}

fn always(a: u64) bool {
    return a >= 0
}

fn shift_by(a: u32) u32 {
    return a << u32(STEP * 5)
}

fn neg_min() i8 {
    return -LOW_BYTE
}

fn tall(a: u8) u8 {
    return a + (
        STEP_BYTE
@SPINE@    )
}

fn main(io: std::Io) !std::IoError {
    try stdout::print(
        "${OVER} ${BIG} ${ZERO} ${SHIFT} ${NEGATIVE} ${LOOP} ${FIRST} ${LOW} ${UNDER} ${NARROW} ${NAMED} ${TALL} ${NEG_MIN} ${DIV_MIN}\\n",
        io,
    )
    try stdout::print(
        "${under(1)} ${by_zero(1)} ${wide(1)} ${literal(1)} ${steps(1)} ${negate(1)} ${convert(1)} ${always(1)} ${shift_by(1)} ${tall(1)} ${neg_min()}\\n",
        io,
    )
}
"""
EXPR_OPS = ('+ STEP', '- STEP', '+ (b * 2)', '- (b * 2)', '+ (STEP << 2)', '- (STEP << 2)')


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
    accepted, rejected = expressions(args.depth)
    for dirname, text in (('exprs', accepted), ('exprs-reject', rejected)):
        parent = args.scratch / dirname
        parent.mkdir(parents=True, exist_ok=True)
        (parent / 'exprs.kova').write_text(text, encoding='utf-8')
    for dirname, text in (('calls', CALLS), ('calls-reject', CALLS_REJECTED)):
        parent = args.scratch / dirname
        parent.mkdir(parents=True, exist_ok=True)
        (parent / 'calls.kova').write_text(text, encoding='utf-8')


def expressions(depth):
    """The accepted and rejected expression packages for `depth` operators."""
    # The existing compiler works a constant out recursively on the native
    # stack, which a 32,768-operator constant overflows (in a build, and in a
    # check that reports its last step), so the constant spines are half the
    # depth; the bodies' spines are checked on worklists in both compilers.
    half = max(depth // 2, 1)
    spine = ''.join(f'        {EXPR_OPS[i % 6]}\n' for i in range(depth))
    deep = ''.join(f'    {"+" if i % 2 == 0 else "-"} STEP\n' for i in range(half))
    accepted = EXPRS.replace('@SPINE@', spine).replace('@DEEP@', deep)
    tall = ''.join('    + STEP_BYTE\n' for _ in range(half))
    over = ''.join('        + STEP_BYTE\n' for _ in range(depth))
    rejected = EXPRS_REJECTED.replace('@TALL@', tall).replace('@SPINE@', over)
    return accepted, rejected


if __name__ == '__main__':
    main()

#!/usr/bin/env python3
"""Write the slice's packages: an accepted/rejected pair with one wrapping operator per
source line, an accepted/rejected pair of bodies with locals, assignments and scopes, an
accepted/rejected pair of constants and bodies whose values are worked out, an
accepted/rejected pair of calls of the file's functions, an accepted/rejected pair of
bodies that move owned records, an accepted/rejected pair of operators declared on a
record of the file, an accepted/rejected pair of bodies with views, and a rejected
package of dereferences and calls of `std::ptr`."""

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



MOVES = LOCALS_HEAD + """struct Res implements std::Cleanup {}

fn (_: mut Res)->cleanup() {}

fn (_: Res).peek() u64 {
    return 1
}

fn pass() Res {
    let g = Res{}
    let h: Res = own g
    return h
}

fn early(first: bool) Res {
    let g = Res{}
    if first {
        return g
    }
    var h = Res{}
    h = own g
    return h
}

fn maybe(first: bool) {
    let g = Res{}
    if first {
        let h: Res = own g
    }
}

fn swap(first: bool, second: bool) Res {
    var a = Res{}
    var b = Res{}
    if first {
        let t: Res = own a
        a = own b
        b = own t
    } else if second {
        a = Res{}
    } else {
        return b
    }
    return a
}

fn renew(first: bool) Res {
    var g = Res{}
    let kept: Res = own g
    if first {
        g = own kept
    } else {
        g = Res{}
    }
    return g
}

fn counted(n: u64, first: bool) u64 {
    var total: u64 = n
    let g = Res{}
    if first {
        let h: Res = own g
        total = total +% STEP
    }
    return total
}

fn aborted(first: bool) u64 {
    let g = Res{}
    if first {
        let h: Res = own g
        return h.peek()
    }
    return STEP
}

fn after_abort(first: bool) Res {
    let g = Res{}
    if first {
        return g
    }
    return g
}

fn main(io: std::Io) !std::IoError {
    maybe(true)
    try stdout::print(
        "${pass().peek()} ${early(true).peek()} ${swap(true, false).peek()} ${renew(false).peek()} ${counted(1, true)} ${aborted(false)} ${after_abort(true).peek()}\\n",
        io,
    )
}
"""

MOVES_REJECTED = LOCALS_HEAD + """struct Res implements std::Cleanup {}

fn (_: mut Res)->cleanup() {}

fn (_: Res).peek() u64 {
    return 1
}

fn twice() Res {
    let g = Res{}
    let h: Res = own g
    let k: Res = own g
    let again: Res = own g
    return k
}

fn branch(first: bool, second: bool) Res {
    let g = Res{}
    if first {
        let h: Res = own g
        return h
    } else if second {
        var h = Res{}
        h = own g
        return h
    }
    var k = Res{}
    k = own g
    return k
}

fn joined(first: bool) Res {
    let g = Res{}
    if first {
        var h = Res{}
        h = own g
        return h
    }
    return g
}

fn either(first: bool) Res {
    let g = Res{}
    var k = Res{}
    if first {
        k = own g
    } else {
        let h: Res = own g
    }
    return g
}

fn unmarked() Res {
    let g = Res{}
    var h = Res{}
    h = g
    return h
}

fn unmarked_used() Res {
    let g = Res{}
    var h = g
    return g
}

fn returned() Res {
    let g = Res{}
    return own g
}

fn plain(n: u64) u64 {
    let m: u64 = own n
    return m
}

fn fresh() Res {
    let g: Res = own Res{}
    return g
}

fn renewed() Res {
    var g = Res{}
    let h: Res = own g
    g = Res{}
    let k: Res = own g
    return g
}

fn after_error(first: bool) Res {
    let g = Res{}
    if first {
        let h: Res = own g
        let x: u64 = missing
    }
    return g
}

fn aborted(first: bool) u64 {
    let g = Res{}
    if first {
        let h: Res = own g
        return h.peek()
    }
    return STEP
}

fn after_abort() Res {
    let g = Res{}
    let h: Res = own g
    return g
}

fn main(io: std::Io) !std::IoError {
    try stdout::print(
        "${twice().peek()} ${branch(true, false).peek()} ${joined(true).peek()} ${either(true).peek()} ${unmarked().peek()} ${unmarked_used().peek()} ${returned().peek()} ${plain(1)} ${fresh().peek()} ${renewed().peek()} ${after_error(true).peek()} ${aborted(true)} ${after_abort().peek()}\\n",
        io,
    )
}
"""

VIEWS_HEAD = LOCALS_HEAD + """struct Res implements std::Cleanup {}

fn (_: mut Res)->cleanup() {}

fn (_: Res).peek() u64 {
    return 1
}

"""

VIEWS = VIEWS_HEAD + """fn pick(n: u64, a: Res, b: Res) Res in a {
    return a
}

fn second(n: u64, a: Res, b: Res) Res in b {
    let v: Res = b
    return v
}

fn chain(n: u64, a: Res) Res in a {
    let v: Res = a
    let w: Res = v
    return w
}

fn either(first: bool, a: Res) Res in a {
    let v: Res = a
    if first {
        return v
    }
    return a
}

fn look(n: u64, a: Res) u64 {
    let v: Res = a
    let w: Res = v
    return n +% STEP
}

fn named() Res {
    let g = Res{}
    let v: Res = g
    let w: Res = v
    return g
}

fn renamed(first: bool) Res {
    var g = Res{}
    let v: Res = g
    if first {
        let w: Res = v
    }
    g = Res{}
    return g
}

fn sibling(first: bool) Res {
    var g = Res{}
    let v: Res = g
    if first {
        g = Res{}
    } else {
        let w: Res = v
    }
    return g
}

fn main(io: std::Io) !std::IoError {
    let r = Res{}
    try stdout::print(
        "${pick(1, r, r).peek()} ${second(1, r, r).peek()} ${chain(1, r).peek()} ${either(true, r).peek()} ${look(1, r)} ${named().peek()} ${renamed(true).peek()} ${sibling(false).peek()}\\n",
        io,
    )
}
"""

VIEWS_REJECTED = VIEWS_HEAD + """fn other(n: u64, a: Res, b: Res) Res in b {
    let v: Res = a
    return v
}

fn wrong(n: u64, a: Res, b: Res) Res in a {
    return b
}

fn owned(n: u64, a: Res) Res in a {
    let g = Res{}
    return g
}

fn fresh(n: u64, a: Res) Res in a {
    return Res{}
}

fn through(n: u64, a: Res) Res in a {
    let g = Res{}
    let v: Res = g
    return v
}

fn escape() Res {
    let g = Res{}
    let v: Res = g
    return v
}

fn chained() Res {
    let g = Res{}
    let v: Res = g
    let w: Res = v
    return w
}

fn borrowed(n: u64, a: Res) Res {
    let v: Res = a
    return v
}

fn stored() Res {
    let g = Res{}
    let v: Res = g
    var h = Res{}
    h = v
    return h
}

fn stored_own() Res {
    let g = Res{}
    let v: Res = g
    var h = Res{}
    h = own v
    return h
}

fn given() u64 {
    let g = Res{}
    let v: Res = g
    let h: Res = own v
    return STEP
}

fn kept() u64 {
    let g = Res{}
    let v: Res = g
    var w: Res = v
    return STEP
}

fn branch(first: bool) Res {
    let g = Res{}
    let v: Res = g
    if first {
        return v
    }
    return g
}

fn main(io: std::Io) !std::IoError {
    let r = Res{}
    try stdout::print(
        "${other(1, r, r).peek()} ${wrong(1, r, r).peek()} ${owned(1, r).peek()} ${fresh(1, r).peek()} ${through(1, r).peek()} ${escape().peek()} ${chained().peek()} ${borrowed(1, r).peek()} ${stored().peek()} ${stored_own().peek()} ${given()} ${kept()} ${branch(true).peek()}\\n",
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


# Operators declared on a record of the file, used by bodies: `+` and `-`
# between records, `*` and `/` scaling by a number on the right, `k * v`
# and a literal on either side of `*`, unary `-`, an operator whose result
# is a number, and compound assignments through them.
OPERATORS = """import std
import std::stdout

struct Meters {
    value: u64,
}

fn (_: Meters) + (b: Meters) Meters {
    return b
}

fn (a: Meters) - (b: Meters) Meters {
    return a + b
}

fn (v: Meters) * (_: u64) Meters {
    return v
}

fn (v: Meters) / (_: u64) Meters {
    return v
}

fn (_: Meters) / (_: Meters) u64 {
    return 1
}

fn -(v: Meters) Meters {
    return v
}

fn sum(k: u64, a: Meters, b: Meters) Meters {
    return a + b - a * k
}

fn scaled(k: u64, a: Meters) Meters {
    return 2 * a * k / 3
}

fn turned(k: u64, a: Meters) Meters {
    return k * (-a)
}

fn ratio(k: u64, a: Meters, b: Meters) u64 {
    let n: u64 = a / b
    return n + k
}

fn compound(k: u64, a: Meters, b: Meters) Meters {
    var t: Meters = a
    t += b
    t -= a
    t *= k
    t /= 2
    return t
}

fn main(io: std::Io) !std::IoError {
    let a = Meters{ value: 3 }
    let b = Meters{ value: 4 }
    try stdout::print(
        "${sum(1, a, b).value} ${scaled(2, a).value} ${turned(1, a).value} ${ratio(1, a, b)} ${compound(2, a, b).value}\\n",
        io,
    )
}
"""

# Each body has one error of using a declared operator: an operator applied
# to its own parameters (swapped, unary and as `k * v`), a compound
# assignment whose result is another type, division with the number on the
# left (a literal and a name), and a number of another type than the one
# that scales (in an expression and in a compound assignment).
OPERATORS_REJECTED = """import std
import std::stdout

struct Span {
    ticks: u64,
}

fn (a: Span) - (b: Span) Span {
    return (b) - a
}

fn -(a: Span) Span {
    return -a
}

fn (a: Span) * (n: u64) Span {
    return n * a
}

fn (_: Span) / (_: Span) u64 {
    return 1
}

fn (a: Span) / (_: u64) Span {
    return a
}

fn stored(k: u64, a: Span, b: Span) Span {
    var total: Span = a
    total /= b
    return total * k
}

fn literal_left(k: u64, a: Span) Span {
    return 2 / a * k
}

fn named_left(k: u64, a: Span) Span {
    return k / a
}

fn unconverted(k: u32, a: Span) Span {
    return a * k
}

fn compound(k: u32, a: Span) Span {
    var t: Span = a
    t *= k
    return t
}

fn main(io: std::Io) !std::IoError {
    let a = Span{ ticks: 8 }
    try stdout::print("${stored(1, a, a).ticks} ${literal_left(1, a).ticks} ${named_left(1, a).ticks}\\n", io)
    try stdout::print("${unconverted(1, a).ticks} ${compound(1, a).ticks}\\n", io)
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
POINTERS_REJECTED = """import std
import std::ptr
import std::stdout

const STEP: u64 = 7

fn twice(x: u64) u64 {
    return x +% x
}

fn star(a: u64) u64 {
    return *a
}

fn after(a: u64) u64 {
    return a.*
}

fn star_unknown() u64 {
    return *missing
}

fn star_paren(a: u64) u64 {
    let b: u64 = (*a) +% STEP
    return b
}

fn star_call(a: u64) u64 {
    return *twice(a)
}

fn after_sum(a: u64) u64 {
    return (a +% 1).*
}

fn star_cond(b: bool) bool {
    return !*b
}

fn write_star() u64 {
    var x: u64 = 1
    *x = 2
    return x
}

fn write_after() u64 {
    var x: u64 = 1
    x.* +%= STEP
    return x
}

fn write_let() u64 {
    let x: u64 = 1
    x.* = 2
    return x
}

fn write_param(a: u64) u64 {
    *a = 2
    return a
}

fn write_unknown() u64 {
    *nowhere = 2
    return STEP
}

fn read_value(a: u64) u64 {
    return ptr::read(a)
}

fn read_two(a: u64) u64 {
    return ptr::read(a, twice(a))
}

fn read_none() u64 {
    return ptr::read()
}

fn add_value(a: u64, b: bool) u64 {
    let p: u64 = ptr::add(a, b)
    return p
}

fn add_unknown(a: u64) u64 {
    return ptr::add(missing, a +% 1)
}

fn item(a: u64) u64 {
    return ptr::item(a, a)
}

fn free(a: u64) {
    ptr::free(a)
}

fn write_value(a: u64) {
    ptr::write(a, twice(a))
}

fn write_count(a: u64) {
    ptr::write(a)
}

fn write_as_value(a: u64) u64 {
    return ptr::write(a, a)
}

fn of_param(a: u64) u64 {
    let p: u64 = ptr::of(a)
    return p
}

fn of_value(a: u64) u64 {
    let p: u64 = ptr::of(a +% 1)
    return p
}

fn of_call(a: u64) u64 {
    let p: u64 = ptr::of(twice(a))
    return p
}

fn read_string(a: u64) u64 {
    let s: u64 = ptr::read_string(a)
    return s
}

fn read_bytes(a: u64) u64 {
    let s: u64 = ptr::read_bytes(a, a)
    return s
}

fn cast(a: u64) u64 {
    let s: u64 = ptr::cast(a)
    return s
}

fn copy_value(a: u64) {
    ptr::copy(a, twice(a))
}

fn copy_three(a: u64) {
    ptr::copy(a, a, a)
}

fn copy_one(a: u64) {
    ptr::copy(a)
}

fn copy_null(a: u64) {
    ptr::copy(a, null)
}

fn read_line(a: u64) {
    ptr::read(a)
}

fn star_const() u64 {
    return *STEP
}

fn write_paren() u64 {
    var x: u64 = 1
    (*x) = 2
    return x
}

fn write_split() u64 {
    var x: u64 = 1
    x.* = twice(
        x
        +% STEP
        +% STEP
        +% STEP
        +% STEP
        +% STEP
        +% STEP
        +% STEP
        +% STEP
        +% STEP
        +% STEP
        +% STEP
        +% STEP,
    )
    return x
}

fn write_const() u64 {
    *STEP = 2
    return STEP
}

fn add_literal(a: u64) u64 {
    return ptr::add(a, 1)
}

fn add_count(a: u64) u64 {
    return ptr::add(a)
}

fn bytes_literal(a: u64) u64 {
    let s: u64 = ptr::read_bytes(a, 2)
    return s
}

fn bytes_unknown(a: u64) u64 {
    let s: u64 = ptr::read_bytes(a, missing)
    return s
}

fn nowhere_call() u64 {
    return ptr::nowhere()
}

fn resize(a: u64) {
    ptr::resize(a, a)
}

fn sub(a: u64) u64 {
    return ptr::sub(a, a)
}

fn move_items(a: u64) {
    ptr::move_items(a, a, a)
}

fn drops(a: u64) {
    ptr::drops(a)
}

fn try_fill(a: u64) {
    ptr::try_fill_bytes(a, a, a)
}

fn move_out(a: u64) u64 {
    return ptr::move_out(a)
}

fn move_in(a: u64) {
    ptr::move_in(a, a)
}

fn of_bool() bool {
    let p: bool = ptr::of(true)
    return p
}

fn of_const() u64 {
    let p: u64 = ptr::of(STEP)
    return p
}

fn of_compare(a: u64) bool {
    let p: bool = ptr::of(a == 1)
    return p
}

fn of_convert(a: u64) u32 {
    let p: u32 = ptr::of(u32(a))
    return p
}

fn of_taken(a: u64) u64 {
    let held: u64 = a
    let p: u64 = ptr::of(held +% 1)
    return p
}

fn of_line(a: u64) {
    ptr::of(a)
}

fn cast_count() u64 {
    let s: u64 = ptr::cast()
    return s
}

fn copy_null_first(a: u64) {
    ptr::copy(null, a)
}

fn copy_as_value(a: u64) u64 {
    return ptr::copy(a, a)
}

fn copy_four(a: u64) {
    ptr::copy(a, a, a, a)
}

fn write_three(a: u64) u64 {
    return ptr::write(a, a, a)
}

fn string_unknown() u64 {
    let s: u64 = ptr::read_string(missing)
    return s
}

fn read_star(a: u64) u64 {
    return ptr::read(*a)
}

fn main(io: std::Io) !std::IoError {
    write_value(1)
    write_count(1)
    free(1)
    copy_value(1)
    copy_three(1)
    copy_one(1)
    copy_null(1)
    read_line(1)
    resize(1)
    move_items(1)
    drops(1)
    try_fill(1)
    move_in(1)
    of_line(1)
    copy_null_first(1)
    copy_four(1)
    try stdout::print(
        "${star(1)} ${after(1)} ${star_unknown()} ${star_paren(1)} ${star_call(1)} ${after_sum(1)} ${star_cond(true)} ${write_star()} ${write_after()} ${write_let()} ${write_param(1)} ${write_unknown()} ${read_value(1)} ${read_two(1)} ${read_none()} ${add_value(1, true)} ${add_unknown(1)} ${item(1)} ${write_as_value(1)} ${of_param(1)} ${of_value(1)} ${of_call(1)} ${read_string(1)} ${read_bytes(1)} ${cast(1)} ${star_const()} ${write_paren()} ${write_split()} ${write_const()} ${add_literal(1)} ${add_count(1)} ${bytes_literal(1)} ${bytes_unknown(1)} ${nowhere_call()} ${sub(1)} ${move_out(1)} ${of_bool()} ${of_const()} ${of_compare(1)} ${of_convert(1)} ${of_taken(1)} ${cast_count()} ${copy_as_value(1)} ${write_three(1)} ${string_unknown()} ${read_star(1)}\\n",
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
    # Owned records moved between locals, branches and returns; the rejected
    # package has one move or `own` error per body, and the accepted one a
    # body that leaves the slice after a move, then one that must not see it.
    for dirname, text in (('moves', MOVES), ('moves-reject', MOVES_REJECTED)):
        parent = args.scratch / dirname
        parent.mkdir(parents=True, exist_ok=True)
        (parent / 'moves.kova').write_text(text, encoding='utf-8')
    for dirname, text in (('operators', OPERATORS), ('operators-reject', OPERATORS_REJECTED)):
        parent = args.scratch / dirname
        parent.mkdir(parents=True, exist_ok=True)
        (parent / 'operators.kova').write_text(text, encoding='utf-8')
    # Views of owned locals and read-only parameters, and functions whose
    # result is a view into a parameter; the rejected package has one escaping
    # or moved view per body.
    for dirname, text in (('views', VIEWS), ('views-reject', VIEWS_REJECTED)):
        parent = args.scratch / dirname
        parent.mkdir(parents=True, exist_ok=True)
        (parent / 'views.kova').write_text(text, encoding='utf-8')
    # Each body has one error of a dereference or of a function of `std::ptr`
    # given values that are no raw pointers; a function that returns a value
    # is called by `main`, so each is reached.
    parent = args.scratch / 'pointers-reject'
    parent.mkdir(parents=True, exist_ok=True)
    (parent / 'pointers.kova').write_text(POINTERS_REJECTED, encoding='utf-8')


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

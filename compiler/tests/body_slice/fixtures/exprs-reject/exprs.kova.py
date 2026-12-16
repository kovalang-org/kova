"""Constants and bodies with one error of working a value out each, with spines `depth` operators deep."""

# `@TALL@` and `@SPINE@` are the deep spines.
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


def source(depth):
    # The constant spine is half the depth, as in the accepted package.
    tall = ''.join('    + STEP_BYTE\n' for _ in range(max(depth // 2, 1)))
    over = ''.join('        + STEP_BYTE\n' for _ in range(depth))
    return EXPRS_REJECTED.replace('@TALL@', tall).replace('@SPINE@', over)

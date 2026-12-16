"""Constants and bodies whose values are worked out, with spines `depth` operators deep."""

# `@SPINE@` and `@DEEP@` are the deep spines.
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

OPS = ('+ STEP', '- STEP', '+ (b * 2)', '- (b * 2)', '+ (STEP << 2)', '- (STEP << 2)')


def source(depth):
    # The existing compiler works a constant out recursively on the native
    # stack, which a 32,768-operator constant overflows (in a build, and in a
    # check that reports its last step), so the constant spine is half the
    # depth; the body's spine is checked on worklists in both compilers.
    spine = ''.join(f'        {OPS[i % 6]}\n' for i in range(depth))
    deep = ''.join(f'    {"+" if i % 2 == 0 else "-"} STEP\n' for i in range(max(depth // 2, 1)))
    return EXPRS.replace('@SPINE@', spine).replace('@DEEP@', deep)

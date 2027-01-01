---
id: simd-vectors
title: SIMD Vectors
section: language
summary: Fixed-width SIMD lanes and masks, wrapping and saturating arithmetic, widening, loads and stores, and reductions
aliases: [simd, vector, lane, mask, load, store, saturating, widening, reduction, packed arithmetic, popcnt, CPU instructions]
---

# SIMD Vectors

- [Lanes and Arithmetic](#lanes-and-arithmetic): Compute on a fixed number of lanes with `std::simd`.
- [Widening](#widening): Convert narrow integer lanes to lanes twice as wide.
- [Masks](#masks): Use comparisons and masks to select lanes.
- [Loads and Stores](#loads-and-stores): Load and store lanes through slices.
- [Reductions](#reductions): Reduce lanes to a single value.
- [Speeding Up a Loop](#speeding-up-a-loop): Rewrite a hot scalar loop with vectors.
- [CPU Instructions](#cpu-instructions): Check once before a loop.

## Lanes and Arithmetic

A type names the lane type and count, as in `u8x16` or `f32x8`. Vectors come in 128- and 256-bit widths. Use `T.filled(x)` to broadcast a scalar; for example, `v * f32x8.filled(2.0)`, not `v * 2.0`.

Float arithmetic works lane by lane. Integer vectors reject plain `+`, `-` and `*`: use `+%`, `-%` or `*%` for wrapping, or `simd::saturating_add` and `simd::saturating_sub` for saturation. Import `std::simd` for lane-by-lane functions such as `sqrt`, `abs`, `min`, `max` and `fma`. Write a concrete vector type in your own functions. Constraints such as `std::Vector` in these signatures are reserved for `std` (`std-constraint`).

## Widening

`u16x16(x)` of a `u8x16` gives each lane its value in a lane twice as wide, so arithmetic that would wrap in bytes has room. A 128-bit vector of 8-, 16- or 32-bit integers converts to the 256-bit vector with as many lanes, if every value fits: `u8x16` to `u16x16` or `i16x16`, `i8x16` to `i16x16`, and the same from 16 to 32 and from 32 to 64 bits. There is no other conversion between vectors. Widening can’t fail, so vectors have no `.checked` or `.wrap` conversion. To narrow, or to go to or from floats, store the lanes in an array and convert each one.

```kova
import std::testing

// Each byte of `a` and `b` mixed, `weight` parts of 256 from `b`.
fn mixed(a: u8x16, b: u8x16, weight: u16) u16x16 {
    let from_a = u16x16(a) *% u16x16.filled(256 - weight)
    let from_b = u16x16(b) *% u16x16.filled(weight)
    return (from_a +% from_b) >> u16x16.filled(8)
}

test "a quarter of the way from 100 to 200" {
    let quarter: u16x16 = mixed(u8x16.filled(100), u8x16.filled(200), 64)
    testing::expect(quarter.min() == 125)
    testing::expect(quarter.max() == 125)
}
```

## Masks

A comparison yields one boolean per lane, not a `bool`: `f32x8` and `u32x8` both compare to `mask32x8`. Test a mask with `.any()` or `.all()`. Combine masks with `&`, `|` and `~`; `.select(a, b)` chooses from `a` where the mask is true and from `b` elsewhere. `.count()` counts true lanes; `.first()` returns the first true index or null.

`m.to_bits()` puts lane `i` in bit `i`, one for true. The result is a `u32` for 32 lanes, a `u16` for 16 lanes and a `u8` otherwise, with unused bits zero. To visit just the true lanes in order, start with `var hits = m.to_bits()`. While `hits != 0`, `math::trailing_zeros(hits)` gives the next index and `hits &= hits -% 1` clears that bit.

## Loads and Stores

`T.load(xs)` and `v.store(mut xs)` need a slice of exactly one vector's lane count. At the tail, `T.load_padded(xs, fill)` fills the missing lanes, `v.store_partial(mut xs)` writes just the lanes that fit, and `mask32x8.lanes_below(n)` selects the first `n` lanes. Load or store panics if the slice is longer than the vector, even for the tail forms.

## Reductions

`v.min()` and `v.max()` return a lane. Float `v.sum()` combines lanes in a tree by halving. Integer `v.sum()` returns `u64` for unsigned lanes or `i64` for signed lanes, and panics if the sum does not fit the result type.

```kova
import std::simd
import std::testing

test "saturate, then count or sum lanes" {
    let lanes: u8x16 = u8x16.load_padded([250, 7], 0)
    let raised: u8x16 = simd::saturating_add(lanes, u8x16.filled(10))
    let hits: mask8x16 = raised > u8x16.filled(100)
    testing::expect(hits.count() == 1)
    testing::expect(hits.first() == 0)
    testing::expect(raised.sum() == 412)
}
```

## Speeding Up a Loop

The release compiler doesn’t automatically vectorize scalar loops. For a hot loop, measure an explicit vector version against the scalar one.

Keep one running sum per lane, step through whole vectors with `chunks`, and load the tail padded with a value that adds nothing. Lanes add up in a different order from the scalar loop, so the last bits of a float result can differ.

```kova
import std::testing

fn scalar(xs: []f64) f64 {
    var sum: f64 = 0.0
    for i, x in xs {
        sum += x / f64(i + 1)
    }
    return sum
}

fn vector(xs: []f64) f64 {
    let step = f64x2.filled(2.0)
    var divisor = f64x2.load([1.0, 2.0])
    var sum = f64x2.filled(0.0)
    let whole: usize = xs.len() - xs.len() % 2
    for part in xs[0..<whole].chunks(2) {
        sum += f64x2.load(part) / divisor
        divisor += step
    }
    sum += f64x2.load_padded(xs[whole..], 0.0) / divisor
    return sum.sum()
}

test "a vector loop with a tail" {
    let xs: [5]f64 = [1.0, 4.0, 9.0, 16.0, 25.0]
    testing::expect(scalar(xs) == 15.0)
    testing::expect(vector(xs) == 15.0)
}
```

## CPU Instructions

`math::count_ones` counts the set bits of an integer on every target. To use the x86-64 POPCNT instruction, check once before the loop and put the loop in a marked function:

```kova
import std::cpu::x86_64
import std::math

pub fn count(words: []u64) usize {
    if x86_64::has_popcnt() {
        return fast(words)
    }
    var total: usize = 0
    for word in words {
        total += math::count_ones(word)
    }
    return total
}

#cpu(x86_64::popcnt)
fn fast(words: []u64) usize {
    var total: usize = 0
    for word in words {
        total += math::count_ones(word)
    }
    return total
}
```

Only the positive arm of that direct test, or a function with the same mark, may call `fast`. A saved boolean, a combined condition and a test in the caller of `count` don't count. Pass, export or spawn `count`, not `fast`. An anonymous function needs its own test.

For carryless multiplication, use `if x86_64::has_pclmul()` and mark the helper `#cpu(x86_64::pclmul)`. Only a marked function may use the instructions themselves, even inside the test. To require both features, nest the two tests and list both names in one mark.

`x86_64::clmul_lh(a, b)` multiplies the low lane of `a` by the high lane of `b`, both `u64x2`. The other choices are `clmul_ll`, `clmul_hl` and `clmul_hh`. Each set bit of the first lane contributes a shifted copy of the second, combined by XOR instead of addition: 3 times 3 gives 5. The result is a `u64x2`, low half first.

On arm64, call a `#cpu(arm64::pmull)` helper under `if arm64::has_pmull()`. Use `arm64::clmul_ll(a, b)` for the two low lanes or `arm64::clmul_hh(a, b)` for the two high lanes. Both give the same bits as their x86-64 counterparts.

For a byte shuffle, call a helper marked `#cpu(x86_64::ssse3)` under `if x86_64::has_ssse3()`. In `x86_64::shuffle_bytes(data, indices)` both arguments and the result are `u8x16`. Each index selects a byte by its low four bits unless bit 7 is set, which gives zero. For example, indices 0, 16, 127 and 128 give bytes 0, 0, 15 and a zero respectively.

AES round instructions use `u8x16` in column order. Test `x86_64::has_aes()` before calling a `#cpu(x86_64::aes)` helper. `x86_64::aesenc(state, key)` mixes columns before adding the round key. `aesenclast` skips mixing. `aesdec` and `aesdeclast` are the inverse rounds; `aesdec` needs the inverse-mixed key. On arm64, test `arm64::has_aes()` and mark the helper `#cpu(arm64::aes)`. `arm64::aese(state, key)` and `arm64::aesd(state, key)` add the key first, without mixing. Use `arm64::aesmc(state)` or `arm64::aesimc(state)` for mixing or its inverse. These are individual instructions, not a replacement for authenticated encryption.

SHA-256 steps take `u32x4`, with the first word in lane zero. On x86-64, test `x86_64::has_sha()` and mark the helper `#cpu(x86_64::sha)`. `x86_64::sha256rnds2(hgdc, feba, wk)` takes the state words in the order shown and the first two words of `wk` (message plus round constant). It returns the new FEBA; the old FEBA becomes HGDC. On arm64, test `arm64::has_sha2()` and use `#cpu(arm64::sha2)`. For four rounds, compute `arm64::sha256h(abcd, efgh, wk)` and `arm64::sha256h2(efgh, abcd, wk)` from the same original state. They return the new ABCD and EFGH.

For four successive groups of schedule words `a`, `b`, `c`, `d`, the next group is `arm64::sha256su1(arm64::sha256su0(a, b), c, d)`. On x86-64, start with `x86_64::sha256msg1(a, b)`, add the four words starting at lane one of `c` (wrapping addition, ending with lane zero of `d`), then use `x86_64::sha256msg2(sum, d)`.

For a whole checksum use `checksum::crc32` or `checksum::crc32c`. To update a raw `u32` register, mark a helper `#cpu(arm64::crc32)` and call it under `if arm64::has_crc32()`. `arm64::crc32_u8` and `arm64::crc32_u64` use IEEE; `arm64::crc32c_u8` and `arm64::crc32c_u64` use Castagnoli. On x86-64, `if x86_64::has_sse42()` permits a helper marked `#cpu(x86_64::sse42)` with `x86_64::crc32c_u8` and `x86_64::crc32c_u64` for Castagnoli only. Each instruction takes the register first, consumes the low byte first and returns the new register without complementing it. Keep different processors in separate branches and helpers.

Each query returns false on other processors and on the web. Run `KOVA_CPU_BASELINE=1 kova test` to exercise the fallback even on a capable machine. The same setting works when starting a built program, or a program that loads a Kova library. Only the value `1` counts. It is read at the first test and can only turn optional features off. For arm64 builds on macOS and iOS, CRC32, PMULL, AES and SHA2 are guaranteed, so their tests always return true there, even with the setting. They return false for x86-64 builds on macOS.

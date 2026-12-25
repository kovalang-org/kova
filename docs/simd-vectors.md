---
id: simd-vectors
title: SIMD Vectors
section: language
summary: Fixed-width SIMD lanes and masks, wrapping and saturating arithmetic, loads and stores, and reductions
aliases: [simd, vector, lane, mask, load, store, saturating, reduction, packed arithmetic]
---

# SIMD Vectors

- [Lanes and Arithmetic](#lanes-and-arithmetic): Compute on a fixed number of lanes with `std::simd`.
- [Masks](#masks): Use comparisons and masks to select lanes.
- [Loads and Stores](#loads-and-stores): Load and store lanes through slices.
- [Reductions](#reductions): Reduce lanes to a single value.

## Lanes and Arithmetic

A type names the lane type and count, as in `u8x16` or `f32x8`. Vectors come in 128- and 256-bit widths. Use `T.filled(x)` to broadcast a scalar; for example, `v * f32x8.filled(2.0)`, not `v * 2.0`.

Float arithmetic works lane by lane. Integer vectors reject plain `+`, `-` and `*`: use `+%`, `-%` or `*%` for wrapping, or `simd::saturating_add` and `simd::saturating_sub` for saturation. Import `std::simd` for lane-by-lane functions such as `sqrt`, `abs`, `min`, `max` and `fma`. Scalar transcendental functions such as `math::sin` have no SIMD counterpart.

## Masks

A comparison yields one boolean per lane, not a `bool`: `f32x8` and `u32x8` both compare to `mask32x8`. Test a mask with `.any()` or `.all()`. Combine masks with `&`, `|` and `~`; `.select(a, b)` chooses from `a` where the mask is true and from `b` elsewhere. `.count()` counts true lanes; `.first()` returns the first true index or null.

`m.to_bits()` puts lane `i` in bit `i`, one for true. The result is a `u32` for 32 lanes, a `u16` for 16 lanes and a `u8` otherwise, with unused bits zero. To visit just the true lanes in order, start with `var hits = m.to_bits()`. While `hits != 0`, `math::trailing_zeros(hits)` gives the next index and `hits &= hits -% 1` clears that bit.

## Loads and Stores

`T.load(xs)` and `v.store(mut xs)` need a slice of exactly one vector's lane count. At the tail, `T.load_padded(xs, fill)` fills the missing lanes, `v.store_partial(mut xs)` writes just the lanes that fit, and `mask32x8.lanes_below(n)` selects the first `n` lanes. Load or store panics if the slice is longer than the vector, even for the tail forms.

## Reductions

`v.min()` and `v.max()` return a lane. Float `v.sum()` combines lanes in a tree by halving. Integer `v.sum()` returns `u64` for unsigned lanes or `i64` for signed lanes, so the sum need not fit in a lane.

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

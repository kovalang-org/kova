---
id: types
title: Types
section: language
summary: Integer and float types, overflow and wrapping, conversions, structs and defaults, enums, type aliases, arrays and slices
aliases: [numbers, integers, floats, bool, overflow, wrapping, cast, conversion, struct, fields, defaults, tuple, enum, union, tagged-union, variant, alias, array, slice]
section_aliases:
  numbers: ["types#integers"]
---

# Types

- [Numbers](#numbers): Pick an integer or float width; ordinary integer overflow panics.
- [Scalar Math](#scalar-math): Use numeric methods for wraparound and scalar math.
- [Geometry Vectors](#geometry-vectors): Work with points, directions and colors using named components.
- [Conversions](#conversions): Write conversions explicitly; check whether one can fail.
- [Structs](#structs): Declare records with `struct`, then construct them with named fields.
- [Tuples](#tuples): None; several results are a struct.
- [Enums](#enums): Declare cases and their payloads with `enum`.
- [Type Aliases](#type-aliases): Give an existing type another spelling with `type`.
- [Arrays and Slices](#arrays-and-slices): `[N]T` is a fixed array, `[]T` a borrowed slice, `List<T>` a growable owner.

Built-in types need no import: the numbers, `bool`, `String`, `[N]T`, `[]T`, `?T`, `List<T>`, `Map<K, V>`, `Set<T>`, [SIMD vectors and masks](simd-vectors.md), and the raw pointers `Ptr<T>` and `AnyPtr` (`kova doc c-abi`). Copy or move: `kova doc ownership#plain-data`. Optionals and `T!E`: `kova doc errors`.

## Numbers

- Signed integers `i8` `i16` `i32` `i64` `i128` `i256` `isize`; unsigned `u8` `u16` `u32` `u64` `u128` `u256` `usize`; floats `f32` `f64`. Lengths and indices are `usize`; `usize` and `isize` are pointer-width: 64 bits, or 32 for `browser-wasm`.
- The 128- and 256-bit integers work like `i64` and `u64`, including [bitwise operators](syntax.md#operators), [patterns](control-flow.md#match), ranges, [formatting](strings.md#interpolation) and [parsing](#conversions). All integers work in [generic code](generics.md#constraints) over `std::Integer` and are [hashable](generics.md#hash), so they can be `Map` keys and `Set` items.
- No implicit conversion, not even `u8` to `u64`: mixing them is `type-mismatch`, fixed with `u64(a)`.
- With [runtime checks](cli.md#release-settings), integer `+` `-` `*` and unary `-` panic on overflow; `/` and `%` on a zero divisor (and `T.MIN / -1`); `<<` `>>` on a negative shift count or one at least the bit width.
- Integer arithmetic that provably overflows is rejected at the failing step, even inside a function: `u64.MAX + 1`, `-i8.MIN`, and `LIMIT + 100` with `const LIMIT: u8 = 200` do not compile. A later step that would bring the result back into range does not make the overflow valid.
- Bits shifted out are dropped; `>>` on a signed integer keeps the sign. `/` truncates toward zero and `%` takes the sign of the left side. The shift count has the type of the value shifted: `h << u64(n)`.
- Unary `-` needs a signed or float type (`unsigned-negation`).
- `+%` `-%` `*%` (and `+%=` `-%=` `*%=`) wrap instead of panicking; integers only.
- `math::checked_add`, `checked_sub`, `checked_mul`, `checked_div` return `?T`, null where the operator would panic.
- `math::ipow(base, exponent)` raises an integer to a nonnegative power of the same type. A zero exponent gives 1, even for zero. Overflow or a negative exponent panics; `math::checked_ipow` returns null instead. `math::isqrt(x)` rounds the square root down and panics for a negative input.
- `math::mul_div(a, b, d)` divides the exact product by `d`, rounding toward zero. `math::mul_div_ceil` rounds toward positive infinity: for `-7 * 3 / 5` both give `-4`, but for `7 * 3 / 5` they give `4` and `5`. Both panic if `d` is zero or the rounded result doesn't fit. `math::checked_mul_div` is like `mul_div` but returns null instead of panicking.
- `math::add_mod(a, b, m)`, `sub_mod`, `mul_mod` and `pow_mod` take the remainder after the exact sum, difference, product or power, even when that intermediate result wouldn't fit. As with `%`, the modulus `m` can have either sign but not be zero, and the result takes the sign of the dividend. For unsigned subtraction the result is nonnegative: `math::sub_mod(u8(1), 3, 5)` gives `3`. `pow_mod` panics for a negative exponent; exponent zero gives `1 % m`.
- `math::inv_mod(a, m)` returns the least nonnegative multiplicative inverse modulo the magnitude of `m`, or null for zero `m` or a common factor greater than 1. For `1` or `-1` it returns zero.
- Integer arithmetic isn't constant-time. Don't compute on private keys or other secrets with it where an attacker can measure time; use `std::crypto`.
- `math::widening_mul(a, b)` returns all 128 bits of the product of two `u64`s as a `math::Product`. Its `low` field is `a *% b`; `high` is the upper 64 bits.
- `math::leading_zeros(x)`, `math::trailing_zeros(x)` and `math::count_ones(x)` return a `usize`. They count bits within the integer's width, including the sign bit: `math::count_ones(i8(-1))` is `8`. For zero both zero counts give the width and `count_ones` gives `0`.
- `math::rotate_left(x, n)` and `math::rotate_right(x, n)` rotate an integer's bits; `n` has `x`'s type and is taken modulo the width, so `0` and the width give `x` back and nothing panics. For a `u64`, `(x << n) | (x >> (64 - n))` panics at `n == 0`.
- Floats are IEEE with no checks: dividing by zero gives an infinity or NaN. Float `%` is C's `fmod`. Multiplying by `1.0` may leave a signalling NaN unchanged, so don't rely on it to quiet one.
- Test NaN with `math::is_nan(x)`; `x != x` and `x == f64.NAN` are `nan-test`.
- Constants: integers have `T.MIN` and `T.MAX`; `f32` and `f64` have `MAX`, `EPSILON`, `INF` and `NAN`. Negative infinity is `-f64.INF`; there is no `f64.MIN`. Constant arithmetic that isn't finite, as `1.0 / 0.0`, is `not-finite`.
- Floats have no `std::Hash`, so they can't be `Map` keys or `Set` items.
- For integers sent to other programs, see [JSON](json-and-serde.md#structs), [C](c-abi.md#c-types-and-handles) and [JavaScript](javascript.md#what-crosses).

```kova
import std::math
import std::testing

fn fnv1a(bytes: []u8) u64 {
    var h: u64 = 0xcbf29ce484222325
    for b in bytes {
        h ^= u64(b)
        h *%= 0x100000001b3
    }
    return h
}

test "wrapping and checked arithmetic" {
    testing::expect(fnv1a("a") == 0xaf63dc4c8601ec8c)
    testing::expect(math::checked_mul(u64.MAX, 2) == null)
}

test "price a million tokens at $2.50 each" {
    // Both token amounts and dollar prices have 18 decimal places.
    let scale: u128 = math::ipow(u128(10), 18)
    let amount: u128 = 1_000_000 * scale
    let price: u128 = 5 * scale / 2
    testing::expect(math::checked_mul(amount, price) == null)
    testing::expect(math::mul_div(amount, price, scale) == 2_500_000 * scale)
}
```

## Scalar Math

Import `std::math` for scalar math: `sqrt`, `floor`, `ceil`, `trunc` and `fma` take either float type. `round` breaks ties away from zero and `round_even` toward the even integer. Functions such as `sin`, `log` and `pow` take `f64`. Reductions over items belong to the slice (`kova doc types#arrays-and-slices`). For a square, prefer `x * x` to `math::pow(x, 2.0)`.

The transcendental functions use musl's math library and are not guaranteed correctly rounded. See the function's API entry for its accuracy bound, for example `kova doc math::pow`. Compare numerical results with a tolerance, not by assuming the last bit.

## Geometry Vectors

Import `std::math` for `Vector2<T>`, `Vector3<T>` and `Vector4<T>`. They are plain-data structs with fields `x`, `y`, `z` and `w` as applicable. Their fields have C struct layout in that order with the alignment of `T`; `Vector3<f32>` has no fourth lane. For packed arithmetic see `kova doc simd-vectors`.

```kova
import std::math

pub type Vec3 = math::Vector3<f64>

const UP: Vec3 = Vec3{ x: 0.0, y: 1.0, z: 0.0 }

pub fn height_after(origin: Vec3, velocity: Vec3, seconds: f64) f64 {
    let position: Vec3 = origin + velocity * seconds
    return position.dot(UP)
}
```

- Vectors of the same type add, subtract and multiply component by component. `v * k` and `k * v` scale each component by `k` of type `T`. Unary `-` needs signed components; division by a vector or scalar needs floats.
- Equality compares the components. A vector with a NaN does not equal itself. Integer vectors can be `Map` keys; floats and float vectors cannot.
- Use `Vec3.filled(0.0)` for a zero vector, `v.length_squared()` to skip the square root, and `v.normalized()` for a unit direction. Normalizing a zero float vector gives NaN in every component. For a different component type, write a literal and convert each field explicitly.
- The cross product is three-dimensional. Reflection and refraction work on two- and three-dimensional float vectors with a unit surface normal. Refraction takes a unit incident direction and returns null on total internal reflection.

## Conversions

Conversions are called on the target type. A number has no methods: write `f64.to_bits(x)`, not `x.to_bits()` (`no-function`).

| Form | Gives | Out of range |
|---|---|---|
| `T(x)` | `T`, number to number; a float to an integer drops the fraction | panics |
| `T.checked(x)` | `?T`, on integer types and `f32` | `null` |
| `T.wrap(x)` | `T`, integer to integer, keeps the low bits | wraps |

- An out-of-range `u8(300)` is `literal-range`; `u8.checked(300)` gives `null` and `u8.wrap(300)` gives `44`.
- An integer converted to a float rounds once to the nearest value, ties to even. If it rounds to infinity, `f32(x)` panics and `f32.checked(x)` gives `null`. `f64(x)` never fails, so there is no `f64.checked`.
- `bool` to an integer: `u32(b)` is 1 or 0; to a float: `f64(u8(b))`. A number to `bool`: `n != 0`.
- `T.parse(s)` returns `?T` for every number type. Integer parsing accepts decimal digits with an optional leading `-`. For unsigned types, a leading `-` is accepted only for zero: `u64.parse("-0")` returns `0`, but `u64.parse("-1")` returns `null`. Spaces, `+`, `_`, prefixes and out-of-range values also give `null`. Unsigned types also have `T.parse_hex(s)` and `T.parse_octal(s)`, with no prefix.
- `f32.parse` and `f64.parse` need a digit on at least one side of a decimal point: `.5`, `-5.` and `5.e3` work, but `.` and `.e3` give `null`. In source code and JSON, write `0.5`, `-5.0` and `5.0e3`.
- Float parsers refuse a leading `+` to match integer parsers, which programs use for digits-only fields such as `Content-Length`. A `+` in an exponent is fine: `5.e+3` gives `5000`.
- Float bits: `f64.to_bits(x) u64` and `f64.from_bits(n)`; `f32` pairs with `u32`.
- Byte order: `T.from_little_endian(bytes)`, `T.from_big_endian(bytes)`, `T.to_little_endian(n)`, `T.to_big_endian(n)` for floats and fixed-width integers of 16 bits or more. A read takes exactly `T`'s size from a `[]u8` or `[N]u8` (a wrong length panics); a write gives `[N]u8`.

## Structs

- A literal gives every field (`missing-field`), in declaration order (`field-order`), as `name: value`. No shorthand `P{ x }` and no `..other` update (`struct-update`).
- A field default is a constant (`constant-value`): a number, `bool`, string, duration, array, `null` for an optional, a struct or enum variant literal with constant fields, as in `start: Point = Point{ x: 0, y: 0 },`, or an empty `List`, `Map` or `Set`, as in `entries: List<Entry> = List<Entry>.new(),`. An empty container allocates nothing, and each literal that takes the default gets one of its own. `[]` (`type-mismatch`) or `List<Entry>.from([])` (`constant-value`) there is fixed to `.new()`. A literal that leaves defaulted fields out ends with `..` (`missing-defaults`); `..` with nothing to fill is `redundant-defaults`.
- A field without `pub` is visible only in its module; a literal compiles only where every field is visible (`private-field`), so other modules call a function such as `T.new(...)`.
- `let p` is deeply immutable: `p.x = 1` needs `var p`.
- Functions are declared the way they are called: `fn T.new(...) T` (`T.new(...)`), `fn (p: T).f()` (`p.f()`), `fn (p: mut T)->f()` (`p->f()`), `fn (p: own T).f()` (`(own p).f()`). Write the type's name, not `Self` (`self-type`). Which functions must be declared on a type (`attach`): `kova doc modules#modules`.
- `==` and `!=` need `implements std::Equality`; the compiler writes `==` from the fields unless the type writes one. `std::Hash` requires `std::Equality` (`missing-interface`). `<` and the other comparisons need `implements std::Order` and a written `<`. Interfaces: `kova doc generics#interfaces`.

```kova
import std
import std::testing

struct Version implements std::Equality, std::Order {
    major: u32,
    minor: u32 = 0,
}

fn (a: Version) < (b: Version) bool {
    return a.major < b.major || (a.major == b.major && a.minor < b.minor)
}

test "versions compare" {
    let new = Version{ major: 2, .. }
    testing::expect(Version{ major: 1, minor: 9 } < new)
    testing::expect(new == Version{ major: 2, minor: 0 })
}
```

A message most literals build with no entries leaves its list out:

```kova
import std::testing

struct Message {
    from: u64,
    entries: List<String> = List<String>.new(),
}

test "each message starts with an empty list of its own" {
    var a = Message{ from: 1, .. }
    let b = Message{ from: 2, .. }
    a.entries->push("hello")
    testing::expect(a.entries.len() == 1 && b.entries.len() == 0)
}
```

```kova error[field-order]
pub struct Point {
    pub x: i32,
    pub y: i32,
}

pub fn Point.origin() Point {
    return Point{ y: 0, x: 0 }
}
```

The memory layout of an ordinary struct is unspecified. Use C-layout types at a C boundary (`kova doc c-abi#c-types-and-handles`), not a guess about the order or padding of ordinary fields.

## Tuples

No tuples and no multiple return values: a function with several results returns a struct, and the caller reads its fields by name. With an error, the struct is the value side: `fn parse(s: String) Pair!ParseError`.

```kova
import std::testing

struct DivMod {
    quotient: u32,
    remainder: u32,
}

fn div_mod(a: u32, b: u32) DivMod {
    return DivMod{ quotient: a / b, remainder: a % b }
}

test "both results" {
    let r: DivMod = div_mod(7, 2)
    testing::expect(r.quotient == 3 && r.remainder == 1)
}
```

## Enums

A closed tagged union with at least one variant. A variant has no payload, or named fields; no tuple variants: `Good(u64)` is `tuple-variant`, whose fix writes `Good { value: u64 }`.

- Variants are always qualified: `Shape.Dot`, `Shape.Circle{ radius: 1.0 }` (`bare-variant`).
- A variant's fields are read inside a `match` arm for that variant (`enum-field`): `kova doc control-flow#match`.
- Variant fields take no `pub` (`misplaced-pub`) and no defaults.
- An enum doesn't convert to a number: `Low = 1` and `Read = "read"` are `enum-value` (a variant's text on the wire is its `#value`). `==` needs `implements std::Equality`, as for structs.
- A recursive variant needs an `indirect` field: `kova doc ownership#recursive-data`.

## Type Aliases

`type Scores = List<u32>` gives an existing concrete type a second name; values of the two are interchangeable, and `Scores.new()` works. An alias takes no type parameters and has no functions of its own (`alias-attach`).

## Arrays and Slices

- `[N]T` is a fixed-length value holding its items inline; `N` is a literal or a constant. Build it with a literal or `[N]T.filled(x)`. `[_]T` takes a literal's length, in a `let`, `var`, `const` or conversion only.
- An array of plain data copies (`.clone()` on it is `copy-word`); an array of owners moves.
- `[]T` is a read-only view of items another value holds; `mut []T` is a writable one. A `[N]T` or a `List<T>` passes as a slice with no conversion (with `mut` for `mut []T`), and a `String` as a `[]u8`.
- `for part in xs.chunks(n)` walks slices of `n` items, the last possibly shorter. To fill them in parallel, use `for part in mut xs.chunks(n)` (`kova doc concurrency#chunks`).
- Ranges: `xs[a..<b]`, `xs[a..=b]`, `xs[..<b]`, `xs[a..]`. Indexing and slicing panic out of bounds.
- `dst[a..<b] = src` copies plain-data items over the run, `dst[..] = src` over all of `dst` (elsewhere `xs[..]` is `whole-slice`: write `xs`). The lengths must match (`run-length` when both are known, else a panic).
- A slice can't be a field (`view-field`) or a `var` (`view-var`). A function returns one only as a view into a parameter, `fn tail(xs: []T) []T in xs` (`slice-return` without `in`); a writable slice can't be returned.
- `.clone()` on a slice gives a `List<T>`. Slice and list methods: `kova doc collections`. What `xs[i]` binds: `kova doc ownership#views`.

```kova
import std::testing

fn zero(xs: mut []u32) {
    for x in mut xs {
        x.* = 0
    }
}

test "slices" {
    var block: [4]u32 = [1, 2, 3, 4]
    zero(mut block[..<2])
    block[2..] = [10, 20]
    testing::expect(block == [_]u32([0, 0, 10, 20]))
}
```

- For a slice, `=` copies into a range; compound assignments such as `buf[..<n] += xs` are `run-op`. Change individual items in a loop instead.
- A float slice's `sum()` accumulates eight partial sums (item `i` into partial `i % 8`), then combines them by halving. This fixed order may round differently from a left-to-right loop. See also `kova doc simd-vectors`.
- An `own []T` parameter takes the items of an owned array or list, not its storage. From a borrowed list, array or slice it copies plain items; for items that own data, pass `xs.clone()`. Pass the whole run onward, as `List<T>.from(items)` does. You can read individual items, but you can't take or change individual items, borrow them with `mut`, or bind the run to a `let`. For concrete plain data use `[]T`, not `own []T`.

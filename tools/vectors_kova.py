#!/usr/bin/env python3
"""Writes lib/std/vectors/vectors.kova, the module `std::vectors`: the functions `std`
attaches to each SIMD vector and mask type (design/expressions.md, SIMD vectors), one set per
type, as the language has no function generic over the lane count. The file is never edited
by hand (`.gitattributes` marks it generated): change this script and rerun it, from
anywhere, `python3 tools/vectors_kova.py`; a rerun with no change rewrites the same
bytes."""

import os

VECTORS = [
    ("f32", 4), ("f32", 8), ("f64", 2), ("f64", 4),
    ("i8", 16), ("i8", 32), ("u8", 16), ("u8", 32),
    ("i16", 8), ("i16", 16), ("u16", 8), ("u16", 16),
    ("i32", 4), ("i32", 8), ("u32", 4), ("u32", 8),
    ("i64", 2), ("i64", 4), ("u64", 2), ("u64", 4),
]
MASKS = [(8, 16), (8, 32), (16, 8), (16, 16), (32, 4), (32, 8), (64, 2), (64, 4)]

BODY = '    panic("the compiler writes this body")\n'

HEAD = """\
// Generated functions for the SIMD vectors and their masks, one set per type.
// The compiler supplies these bodies, the operators, `mask.select(a, b)` and `${v}`.
// A `panic` only stands in for a body.
//
// Data moves in and out through slices: `T.load` and `v.store` take exactly a vector's
// items, `T.load_padded` and `v.store_partial` the last run, shorter than a vector, and a
// slice of more panics, naming the other. A float vector's `sum` adds by halving, lane `i`
// to lane `i + n/2`, then `i + n/4`, down to one, the tree of a float slice's `xs.sum()`;
// an integer vector's is the exact total, a `u64`, or an `i64` for signed lanes, whatever
// the lane type, which only 64-bit lanes can pass, and panic.
// `min` and `max` go down the same tree with `math::min` and `math::max`, a NaN passed on.
"""


def vector(lane, n):
    t = f"{lane}x{n}"
    float_ = lane[0] == "f"
    a = "a" if lane[0] == "u" else "an"
    wide = "i64" if lane[0] == "i" else "u64"
    if float_:
        sum_doc = "The sum of the lanes, added by halving: lane `i` to lane `i + n/2`, then `i + n/4`, down to one."
    elif lane[1:] == "64":
        sum_doc = f"The sum of the lanes, exact: it panics where it doesn't fit {a} `{lane}`."
    else:
        sum_doc = (f"The sum of the lanes, exact, {'an' if wide == 'i64' else 'a'} `{wide}`, which holds any sum of {n} `{lane}`s: "
                   f"`{lane}(v.sum())` is the checked one, `{lane}.wrap(v.sum())` the wrapping one.")
    fns = [
        (f"Every lane `x`.", f"pub fn {t}.filled(x: {lane}) {t}"),
        (f"The {n} items of `xs`, which holds exactly {n}, as `{t}.load(xs[i..<(i + {n})])`.", f"pub fn {t}.load(xs: []{lane}) {t}"),
        (f"Writes the lanes to `ys`, which holds exactly {n}, as `v.store(mut ys[i..<(i + {n})])`.", f"pub fn (v: {t}).store(ys: mut []{lane})"),
        (f"The items of `xs`, at most {n}, then `fill` in each lane past its end.", f"pub fn {t}.load_padded(xs: []{lane}, fill: {lane}) {t}"),
        (f"Writes the first lanes to `ys`, as many as it holds, at most {n}.", f"pub fn (v: {t}).store_partial(ys: mut []{lane})"),
        (sum_doc, f"pub fn (v: {t}).sum() {lane if float_ else wide}"),
        (f"The smallest lane, as `math::min` gives it.", f"pub fn (v: {t}).min() {lane}"),
        (f"The largest lane, as `math::max` gives it.", f"pub fn (v: {t}).max() {lane}"),
    ]
    out = f"// `{t}`: {n} `{lane}` lanes.\n\n"
    for doc, head in fns:
        out += wrap(doc) + head + " {\n" + BODY + "}\n\n"
    return out


def mask(bits, n):
    m = f"mask{bits}x{n}"
    of = " and ".join(f"`{p}{bits}x{n}`" for p in (["f", "i", "u"] if bits >= 32 else ["i", "u"]))
    fns = [
        ("Whether any lane is true.", f"pub fn (m: {m}).any() bool"),
        ("Whether every lane is true.", f"pub fn (m: {m}).all() bool"),
        ("How many lanes are true.", f"pub fn (m: {m}).count() usize"),
        ("Bit `i` is one if lane `i` is true. Unused high bits are zero.", f"pub fn (m: {m}).to_bits() u{max(8, n)}"),
        ("The index of the first lane that is true; null where none is.", f"pub fn (m: {m}).first() ?usize"),
        (f"The mask of the first `n` lanes, at most {n}: lane `i` is true where `i < n`.", f"pub fn {m}.lanes_below(n: usize) {m}"),
    ]
    out = f"// `{m}`: what a comparison of {of} gives, {n} lanes.\n\n"
    for doc, head in fns:
        out += wrap(doc)
        if ".to_bits(" in head:
            out += '// Also: "to_bitmask", "movemask", "_mm_movemask_epi8".\n'
        out += head + " {\n" + BODY + "}\n\n"
    select_doc = (
        f"Picks each lane from `a` where `m`'s lane is true and from `b` where it is false. "
        f"`a` and `b` must have the same vector type ({of})."
    )
    out += wrap(select_doc) + f"#compiler\npub fn (m: {m}).select<V: std::Vector>(a: V, b: V) V\n\n"
    return out


def wrap(text, width=100):
    lines, line = [], "//"
    for word in text.split():
        if len(line) + 1 + len(word) > width:
            lines.append(line)
            line = "//"
        line += " " + word
    lines.append(line)
    return "\n".join(lines) + "\n"


def main():
    text = HEAD + "\n" + "".join(vector(l, n) for l, n in VECTORS) + "".join(mask(b, n) for b, n in MASKS)
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib", "std", "vectors", "vectors.kova")
    with open(path, "w") as f:
        f.write(text.rstrip("\n") + "\n")


if __name__ == "__main__":
    main()

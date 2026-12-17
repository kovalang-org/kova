#!/usr/bin/env python3
"""Write the written-type slice's inputs: two accepted programs and one
refused program per written-type error, each in its own directory."""

import argparse
from pathlib import Path

TYPES = """\
// Written types, signatures and layouts across declarations.
import std

struct Point {
    x: i32,
    y: i32,
}

struct Pair<A, B> {
    first: A,
    second: B,
}

enum Shape {
    Circle {
        r: f64,
    },
    Rect {
        w: u32,
        h: u16,
    },
    Empty,
}

enum ParseError implements std::Error {
    Bad,
    Empty,
}

struct Node {
    value: u64,
    next: indirect Tail,
}

enum Tail {
    End,
    More {
        node: indirect Node,
    },
}

struct Holder {
    name: String,
    bytes: List<u8>,
    pair: Pair<u8, u64>,
    grid: [4]u16,
    maybe: ?u32,
    flag: bool = true,
    pick: fn(u32) u32,
    shape: Shape,
    deep: ??i8,
}

fn twice(n: u32) u32 {
    return n * 2
}

fn (s: Shape).area() f64 {
    match s {
        Shape.Circle => return s.r * s.r * 3.0
        Shape.Rect => return f64(s.w) * f64(s.h)
        Shape.Empty => return 0.0
    }
}

fn parse(text: String) u32!ParseError {
    if text.len() == 0 {
        return ParseError.Empty
    }
    return u32(text.len())
}

fn total(xs: []u32) u64 {
    var sum: u64 = 0
    for x in xs {
        sum += u64(x)
    }
    return sum
}

fn (p: mut Point)->bump() {
    p.x += 1
}

fn swap<A, B>(a: own A, b: own B) Pair<B, A> {
    return Pair<B, A>{ first: own b, second: own a }
}

fn (h: own Holder).measure() usize {
    return h.name.len() + h.bytes.len() + usize(h.grid[0])
}

fn main() u8 {
    var p = Point{ x: 1, y: 2 }
    p->bump()
    let q: Pair<u32, bool> = swap(true, u32(7))
    let n = Node{ value: 3, next: Tail.End }
    let h = Holder{
        name: "a",
        bytes: List<u8>.new(),
        pair: Pair<u8, u64>{ first: 1, second: 2 },
        grid: [1, 2, 3, 4],
        maybe: null,
        pick: twice,
        shape: Shape.Rect{ w: 2, h: 3 },
        deep: null,
        ..
    }
    let r: u32!ParseError = parse("xy")
    let got: u32
    if r.error == null {
        got = r
    } else {
        got = 0
    }
    let xs: [3]u32 = [1, 2, 3]
    let s: u64 = total(xs)
    let a: f64 = Shape.Circle{ r: 1.0 }.area()
    return u8(
        (own h).measure()
        + usize(got)
        + usize(s)
        + usize(q.first)
        + usize(n.value)
        + usize(p.x)
        + usize(a)
    )
}
"""

TYPES2 = """\
// Generic enums, nested instances, slices of records and function values.

struct Cell {
    row: u16,
    col: u16,
    big: u64,
}

enum Maybe<T> {
    Nothing,
    Just {
        value: T,
    },
}

struct Crate<T> {
    item: T,
    count: u8,
}

struct Table {
    cells: List<Cell>,
    names: List<String>,
    nested: Crate<Crate<u32>>,
    choice: Maybe<Cell>,
    grid: [3][2]u8,
    raw: ?Ptr<u8>,
    flags: [5]bool,
    apply: fn(mut Cell, u32) bool,
    lanes: f32x4,
}

fn first(cells: []Cell) ?Cell {
    if cells.len() == 0 {
        return null
    }
    return cells[0]
}

fn (c: mut Cell)->touch(by: u32) bool {
    c.big += u64(by)
    return true
}

fn wrap<T>(value: own T) Crate<T> {
    return Crate<T>{ item: own value, count: 1 }
}

fn (t: Table).sizes() usize {
    return t.cells.len() + t.names.len() + usize(t.nested.item.item) + usize(t.grid[0][1])
}

fn main() u8 {
    var cells = List<Cell>.new()
    cells->push(Cell{ row: 1, col: 2, big: 3 })
    let picked: ?Cell = first(cells)
    let b: Crate<u32> = wrap(u32(4))
    let t = Table{
        cells: own cells,
        names: List<String>.new(),
        nested: Crate<Crate<u32>>{ item: b, count: 2 },
        choice: Maybe<Cell>.Nothing,
        grid: [[1, 2], [3, 4], [5, 6]],
        raw: null,
        flags: [true, false, true, false, true],
        apply: Cell.touch,
        lanes: f32x4.filled(1.0),
    }
    var n: usize = t.sizes()
    if picked != null {
        n += usize(picked.row)
    }
    return u8(n)
}
"""

COMMON = """\
import std

struct Point {
    x: i32,
}

struct Pair<A, B> {
    first: A,
    second: B,
}

enum Oops implements std::Error {
    Bad,
}

"""

# Each refused program declares one item with a type written wrong.
REFUSED = {
    'arg_count': 'fn f(p: Pair<u8>) u32 {\n    return 1\n}',
    'error_first': 'fn f() Oops!u32 {\n    return 1\n}',
    'field_unknown': 'struct Holder {\n    a: u32,\n    b: Duraton,\n}',
    'habit_bare': 'fn f(a: Vec<u8>, b: float, c: HashMap, d: u24, e: TlsStream, g: BinaryHeap<u8>, h: Stop) u32 {\n    return 1\n}',
    'habit_std': 'fn f(a: std::Vec<u8>, b: std::sTrInG, c: std::Clock, d: std::NarrowedIo, e: std::Duraton) u32 {\n    return 1\n}',
    'missing_args': 'fn f(p: Pair) u32 {\n    return 1\n}',
    'near': 'fn f(x: Strng) u32 {\n    return 1\n}',
    'not_error': 'fn f() u32!Point {\n    return 1\n}',
    'not_generic': 'fn f(p: Point<u8>) i32 {\n    return p.x\n}',
    'own_types': 'fn f(x: Qwertyuiop) u32 {\n    return 1\n}',
    'ptr_void': 'fn f(x: Ptr<void>) u32 {\n    return 1\n}',
    'result_param': 'fn f(x: u32!Oops) u32 {\n    return 1\n}',
    'void_param': 'fn f(x: void) u32 {\n    return 1\n}',
    'void_return': 'fn f(x: u32) void {}',
}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('out', type=Path)
    out = p.parse_args().out
    for name, text in (('types', TYPES), ('types2', TYPES2)):
        (out / name).mkdir(parents=True)
        (out / name / f'{name}.kova').write_text(text)
    for name, item in REFUSED.items():
        (out / 'bad' / name).mkdir(parents=True)
        (out / 'bad' / name / 'bad.kova').write_text(f'{COMMON}{item}\n\nfn main() u8 {{\n    return 0\n}}\n')


if __name__ == '__main__':
    main()

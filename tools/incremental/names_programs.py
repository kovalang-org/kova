"""A program for `reuse.py names`, and edits after which a name in a file that isn't edited means another thing, or nothing.

`reuse.py KOVA names --names=9` asks a slice and a clean check what the names in each file mean. `src/use/use.kova` is
the file to look at: no edit touches it, and it names what they change.
"""

import re

TOML = 'name = "app"\nversion = "0.1.0"\n'
SIZE = '// How much there is.\npub fn size(xs: []u32) usize {\n    return xs.len()\n}\n'
BASE = {
    'kova.toml': TOML,
    'src/text/m_other.kova': 'pub fn other(n: u32) u32 {\n    return n + 1\n}\n',
    'src/text/z_size.kova': SIZE,
    'src/one/one.kova': 'pub fn make(n: u32) u32 {\n    return n\n}\n\npub fn twice(n: u32) u32 {\n    return make(n) + make(n)\n}\n',
    'src/two/two.kova': 'pub fn make(n: u32) u64 {\n    return u64(n)\n}\n',
    'src/face/face.kova': '''pub interface Shape {
    fn (s: Self).area() u32
}

pub struct Square implements Shape {
    pub side: u32,
}

pub fn (s: Square).area() u32 {
    return s.side * s.side
}

pub fn total<T: Shape>(all: []T) u32 {
    var sum: u32 = 0
    for one in all {
        sum += one.area()
    }
    return sum
}
''',
    'src/coin/coin.kova': 'pub struct Coin {\n    pub cents: i64,\n}\n\npub fn (c: Coin) + (by: Coin) Coin {\n    return Coin{ cents: c.cents + by.cents }\n}\n\n'
                          'pub fn (c: Coin).worth() i64 {\n    return c.cents\n}\n',
    'src/use/use.kova': '''import app::coin
import app::face
import app::one
import app::text
import app::two

pub fn sizes(xs: []u32) usize {
    let n: usize = text::size(xs)
    return n + usize(text::other(u32(n)))
}

pub fn made(n: u32) u64 {
    let small: u32 = one::make(n)
    return two::make(small) + u64(one::twice(small))
}

pub fn paid(a: coin::Coin, b: coin::Coin) i64 {
    let sum: coin::Coin = a + b
    return (sum + a).worth()
}

pub fn covered(n: u32) u32 {
    let all: [2]face::Square = [face::Square{ side: n }, face::Square{ side: 2 }]
    var most: u32 = all[0].area()
    for one_of in all {
        if one_of.area() > most {
            most = one_of.area()
        }
    }
    return most + face::total(all)
}

pub fn largest<T: face::Shape>(a: T, b: T) u32 {
    if a.area() > b.area() {
        return a.area()
    }
    return b.area()
}
''',
    'src/use/use.test.kova': '''test "each" {
    let label = "${made(2)} and ${sizes([1, 2])}"
    debug_print("${label.len()} ${covered(3)}")
}
''',
    'src/main.kova': 'import std\nimport std::stdout\nimport app::use\n\nfn main(io: std::Io) !std::IoError {\n    try stdout::print("${use::made(1)}\\n", io)\n}\n',
}


def changed(path, old, new):
    text = BASE[path]
    if text.count(old) != 1:
        raise ValueError(f'{path} has {text.count(old)} of {old!r}')
    return {path: text.replace(old, new)}


def without(path):
    return {name: text for name, text in BASE.items() if name != path}


def edits():
    """What each edit does, and the whole program after it."""
    face, coin, one = 'src/face/face.kova', 'src/coin/coin.kova', 'src/one/one.kova'
    yield 'an earlier function of the same name, in another file', BASE | {'src/text/a_size.kova': 'pub fn size(xs: []u32) u32 {\n    return u32(xs.len())\n}\n'}
    yield 'a function moves to an earlier file', without('src/text/z_size.kova') | {'src/text/a_size.kova': '\n' + SIZE}
    yield 'an earlier function of the same name, in the same file', BASE | changed(one, 'pub fn make', 'pub fn make(n: u32) u8 {\n    return u8.wrap(n)\n}\n\npub fn make')
    yield 'an operator beside the first', BASE | changed(coin, 'pub fn (c: Coin).worth', 'pub fn (c: Coin) - (by: Coin) Coin {\n    return Coin{ cents: c.cents - by.cents }\n}\n\npub fn (c: Coin).worth')
    yield 'an operator that gives another type', BASE | changed(coin, '+ (by: Coin) Coin {\n    return Coin{ cents: c.cents + by.cents }', '+ (by: Coin) i64 {\n    return c.cents + by.cents')
    yield 'an operator is gone', BASE | changed(coin, 'pub fn (c: Coin) + (by: Coin) Coin {', 'pub fn (c: Coin).plus(by: Coin) Coin {')
    yield 'an import brings another module under the name', BASE | changed('src/use/use.kova', 'import app::one\n', 'import app::two as one\n')
    yield 'an import is added', BASE | changed('src/use/use.kova', 'import app::text\n', 'import app::text\nimport std::math\n')
    yield 'an import is gone', BASE | changed('src/use/use.kova', 'import app::one\n', '')
    yield 'an interface asks for another type', BASE | {face: BASE[face].replace('.area() u32', '.area() u64').replace('sum: u32', 'sum: u64').replace('[]T) u32', '[]T) u64').replace('s.side * s.side', 'u64(s.side)')}
    yield 'an interface asks for one more', BASE | changed(face, 'area() u32\n}\n\npub struct', 'area() u32\n    fn (s: Self).name() String\n}\n\npub struct')
    yield 'an interface has another name for it', BASE | changed(face, '    fn (s: Self).area() u32', '    fn (s: Self).size() u32')
    yield 'a module is gone', without('src/two/two.kova')
    yield 'a module is gone, and another has its name', without('src/two/two.kova') | {'src/two/two.kova': 'pub fn first() {}\n\npub fn make(n: u32) u8 {\n    return u8.wrap(n)\n}\n'}
    yield 'a function gives another type', BASE | changed(one, 'pub fn make(n: u32) u32', 'pub fn make(n: u32) ?u32')
    yield 'a function has lines above it now', BASE | changed(one, 'pub fn make', '// Makes one.\n\n\npub fn make')
    yield 'a method is gone', BASE | changed(face, 'pub fn (s: Square).area() u32 {', 'pub fn (s: Square).surface() u32 {')
    yield 'a field comes before the first', BASE | changed(coin, '    pub cents: i64,', '    pub coins: u8 = 1,\n    pub cents: i64,')
    yield 'only a comment', BASE | changed(face, 'pub interface', '// A shape.\npub interface')
    yield 'nothing at all', dict(BASE)


# One unchanged file with answers independent of either check. The loop loses the proof about maybe
# on the back edge. Its first walk reads a u32, its final walk must read a ?u32.
ROWS = 'src/use/rows.test.kova'
EXAMPLE = '''import std::testing
import app::face

fn first<T>(xs: []T) T in xs {
    return xs[0]
}

fn reset(x: mut ?u32) {
    if x != null {
        x.* = null
    }
}

fn through(s: face::Shape) u32 {
    return s.area()
}

fn apply(x: u32, f: fn(u32) u32) u32 {
    return f(x)
}

test "places" {
    var p: ?u32 = 2
    reset(mut p)
    testing::expect(separate(p) == 0)
    testing::expect(through(face::Square{ side: 3 }) == 9)
    testing::expect(last([1, 2]) == 1)
    let small: u32 = first([u32(1)])
    let wide: u64 = first([u64(2)])
    let n: u32 = apply(small, fn(x: u32) u32 {
        return x + small
    })
    var out = ""
    out->append("${made(n)}")
    testing::expect(wide == 2)
    testing::expect(out.len() != 0)
}

fn separate(p: ?u32) u32 {
    match p {
        null => return 0
        1 => return p
        _ => {
            let small: u32 = p
            return small
        }
    }
}

fn last(xs: []u32) ?u32 {
    var maybe: ?u32 = 3
    var result: ?u32 = null
    for x in xs {
        result = maybe
        maybe = null
        if x == 1 {
            maybe = x
        }
    }
    return result
}
'''


def wrong_rows(text):
    rows = {}
    end = 0
    for line in text.splitlines():
        site, meaning = line.split(' ', 1)
        path, span = site.rsplit(':', 1)
        start, stop = map(int, span.split('-'))
        if path != ROWS or start < end or not re.fullmatch(r'[a-zA-Z_]\w*', EXAMPLE[start:stop]):
            yield f'extra, overlapping or misplaced name: {line}'
        rows[start] = meaning
        end = stop

    def local(word, declaration, ty):
        return f'uses local {word} {ROWS}:{EXAMPLE.index(declaration)} : {ty}'

    first = f'uses fn app::use::first {ROWS}:{EXAMPLE.index("first<")}'
    for at, want in [
            ('xs[0]', local('xs', 'xs: []T', '[]T')),
            ('x.*', local('x', 'x: mut', '?u32')),
            ('area()', f'uses fn area src/face/face.kova:{BASE["src/face/face.kova"].index("area()")} : u32'),
            ('f(x)', local('f', 'f: fn', 'fn(u32) u32')),
            ('first([u32', first + ' : u32'), ('first([u64', first + ' : u64'),
            ('x + small', local('x', 'x: u32) u32 {\n        return', 'u32')),
            ('small\n    })', local('small', 'small: u32', 'u32')),
            ('made(n)', f'uses fn app::use::made src/use/use.kova:{BASE["src/use/use.kova"].index("made(")} : u64'),
            ('p\n        _', local('p', 'p: ?u32) u32', 'u32')),
            ('small\n        }', local('small', 'small: u32 = p', 'u32')),
            ('maybe\n', local('maybe', 'maybe: ?u32', '?u32')),
            ('x == 1', local('x', 'x in xs', 'u32'))]:
        got = rows.get(EXAMPLE.index(at))
        if got != want:
            yield f'at {at!r}: expected {want}, got {got}'
    for at, fn in [('append(', 'String.append'), ('expect(wide', 'testing::expect')]:
        got = rows.get(EXAMPLE.index(at), '')
        if not got.startswith(f'uses fn {fn} std ') or not got.endswith(' : void'):
            yield f'at {at}: expected a call of {fn} giving void, got {got}'

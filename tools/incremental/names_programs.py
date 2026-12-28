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
    'src/face/face.kova': '''pub const LIMIT: usize = 7

pub interface Shape {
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
CHECKS = '''import std

pub const ZERO: i32 = 0

pub struct Item {}

pub fn zero<T: std::Integer>() T {
    return T(0)
}
'''

EXAMPLE = '''import c
import std
import std::ptr
import std::testing
import app::face
import app::testing as checks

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

type Amount = u32

pub enum Shipment {
    Empty,
    Sent {
        weight: u32,
    },
}

const COUNT: usize = 2

pub interface Figure extends face::Shape {
    fn (s: Self).label() String
}

struct Parcel<Item> implements std::Equality if Item: std::Equality {
    value: Item,
}

fn (a: Parcel<Item: std::Equality>) == (b: Parcel<Item>) bool {
    return a.value == b.value
}

fn Parcel<Value>.pack(value: own Value) Parcel<Value> {
    return Parcel<Value>{ value: own value }
}

fn zero<Number: std::Integer>() Number {
    return Number(0)
}

fn ceiling<N: std::Integer>() N {
    return N.MAX
}

fn aliases(xs: []checks::Item) usize {
    let checks: fn() usize = checks::zero<usize>
    return checks() + xs.len()
}

test "compiler operations" {
    testing::expect(aliases([checks::Item{}]) == 1)
    let text: String = "abc".clone()
    testing::expect(text.len() == 3 && String.over(text.bytes()) == text)
    let data = [2]u8.filled(u8.MAX)
    for chunk in data.chunks(1) {
        testing::expect(chunk[0] == ceiling<u8>())
    }
    for byte in data.reversed() {
        testing::expect(byte == u8.wrap(u32(255)))
    }
    for idx in (0..<COUNT).reversed() {
        testing::expect(data[idx] == u8.checked(u32(255)))
    }
    let addr: Ptr<u8> = ptr::of(data[0])
    testing::expect(ptr::read(addr) == 255)
    var cell: u8 = 0
    let slot: Ptr<u8> = ptr::of(mut cell)
    ptr::write(slot, 7)
    testing::expect(cell == 7)
    testing::expect(f64.to_bits(0.0) == 0)
    testing::expect(i32.from_little_endian([1, 0, 0, 0]) == 1)
}

fn counts(n: usize, x: f64, places: usize) String {
    match n {
        COUNT => return "${n:>COUNT$} ${n:0COUNT$} ${n:08x} ${x:.places$}"
        _ => return "${face::LIMIT + COUNT}"
    }
}

fn sum(pair: [COUNT]Amount) Amount {
    return pair[0] + pair[1]
}

#c(never_blocks)
test "types" {
    testing::expect(counts(1, 1.0, 1) == "9")
    let point: c::struct_point = c::struct_point.zero()
    testing::expect(point.x == 0)
    let origin: i32 = c::match
    testing::expect(origin == checks::ZERO && c::point_x() == origin)
    let pair: [0x2]Amount = [1, 2]
    let stored: Parcel<Amount> = Parcel<Amount>.pack(sum(pair))
    let other = Parcel<u32>{ value: Amount(3) }
    let get: fn() Amount = zero<Amount>
    let repeated: fn(
        [COUNT]Amount,  // the pair
    ) Amount = sum
    let square: ?face::Square = face::Square{ side: Amount(2) }
    testing::expect(stored == other)
    testing::expect(get() == 0 && repeated(pair) == 3 && square.side == 2)
    testing::expect("${zero<Amount>()} ${u64(2)}" == "0 2")
}

struct Pair {
    a: u32,
    area: ?u32,
}

struct Fault implements std::Error {
    code: u32,
}

fn fail(n: u32) u32!Fault {
    if n == 0 {
        return Fault{ code: 1 }
    }
    return n
}

struct Shared {
    queue: std::Mutex<u32>,
}

#also_mut
fn (pair: Pair).peek() Pair in pair {
    return pair
}

test "fields" {
    let tried: u32!Fault = fail(0)
    if tried.error != null {
        testing::expect(tried.error.code == 1)
    }
    let a: u32 = 1
    var pair = Pair{ a: a, area: a }
    if pair.area != null {
        let n: u32 = pair.area
        reset(mut pair.area)
        testing::expect(n == pair.peek().a)
    }
    pair->peek().a = 2
    let box = Parcel<u32>{ value: a }
    let result: u32 = apply(a, fn(x: u32) u32 {
        return box.value + x
    })
    let work = Shared{ queue: std::Mutex<u32>.new(result) }
    lock mut work.queue {
        work.queue.* += 1
        testing::expect(work.queue == 3)
        let total: u32 = apply(a, fn(x: u32) u32 {
            return work.queue + x
        })
        testing::expect(total == 4)
    }
}

enum Reply<T> {
    Empty,
    Left {
        part: T,
    },
    Right {
        part: u32,
    },
}

fn Reply<T>.send(part: own T) Reply<T> {
    return Reply<T>.Left{ part: own part }
}

fn score(bias: u32, r: Reply<u32>) u32 {
    match r {
        Reply<u32>.Empty => return 0
        Reply<u32>.Left => {
            let part: u32 = r.part
            return part
        }
        Reply<u32>.Right => return r.part + bias
    }
}

type Answer = Reply<u32>

fn nested(r: Answer, err: std::IoError) u32 {
    match r {
        Answer.Left => {
            match err {
                std::IoError.NotFound => return r.part
                _ => return 0
            }
        }
        _ => return 0
    }
}

test "variants" {
    let empty = Reply<u32>.Empty
    let left = Reply<u32>.send(1)
    let right = Reply<u32>.Right{ part: 2 }
    testing::expect(score(1, empty) == 0 && score(1, left) == 1 && score(1, right) == 3)
    testing::expect(nested(left, std::IoError.NotFound) == 1)
}

struct Tree {
    branch: ?Parcel<u32>,
    value: String,
}

test "same name after a move" {
    var tree = Tree{ branch: Parcel<u32>{ value: 3 }, value: "text" }
    let text: String = own tree.value
    tree.value = "new"
    if tree.branch != null {
        testing::expect(tree.branch.value == u32(tree.value.len()) && text.len() == 4)
    }
}

fn last_area(xs: []u32) ?u32 {
    var p = Pair{ a: 1, area: 2 }
    var result: ?u32 = null
    if p.area != null {
        for x in xs {
            result = p.area
            p.area = null
            if x == 1 {
                p.area = x
            }
        }
    }
    return result
}

test "field proof lost at the loop back edge" {
    testing::expect(last_area([1, 1]) == 1)
}
'''


# Both readers reach Amount before discovering the bad result. Neither partial answer stands.
BROKEN = EXAMPLE + '''
struct Broken<T> implements std::Equality {
    item: T,
}

fn (a: Broken<T: MissingBound>) == (b: Broken<T>) bool {
    return true
}

test "unknown adapter" {
    let number: u32 = 7
    for item in number.reversed() {
        debug_print("${item}")
    }
}

test "missing import" {
    debug_print("${one::make(1)}")
}

test "failed conditions" {
    if ptr::ghost() {
        panic("no")
    }
}

test "unknown C condition" {
    if c::ghost() {
        panic("no")
    }
}

test "no clone" {
    if u8(1).clone() {
        panic("no")
    }
}

test "unknown operation" {
    debug_print("${u8.UNKNOWN}")
}

test "unknown path" {
    debug_print("${face::MISSING}")
}

test "wrong order" {
    let bad = Pair{ area: null, a: 1 }
    debug_print("${bad.a}")
}

test "wrong label" {
    let bad = Pair{ a: 1, missing: null }
    debug_print("${bad.a}")
}

test "missing field" {
    let bad = Pair{ a: 3 }
    debug_print("${bad.a}")
}

test "repeated field" {
    let bad = Pair{ a: 4, a: 5 }
    debug_print("${bad.a}")
}

test "undecided" {
    let dropped = Reply<u32>.Right{ part: 9 }
    debug_print("${score(1, dropped)}")
    let gone = Pair{ a: 1, area: null }
    debug_print("${gone.a}")
    let n: Amount = Amount(1)
    debug_print("${n}")
    "Kova".clone()
}

test "failed read" {
    let bad: fn(Amount) Missing = zero<Amount>
    debug_print("${bad(1)}")
}
'''


TOTALS = '''import std::testing
import app::face

const COUNT: usize = 2
const LIMIT: usize = BEFORE + COUNT + EXTRA
const TOTAL: usize = LIMIT + face::LIMIT

'''

VALUES = 'import std\n' + TOTALS + '''enum Setting<Num: std::Integer> {
    Fixed {
        high: Num,
    },
}

struct Defaults<Num: std::Integer> {
    size: usize = TOTAL,
    mode: Setting<Num> = Setting<Num>.Fixed{ high: Num.MAX },
}

const PRESET: Defaults<u32> = Defaults<u32>{ size: usize(u8.MAX), .. }

test "generic defaults" {
    let second = Defaults<u64>{ .. }
    let face: usize = second.size
    testing::expect(face == 10 && PRESET.size == 255 && face::LIMIT == 7)
}

fn run(f: fn() bool) bool {
    return f()
}

test "pull binding" {
    var values = List<u32>.from([1])
    for let item = values->pop() {
        testing::expect(item == 1)
    }
}

test "captured lock" {
    let guard = std::Mutex<u32>.new(1)
    lock guard {
        testing::expect(guard == 1)
        testing::expect(
            run(fn() bool {
                return guard == 1
            }),
        )
    }
}
'''

# A literal with `..` forces the whole file to fold against package slots.
# Without it the same references must survive the file-local slot mapping.
LOCAL_SLOTS = TOTALS + '''test "totals" {
    testing::expect(TOTAL == 10)
}
'''

FAILED_VALUES = VALUES + '''
const BAD_LOOP: usize = BAD_LOOP
const BAD_SUM: usize = COUNT + NO_VALUE

struct BadDefault {
    size: usize = NO_SIZE,
}
'''


def wrong_rows(text, source):
    rows = {}
    # A zero-padding flag touches the width name, but is not part of it.
    words = {m.span() for m in re.finditer(r"(?:\b|(?<=0)(?=\w+\$))[a-zA-Z_]\w*\b", source)}
    end = 0
    for line in text.splitlines():
        site, meaning = line.split(' ', 1)
        path, span = site.rsplit(':', 1)
        start, stop = map(int, span.split('-'))
        if path != ROWS or start < end or (start, stop) not in words:
            yield f'extra, overlapping or misplaced name: {line}'
        rows[start] = meaning
        end = stop

    def offset(mark, text=EXAMPLE if source == BROKEN else source):
        left, right = mark.split('|')
        assert text.count(left + right) == 1, mark
        return text.index(left + right) + len(left)

    def target(kind, name, declaration, ty, role='uses'):
        return f'{role} {kind} {name} {ROWS}:{offset(declaration)} : {ty}'

    def parameter(name, declaration, role='uses'):
        return target('type-parameter', name, declaration, name, role)

    face = 'src/face/face.kova'
    owner = 'fn Parcel<|Value>'
    item = 'struct Parcel<|Item>'
    operand = 'a: Parcel<|Item:'
    count = target('constant', 'COUNT', 'const |COUNT:', 'usize')
    if source in (VALUES, FAILED_VALUES, LOCAL_SLOTS):
        expected = [
            ('= |BEFORE +', 'uses constant BEFORE src/use/earlier.test.kova:6 : usize'),
            ('BEFORE + |COUNT', count),
            ('COUNT + |EXTRA', 'uses constant EXTRA src/use/earlier.kova:6 : usize'),
            ('= |LIMIT + face', target('constant', 'LIMIT', 'const |LIMIT:', 'usize')),
            ('LIMIT + |face::LIMIT', target('module', 'face', 'app::|face\n', '-')),
            ('LIMIT + face::|LIMIT', f'uses constant LIMIT {face}:10 : usize'),
        ]
        if source != LOCAL_SLOTS:
            expected += [
                ('let face: |usize', 'uses : usize'),
                ('expect(|face ==', target('local', 'face', 'let |face:', 'usize')),
                ('&& |face::LIMIT', target('module', 'face', 'app::|face\n', '-')),
                ('for let |item =', target('local', 'item', 'for let |item =', 'u32', 'declares')),
                ('expect(|item ==', target('local', 'item', 'for let |item =', 'u32')),
                ('expect(|guard ==', target('local', 'guard', 'let |guard =', 'u32')),
                ('return |guard ==', target('local', 'guard', 'let |guard =', 'u32')),
                ('size: usize = |TOTAL', target('constant', 'TOTAL', 'const |TOTAL:', 'usize')),
                ('= |Setting<Num>', target('type', 'Setting', 'enum |Setting', 'Setting<Num>')),
                ('= Setting<|Num>', parameter('Num', 'struct Defaults<|Num:')),
                ('Setting<Num>.|Fixed', target('variant', 'Fixed', '|Fixed {', 'Setting<Num>')),
                ('Fixed{ |high:', target('field', 'high', '|high: Num,', 'Num')),
                ('high: |Num.MAX', parameter('Num', 'struct Defaults<|Num:')),
                ('Num.|MAX', 'uses : Num'),
                ('= |Defaults<u32>', target('type', 'Defaults', 'struct |Defaults', 'Defaults<u32>')),
                ('= Defaults<|u32>', 'uses : u32'),
                ('Defaults<u32>{ |size:', target('field', 'size', '|size: usize = TOTAL', 'usize')),
                ('size: |usize(u8', 'uses : usize'), ('usize(|u8.MAX', 'uses : u8'), ('usize(u8.|MAX', 'uses : u8'),
            ]
        for mark, want in expected:
            got = rows.get(offset(mark))
            if got != want:
                yield f'at {mark!r}: expected {want}, got {got}'
        if source == FAILED_VALUES:
            for mark in ('BAD_LOOP: usize = |BAD_LOOP', 'BAD_SUM: usize = |COUNT', '|NO_VALUE', '|NO_SIZE'):
                got = rows.get(offset(mark))
                if got not in (None, 'unresolved : -'):
                    yield f'failed initializer left a row at {mark!r}: {got}'
        return

    if source == BROKEN:
        for name in ('bad: fn', 'n: Amount'):
            at = source.index(name)
            want = f'declares local {name.split(":")[0]} {ROWS}:{at} : -'
            if rows.get(at) != want:
                yield f'at {name!r}: expected {want}, got {rows.get(at)}'
        for mark in ('number.|reversed', 'one::|make', 'ptr::|ghost', 'c::|ghost', 'u8(1).|clone',
                     'u8.|UNKNOWN', 'face::|MISSING', '"Kova".|clone()', '|Amount) Missing', '|Missing =', '|Amount = Amount(1)', '|Amount(1)', '|MissingBound',
                     'Pair{ |area: null, a:', 'area: null, |a: 1', '|missing: null', 'gone = Pair{ |a:', 'gone.|a}',
                     'dropped = Reply<u32>.|Right', 'Right{ |part: 9', 'Pair{ |a: 3 }', 'a: 4, |a: 5'):
            got = rows.get(offset(mark, source))
            if got not in (None, 'unresolved : -'):
                yield f'discarded read left a row at {mark!r}: {got}'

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

    amount = target('type', 'Amount', 'type |Amount =', 'u32')
    parcel = target('type', 'Parcel', 'struct |Parcel<', 'Parcel<u32>')
    for mark, kind, name, ty in [
            ('fn |first<', 'fn', 'app::use::first', '-'),
            ('first<T>(|xs:', 'local', 'xs', '[]T'),
            ('type |Amount =', 'type', 'Amount', '-'),
            ('enum |Shipment', 'type', 'Shipment', '-'),
            ('Shipment {\n    |Empty,', 'variant', 'Empty', '-'),
            ('|Sent {', 'variant', 'Sent', '-'),
            ('|weight:', 'field', 'weight', '-'),
            ('const |COUNT:', 'constant', 'COUNT', '-'),
            ('interface |Figure', 'type', 'Figure', '-'),
            ('Self).|label', 'fn', 'label', '-'),
            ('struct |Parcel', 'type', 'Parcel', '-'),
            ('|value: Item,', 'field', 'value', '-'),
            ('apply(small, fn(|x: u32) u32 {', 'local', 'x', 'u32')]:
        want = target(kind, name, mark, ty, 'declares')
        got = rows.get(offset(mark))
        if got != want:
            yield f'at {mark!r}: expected {want}, got {got}'
    for mark, want in [
            ('checks::|zero', f'uses fn app::testing::zero src/testing/count.kova:{CHECKS.index("zero<")} : fn() usize'),
            ('checks::|ZERO', f'uses constant ZERO src/testing/count.kova:{CHECKS.index("ZERO")} : i32'),
            ('[]checks::|Item', f'uses type Item src/testing/count.kova:{CHECKS.index("Item")} : checks::Item'),
            ('n:0|COUNT$', count), ('|checks::zero', target('module', 'checks', 'as |checks', '-')),
            ('|checks() +', target('local', 'checks', 'let |checks:', 'fn() usize')),
            ('+ |xs.len()', target('local', 'xs', 'aliases(|xs:', '[]checks::Item')),
            ('N.|MAX', 'uses : N'), ('u8.|MAX', 'uses : u8'),
            ('"abc".|clone', 'uses : String'), ('text.|len() == 3', 'uses : usize'),
            ('String.|over', 'uses : String'), ('text.|bytes', 'uses : []u8'),
            ('u8.|filled', 'uses : [2]u8'), ('data.|chunks', 'uses : -'),
            ('data.|reversed', 'uses : -'), ('COUNT).|reversed', 'uses : -'),
            ('u8.|wrap', 'uses : u8'), ('u8.|checked', 'uses : ?u8'),
            ('ptr::|of(data', 'uses : Ptr<u8>'), ('ptr::|write', 'uses : void'), ('ptr::|read', 'uses : u8'),
            ('f64.|to_bits', 'uses : u64'), ('i32.|from_little_endian', 'uses : i32'),
            ('struct_point.|zero', 'uses : c::struct_point'),
            ('import |app::testing', 'uses : -'), ('app::|testing as', 'uses : -'),
            ('as |checks', target('module', 'checks', 'as |checks', '-', 'declares')),
            ('|checks::ZERO', target('module', 'checks', 'as |checks', '-')),
            ('app::|face\n', target('module', 'face', 'app::|face\n', '-', 'declares')),
            ('|face::LIMIT', target('module', 'face', 'app::|face\n', '-')),
            ('|c::match', target('module', 'c', 'import |c\n', '-')),
            ('c::|match', 'uses : i32'), ('c::|point_x', 'uses : i32'),
            ('|COUNT =>', count), ('n:>|COUNT$', count), ('LIMIT + |COUNT', count),
            ('x:.|places$', target('local', 'places', '|places: usize', 'usize')),
            ('face::|LIMIT', f'uses constant LIMIT {face}:10 : usize'),
            ('in |xs {\n    return xs', target('local', 'xs', 'first<T>(|xs:', '[]T')),
            ('Answer.|Left =>', target('variant', 'Left', '|Left {', 'Reply<u32>')),
            ('NotFound => return r.|part', target('field', 'part', '|part: T,', 'u32')),
            ('own tree.|value', target('field', 'value', '|value: String,', 'String')),
            ('tree.|value =', target('field', 'value', '|value: String,', 'String')),
            ('tree.|branch.value', target('field', 'branch', '|branch: ?Parcel', 'Parcel<u32>')),
            ('tree.branch.|value', target('field', 'value', '|value: Item,', 'u32')),
            ('tree.|value.len()', target('field', 'value', '|value: String,', 'String')),
            ('result = p.|area', target('field', 'area', '|area: ?u32', '?u32')),
            ('p.|area = null', target('field', 'area', '|area: ?u32', '?u32')),
            ('= Reply<u32>.|Empty', target('variant', 'Empty', 'Reply<T> {\n    |Empty,', 'Reply<u32>')),
            ('Reply<u32>.|Empty =>', target('variant', 'Empty', 'Reply<T> {\n    |Empty,', 'Reply<u32>')),
            ('Reply<T>.|Left{', target('variant', 'Left', '|Left {', 'Reply<T>')),
            ('Reply<u32>.|Left =>', target('variant', 'Left', '|Left {', 'Reply<u32>')),
            ('Reply<u32>.|Right{', target('variant', 'Right', '|Right {', 'Reply<u32>')),
            ('Reply<u32>.|Right =>', target('variant', 'Right', '|Right {', 'Reply<u32>')),
            ('Left{ |part:', target('field', 'part', '|part: T,', 'T')),
            ('Right{ |part:', target('field', 'part', '|part: u32,', 'u32')),
            ('= r.|part', target('field', 'part', '|part: T,', 'u32')),
            ('return r.|part +', target('field', 'part', '|part: u32,', 'u32')),
            ('return |part', target('local', 'part', 'let |part: u32', 'u32')),
            ('if tried.|error', 'uses : ?Fault'),
            ('tried.|error.code', 'uses : Fault'),
            ('tried.error.|code', target('field', 'code', '|code: u32,', 'u32')),
            ('point.|x ==', 'uses : i32'),
            ('a.|value ==', target('field', 'value', '|value: Item,', 'Item')),
            ('Parcel<Value>{ |value:', target('field', 'value', '|value: Item,', 'Value')),
            ('Parcel<u32>{ |value: Amount', target('field', 'value', '|value: Item,', 'u32')),
            ('box.|value +', target('field', 'value', '|value: Item,', 'u32')),
            ('Pair{ |a: a', target('field', 'a', '|a: u32,', 'u32')),
            ('Pair{ a: |a', target('local', 'a', 'let |a: u32', 'u32')),
            ('pair->peek().|a', target('field', 'a', '|a: u32,', 'u32')),
            ('pair.peek().|a', target('field', 'a', '|a: u32,', 'u32')),
            ('if pair.|area', target('field', 'area', '|area: ?u32', '?u32')),
            ('n: u32 = pair.|area', target('field', 'area', '|area: ?u32', 'u32')),
            ('reset(mut pair.|area', target('field', 'area', '|area: ?u32', '?u32')),
            ('lock mut work.|queue', target('field', 'queue', '|queue: std::Mutex<u32>,', 'std::Mutex<u32>')),
            ('work.|queue.*', target('field', 'queue', '|queue: std::Mutex<u32>,', 'u32')),
            ('work.|queue +', target('field', 'queue', '|queue: std::Mutex<u32>,', 'u32')),
            ('work.|queue ==', target('field', 'queue', '|queue: std::Mutex<u32>,', 'u32')),
            ('square.|side ==', f'uses field side {face}:{BASE[face].index("side:")} : u32'),
            ('point: c::|struct_point', 'uses : c::struct_point'),
            ('= |c::struct_point', target('module', 'c', 'import |c\n', '-')),
            ('= c::|struct_point', 'uses : c::struct_point'),
            ('type Amount = |u32', 'uses : u32'), ('COUNT: |usize', 'uses : usize'),
            ('extends face::|Shape', f'uses type Shape {face}:{BASE[face].index("Shape {")} : face::Shape'),
            ('|Self).label', target('type', 'Figure', 'interface |Figure', 'Figure')),
            (item, parameter('Item', item, 'declares')),
            ('if |Item:', parameter('Item', item)), ('value: |Item,', parameter('Item', item)),
            (operand, parameter('Item', operand, 'declares')),
            ('b: Parcel<|Item>', parameter('Item', operand)),
            ('fn |Parcel<Value>', target('type', 'Parcel', 'struct |Parcel<', 'Parcel<Value>')),
            (owner, parameter('Value', owner, 'declares')),
            ('own |Value)', parameter('Value', owner)), ('return Parcel<|Value>', parameter('Value', owner)),
            ('Number: std::|Integer>', 'uses : -'), ('return |Number(', parameter('Number', 'zero<|Number:')),
            ('sum(pair: [|COUNT]', count), ('[COUNT]|Amount)', amount),
            ('[0x2]|Amount', amount), ('stored: |Parcel', parcel), ('= |Parcel<Amount>', parcel),
            ('= Parcel<|Amount>', amount), ('other = |Parcel<u32>', parcel), ('|Amount(3)', amount),
            ('fn() |Amount', amount), ('= zero<|Amount>', amount),
            ('[|COUNT]Amount,', count), ('[COUNT]|Amount,', amount), (') |Amount = sum', amount),
            ('?|face::Square', target('module', 'face', 'app::|face\n', '-')),
            ('?face::|Square', f'uses type Square {face}:{BASE[face].index("Square implements")} : face::Square'),
            ('${zero<|Amount>', amount), ('${|u64(2)', 'uses : u64')]:
        got = rows.get(offset(mark))
        if got != want:
            yield f'at {mark!r}: expected {want}, got {got}'
    for mark in ['IoError.|NotFound =>', 'IoError.|NotFound)']:
        got = rows.get(offset(mark), '')
        if not re.fullmatch(r'uses variant NotFound std std/io.kova:\d+ : std::IoError', got):
            yield f'at {mark!r}: expected std::IoError.NotFound, got {got}'
    for mark in ['implements std::|Equality', 'if Item: std::|Equality', 'a: Parcel<Item: std::|Equality']:
        got = rows.get(offset(mark), '')
        if not re.fullmatch(r'uses type Equality std std/builtin.kova:\d+ : std::Equality', got):
            yield f'at {mark!r}: expected std::Equality, got {got}'

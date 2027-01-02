"""Programs for reuse.py in which a name comes to mean another thing: modules with the same names, and a C header.

`one` declares things, `two::one` things of the same names that differ, `deep` gives names to those of `one`, and `face`
builds on `deep`. Each file `src/use_*.kova` has one body that knows `face` alone. The edits change `one`, `deep` or
`c.h`; `face` is never edited.
"""
import random
import re

from feature_pairs import HELP, HELPERS, LEAF, MID, imports

# What `one` declares: the text, and others in its place.
PARTS = {
    'thing': ('pub struct Thing {\n    pub n: u32 = 1,\n    pub k8: u8 = 2,\n}\n', {
        'holds a text': 'pub struct Thing {\n    pub n: u32 = 1,\n    pub k8: u8 = 2,\n    pub label: String = "a",\n}\n',
        'holds a lock': 'pub struct Thing {\n    pub n: u32 = 1,\n    pub k8: u8 = 2,\n    pub cell: std::Mutex<u32>,\n}\n',
        'has no default': 'pub struct Thing {\n    pub n: u32,\n    pub k8: u8 = 2,\n}\n',
        'hides a field': 'pub struct Thing {\n    pub n: u32 = 1,\n    k8: u8 = 2,\n}\n',
        'has a wider field': 'pub struct Thing {\n    pub n: u64 = 1,\n    pub k8: u8 = 2,\n}\n',
        'is an export': 'pub export c struct Thing {\n    pub n: u32 = 1,\n    pub k8: u8 = 2,\n}\n',
        'is an enum': 'pub enum Thing {\n    One,\n    Two,\n}\n',
        'is an alias': 'pub struct Deed {\n    pub n: u32 = 1,\n    pub k8: u8 = 2,\n    pub all: List<u32> = List<u32>.new(),\n}\n\npub type Thing = Deed\n',
        'is hidden': 'struct Thing {\n    pub n: u32 = 1,\n    pub k8: u8 = 2,\n}\n',
        'is large': 'pub struct Thing {\n    pub n: u32 = 1,\n    pub k8: u8 = 2,\n    pub room: [90000]u8,\n}\n',
        'has its own text': 'pub struct Thing implements std::Format {\n    pub n: u32 = 1,\n    pub k8: u8 = 2,\n}\n\npub fn (t: Thing).format(out: mut String) {\n    out->append("${t.n}")\n}\n',
        'cleans up': 'pub struct Thing implements std::Cleanup {\n    pub n: u32 = 1,\n    pub k8: u8 = 2,\n}\n\npub fn (t: mut Thing)->cleanup() {\n    t.n = 0\n}\n',
        'holds a pointer': 'pub struct Thing {\n    pub n: u32 = 1,\n    pub k8: u8 = 2,\n    pub at: ?Ptr<u8> = null,\n}\n',
    }),
    'make': ('pub fn make(n: u32) u32 {\n    return n\n}\n', {
        'may give null': 'pub fn make(n: u32) ?u32 {\n    return n\n}\n',
        'may fail': 'pub fn make(n: u32) u32!Fail {\n    if n == 0 {\n        return Fail.Low\n    }\n    return n\n}\n',
        'gives a text': 'pub fn make(n: u32) String {\n    return "${n}"\n}\n',
        'gives nothing': 'pub fn make(n: u32) {\n    _ = n\n}\n',
        'takes a byte': 'pub fn make(n: u8) u32 {\n    return u32(n)\n}\n',
        'takes any': 'pub fn make<T>(xs: []T) u32 {\n    return u32(xs.len())\n}\n',
        'takes any that orders': 'pub fn make<T: std::Order>(a: T) bool {\n    return a < a\n}\n',
        'takes io': 'pub fn make(n: u32, io: std::Io) u32 {\n    debug_print(time::sleep(1s, io).error == null)\n    return n\n}\n',
        'is hidden': 'fn make(n: u32) u32 {\n    return n\n}\n\npub fn other() u32 {\n    return make(1)\n}\n',
        'is an iterator': 'pub iterator make(n: u32) u32 {\n    yield n\n}\n',
        'is an export': 'pub export c fn app_make(n: u32) u32 {\n    return n\n}\n',
        'is gone': '',
    }),
    'wide': ('pub const WIDE_OF: usize = 4\n', {
        'is less': 'pub const WIDE_OF: usize = 2\n', 'is zero': 'pub const WIDE_OF: usize = 0\n', 'is much': 'pub const WIDE_OF: usize = 300\n', 'is a byte': 'pub const WIDE_OF: u8 = 4\n',
        'is a text': 'pub const WIDE_OF: String = "abcd"\n', 'is hidden': 'const WIDE_OF: usize = 4\n', 'is an export': 'pub export c const APP_WIDE: u32 = 4\n\npub const WIDE_OF: usize = usize(APP_WIDE)\n',
        'is gone': '', 'comes of another': 'const REST_OF: usize = 9\n\npub const WIDE_OF: usize = REST_OF - 4\n',
    }),
    'fail': ('pub enum Fail implements std::Error {\n    Low,\n    High,\n}\n', {
        'has one more': 'pub enum Fail implements std::Error {\n    Low,\n    High,\n    Mid,\n}\n', 'has one less': 'pub enum Fail implements std::Error {\n    Low,\n}\n',
        'has a payload': 'pub enum Fail implements std::Error {\n    Low,\n    High {\n        at: u32,\n    },\n}\n', 'has an owner': 'pub enum Fail implements std::Error {\n    Low,\n    High {\n        at: String,\n    },\n}\n',
        'is no error': 'pub enum Fail {\n    Low,\n    High,\n}\n', 'is a struct': 'pub struct Fail implements std::Error {\n    pub at: u32 = 1,\n}\n', 'is of std': 'pub type Fail = std::IoError\n', 'compares': 'pub enum Fail implements std::Error, std::Equality {\n    Low,\n    High,\n}\n',
    }),
    'look': ('pub interface Look {\n    fn (x: Self).see() u32\n}\n', {
        'asks one more': 'pub interface Look {\n    fn (x: Self).see() u32\n    fn (x: Self).far() u32\n}\n', 'gives a view': 'pub interface Look {\n    fn (x: Self).see() String in x\n}\n', 'writes': 'pub interface Look {\n    fn (x: mut Self)->see() u32\n}\n',
        'crosses threads': 'pub interface Look extends std::AnyThread {\n    fn (x: Self).see() u32\n}\n', 'is hidden': 'interface Look {\n    fn (x: Self).see() u32\n}\n', 'is the one of std': 'pub type Look = std::Format\n',
    }),
    'act': ('pub type Act = fn(u32) u32\n', {
        'takes a text': 'pub type Act = fn(String) u32\n', 'gives null': 'pub type Act = fn(u32) ?u32\n', 'may be null': 'pub type Act = ?fn(u32) u32\n', 'may fail': 'pub type Act = fn(u32) u32!Fail\n', 'is for C': 'pub type Act = c fn(u32) u32\n', 'is a number': 'pub type Act = u32\n', 'writes': 'pub type Act = fn(mut u32)\n',
    }),
    'lanes': ('pub type Lanes = u32x4\n', {
        'are bytes': 'pub type Lanes = u8x16\n', 'are floats': 'pub type Lanes = f32x4\n', 'are eight': 'pub type Lanes = u32x8\n', 'are an array': 'pub type Lanes = [4]u32\n', 'are a mask': 'pub type Lanes = mask32x4\n', 'are signed': 'pub type Lanes = i32x4\n',
    }),
    'each': ('pub iterator each(n: u32) u32 {\n    for i in 0..<n {\n        yield i\n    }\n}\n', {
        'gives texts': 'pub iterator each(n: u32) String {\n    for i in 0..<n {\n        yield "${i}"\n    }\n}\n', 'gives things': 'pub iterator each(n: u32) Thing {\n    for _ in 0..<n {\n        yield Thing{ .. }\n    }\n}\n', 'is a function': 'pub fn each(n: u32) List<u32> {\n    return [n]\n}\n', 'may give null': 'pub iterator each(n: u32) ?u32 {\n    yield n\n}\n',
    }),
}
# `two::one`: which of the others it has.
TWO = {'thing': 'holds a text', 'make': 'may give null', 'wide': 'is less', 'fail': 'has one more', 'look': 'crosses threads', 'act': 'gives null', 'lanes': 'are eight', 'each': 'gives texts'}
ONE = {name: None for name in PARTS}

HEADER = """#include <stdint.h>
#include <stddef.h>
typedef uint32_t num_t;
typedef struct pair { int32_t left; uint8_t right; } pair;
typedef struct node { struct node *next; int32_t v; } node;
#define LIMIT_OF 8
enum shade { SHADE_LIGHT, SHADE_DARK };
static inline uint32_t twice(uint32_t n) { return n * 2; }
static inline uint32_t deep_in(const pair *p) { return (uint32_t)p->left; }
"""
HEADERS = {
    'num_t is less': ('uint32_t num_t', 'uint8_t num_t'), 'num_t is signed': ('uint32_t num_t', 'int32_t num_t'), 'num_t is a pointer': ('uint32_t num_t', 'void *num_t'), 'num_t is a float': ('uint32_t num_t', 'double num_t'), 'num_t is a struct': ('uint32_t num_t', 'struct { int a; } num_t'), 'num_t is gone': ('typedef uint32_t num_t;\n', ''),
    'a field is wider': ('int32_t left', 'int64_t left'), 'a field is gone': (' uint8_t right;', ''), 'a field points': ('uint8_t right', 'uint8_t *right'), 'a field is an array': ('uint8_t right', 'uint8_t right[90000]'), 'pair is a union': ('typedef struct pair', 'typedef union pair'), 'pair is opaque': ('typedef struct pair { int32_t left; uint8_t right; } pair;', 'typedef struct pair pair;'), 'pair is packed': ('uint8_t right; } pair', 'uint8_t right; } __attribute__((packed)) pair'),
    'the limit is less': ('LIMIT_OF 8', 'LIMIT_OF 2'), 'the limit is much': ('LIMIT_OF 8', 'LIMIT_OF 70000'), 'the limit is a text': ('LIMIT_OF 8', 'LIMIT_OF "8"'), 'the limit is below': ('LIMIT_OF 8', 'LIMIT_OF -8'), 'the limit is gone': ('#define LIMIT_OF 8\n', ''),
    'twice takes a byte': ('twice(uint32_t n)', 'twice(uint8_t n)'), 'twice writes': ('twice(uint32_t n) { return n * 2; }', 'twice(uint32_t *n) { return *n; }'), 'twice gives nothing': ('uint32_t twice(uint32_t n) { return n * 2; }', 'void twice(uint32_t n) { (void)n; }'), 'twice is a macro': ('static inline uint32_t twice(uint32_t n) { return n * 2; }', '#define twice(n) ((n) * 2)'),
    'deep_in writes': ('const pair *p', 'pair *p'), 'a shade less': (', SHADE_DARK', ''),
}

# `deep` gives the things of `one` names of its own.
DEEP = """import app::one

pub type Goods = one::Thing
pub type Trouble = one::Fail
pub type Deed = one::Act
pub type Row = one::Lanes

pub const LONG_OF: usize = one::WIDE_OF + 1

pub interface Peek extends one::Look {
    fn (x: Self).near() u32
}

pub fn given(n: u32) u32 {
    return one::make(n)
}

pub fn spread<T>(xs: []T) u32 {
    var n = one::make(1)
    for _ in xs {
        n += 1
    }
    return n
}

pub fn made<T: one::Look>(x: T, y: T) u32 {
    return x.see() + y.see()
}

pub iterator steps(n: u32) u32 {
    for x in one::each(n) {
        yield x
    }
}
"""
DEEP_EDITS = {
    'it imports the other': ('import app::one\n', 'import app::two::one\n'),
    'it imports neither': ('import app::one\n', ''),
    'goods are of the other': ('import app::one\n\npub type Goods = one::Thing', 'import app::one\nimport app::two::one as other\n\npub type Goods = other::Thing'),
    'trouble is of the other': ('import app::one\n\npub type Goods = one::Thing\npub type Trouble = one::Fail', 'import app::one\nimport app::two::one as other\n\npub type Goods = one::Thing\npub type Trouble = other::Fail'),
    'goods are a list': ('pub type Goods = one::Thing', 'pub type Goods = List<one::Thing>'), 'goods may be null': ('pub type Goods = one::Thing', 'pub type Goods = ?one::Thing'), 'goods are a struct here': ('pub type Goods = one::Thing', 'pub struct Goods {\n    pub it: one::Thing,\n    pub n: u32 = 1,\n    pub k8: u8 = 1,\n}\n'),
    'goods are hidden': ('pub type Goods', 'type Goods'), 'the length is hidden': ('pub const LONG_OF', 'const LONG_OF'), 'the length is less': ('WIDE_OF + 1', 'WIDE_OF - 3'), 'the length is a byte': ('LONG_OF: usize = one::WIDE_OF + 1', 'LONG_OF: u8 = 5'),
    'peek stands alone': ('Peek extends one::Look', 'Peek'), 'peek extends a clone': ('Peek extends one::Look', 'Peek extends one::Look, std::AnyThread'),
    'spread asks an order': ('spread<T>(', 'spread<T: std::Order>('), 'made asks nothing': ('made<T: one::Look>(x: T, y: T) u32 {\n    return x.see() + y.see()', 'made<T>(_: T, _: T) u32 {\n    return 1'),
    'steps give texts': ('n: u32) u32 {\n    for x in one::each(n) {\n        yield x', 'n: u32) String {\n    for x in one::each(n) {\n        yield "${x}"'), 'given may be null': ('given(n: u32) u32', 'given(n: u32) ?u32'),
}

FACE = """import app::deep

pub const ROOM_OF: usize = deep::LONG_OF

pub struct Deck {
    pub goods: deep::Goods,
    pub many: List<deep::Goods>,
    pub by_name: Map<String, deep::Goods>,
    pub act: deep::Deed,
    pub room: [ROOM_OF]u8,
    pub wait: usize = deep::LONG_OF,
}

pub enum Hand {
    Empty,
    Full {
        goods: deep::Goods,
        why: deep::Trouble,
    },
}

pub struct Tub<T> {
    pub it: T,
    pub more: ?deep::Goods = null,
}

pub struct Seen implements deep::Peek {
    pub n: u32,
}

pub fn (s: Seen).near() u32 {
    return s.n
}

pub fn (s: Seen).see() u32 {
    return s.n
}

pub fn (d: Deck).ask(n: u32) u32!deep::Trouble {
    if usize(n) == d.many.len() {
        return deep::Trouble.Low
    }
    return n
}

pub fn (d: Deck).goods_of() deep::Goods in d {
    return d.goods
}

pub fn (d: mut Deck)->pull() ?deep::Goods {
    return d.many->pop()
}

pub fn row(n: u32) deep::Row {
    return deep::Row.filled(n)
}

pub fn count<T>(xs: []T) u32 {
    return deep::spread(xs)
}

pub fn grow(n: u32) u32 {
    return deep::given(n)
}

pub const TABLE_OF: [2]usize = [deep::LONG_OF, 7]
"""
HEAD_USES = {
    'reads': 'd: face::Deck @ note(d.goods.n)', 'reads a byte': 'd: face::Deck @ note(u32(d.goods.k8))', 'reads through a view': 'd: face::Deck @ note(d.goods_of().n)', 'names a view, then writes': 'd: mut face::Deck @ let v = d.goods\nd.goods.n = 5\nnote(v.n)', 'keeps one': 'd: face::Deck @ var all = List<deep::Goods>.new()\nall->push(d.goods)\nnote(u32(all.len()))',
    'copies': 'd: face::Deck @ var c = d.goods\nc.n += 1\nnote(c.n)', 'clones': 'd: face::Deck @ take(d.goods)', 'clones the deck': 'd: face::Deck @ take(d.clone())', 'clones a hand': 'h: face::Hand @ take(h)', 'shows': 'd: face::Deck @ text("${d.goods}")', 'shows the deck': 'd: face::Deck @ text("${d}")', 'shows a hand': 'h: face::Hand @ text("${h:?}")',
    'crosses': 'd: face::Deck @ cross(d, d)', 'crosses a hand': 'h: face::Hand @ cross(h, h)', 'spawns': 'd: face::Deck, io: std::Io @ taskgroup (io) {\n    spawn cross(d, d)\n}', 'pulls': 'd: mut face::Deck @ let x = d->pull()\nif x != null {\n    note(x.n)\n}', 'pulls in a loop': 'd: mut face::Deck @ for let x = d->pull() {\n    note(x.n)\n}', 'loops': 'd: face::Deck @ for x in d.many {\n    note(x.n)\n}', 'loops over names': 'd: face::Deck @ for e in d.by_name.entries() {\n    note(e.value.n)\n}',
    'makes a box': ' @ let b = face::Tub<u32>{ it: 1, .. }\nnote(b.it)', 'makes a box of goods': 'd: face::Deck @ let b = face::Tub<face::Seen>{ it: face::Seen{ n: 1 }, more: d.goods }\nnote(b.it.n)', 'matches a hand': 'h: face::Hand @ match h {\n    face::Hand.Empty => {}\n    face::Hand.Full => note(h.goods.n)\n}',
    'matches a trouble': 'd: face::Deck @ let r = d.ask(1)\nif r.error != null {\n    match r.error {\n        deep::Trouble.Low => note(1)\n        deep::Trouble.High => note(2)\n    }\n}', 'matches it with a rest': 'd: face::Deck @ let r = d.ask(1)\nif r.error != null {\n    match r.error {\n        deep::Trouble.Low => note(1)\n        _ => note(2)\n    }\n}', 'shows a trouble': 'd: face::Deck @ let r = d.ask(1)\nif r.error != null {\n    text("${r.error}")\n}', 'compares a trouble': 'd: face::Deck @ let r = d.ask(1)\nif r.error == deep::Trouble.Low {\n    note(1)\n}',
    'calls its act': 'd: face::Deck @ let f = d.act\nnote(f(1))', 'calls its act where it is': 'd: face::Deck @ note((d.act)(1))', 'passes its act': 'd: face::Deck @ note(run(d.act))', 'gives an act': 'd: mut face::Deck @ d.act = face::grow', 'indexes the room': 'd: face::Deck @ note(u32(d.room[4]))', 'slices the room': 'd: face::Deck @ sink(d.room[1..<4], d.room[1..<4])', 'fills the room': 'd: mut face::Deck @ d.room = [1, 2, 3, 4, 5]',
    'waits': 'd: face::Deck @ let w = d.wait\ntext("${d.goods.n:>w$}")', 'indexes by the table': ' @ let xs: [6]u8 = [1, 2, 3, 4, 5, 6]\nnote(u32(xs[face::TABLE_OF[0]]))', 'indexes by the length': ' @ let xs: [6]u8 = [1, 2, 3, 4, 5, 6]\nnote(u32(xs[deep::LONG_OF]))', 'has an array of the length': ' @ let xs = [XS_OF]u8.filled(1)\nnote(u32(xs[3]))', 'gives a literal the length': ' @ let xs: [XS_OF]u8 = [1, 2, 3, 4, 5]\nnote(u32(xs[3]))', 'makes a byte of the length': ' @ note(u32(u8(deep::LONG_OF)))', 'shifts by the length': ' @ note(u32(1) << u32(deep::LONG_OF))', 'divides by the length': ' @ note(u32(100 / deep::LONG_OF))', 'shows the length': ' @ text("${deep::LONG_OF:>4}")', 'shows a width': 'd: face::Deck @ let w = deep::LONG_OF\ntext("${d.goods.k8:>w$}")',
    'reads a lane': ' @ note(u32(face::row(1).max()))', 'adds lanes': ' @ let a = face::row(1)\nnote(u32((a +% a).max()))', 'sums lanes': ' @ note(u32(face::row(1).sum()))', 'loads lanes': ' @ note(deep::Row.load([1, 2, 3, 4]).max())', 'compares lanes': ' @ let a = face::row(1)\nif (a > a).any() {\n    note(1)\n}', 'stores lanes': ' @ var xs: [4]u32 = [0, 0, 0, 0]\nface::row(1).store(mut xs)\nnote(xs[0])', 'selects lanes': ' @ let a = face::row(1)\nlet m: mask32x4 = a > a\nnote(m.select(a, a).max())',
    'counts': 'xs: []u64 @ note(face::count(xs))', 'counts texts': ' @ note(face::count(["a"]))', 'counts goods': 'd: face::Deck @ note(face::count(d.many))', 'grows': ' @ note(face::grow(1))', 'steps': ' @ for x in deep::steps(3) {\n    note(x)\n}', 'is made': 's: face::Seen @ note(deep::made(s, s))', 'peeks': 's: deep::Peek @ note(s.see() + s.near())', 'peeks at one': 's: face::Seen @ let p: deep::Peek = s\nnote(p.near())', 'spawns a peek': 's: deep::Peek, io: std::Io @ taskgroup (io) {\n    spawn s.near()\n}', 'locks goods': 'd: face::Deck @ let m = std::Mutex<deep::Goods>.new(d.goods)\nlock m {\n    note(m.n)\n}',
    'writes goods': ' @ let g = deep::Goods{ n: 1, .. }\nnote(g.n)', 'writes goods of nothing': ' @ let g = deep::Goods{ .. }\nnote(g.n)', 'takes the address': 'd: mut face::Deck @ sink(ptr::of(mut d.goods), ptr::of(mut d.goods))', 'takes it from the deck': 'd: own face::Deck @ take(own d.goods)', 'takes the deck': 'd: own face::Deck @ take(own d)', 'compares goods': 'd: face::Deck @ if d.goods == d.goods {\n    note(1)\n}',
}
# With things of C behind them.
C_DEEP = """import c

pub const CAP_OF: usize = c::LIMIT_OF

pub struct Cell {
    pub two: c::pair,
    pub num: c::num_t,
}

pub fn Cell.new() Cell {
    return Cell{ two: c::pair.zero(), num: 1 }
}

#c(never_blocks)
pub fn double(n: u32) u32 {
    return c::twice(n)
}

#c(never_blocks)
pub fn left_of(p: c::pair) u32 {
    return c::deep_in(p)
}

#c(never_blocks)
pub fn both<T>(_: []T, p: c::pair) u32 {
    return c::twice(1) + c::deep_in(p)
}
"""
C_FACE = """import c
import app::deep

pub const ROOM_OF: usize = deep::CAP_OF

pub struct Deck {
    pub num: c::num_t,
    pub two: c::pair,
    pub room: [ROOM_OF]u8,
}

pub struct Hold {
    pub cell: deep::Cell,
    pub all: List<c::pair>,
}

pub fn (h: Hold).pair_of() c::pair in h {
    return h.cell.two
}

pub fn twin(n: u32) u32 {
    return deep::double(n)
}
"""
C_USES = {
    'reads a number': 'd: face::Deck @ note(d.num)', 'adds to it': 'd: face::Deck @ note(d.num + 1)', 'writes it': 'd: mut face::Deck @ d.num = 300', 'gives it a name': 'd: face::Deck @ let n: u32 = d.num\nnote(n)', 'shows it': 'd: face::Deck @ text("${d.num:x}")', 'compares it': 'd: face::Deck @ if d.num == 0 {\n    note(1)\n}', 'converts it': 'd: face::Deck @ note(u32(d.two.left))', 'reads a field': 'd: face::Deck @ note(u32(d.two.right))', 'writes a field': 'd: mut face::Deck @ d.two.right = 200', 'reads by a view': 'h: face::Hold @ note(u32(h.pair_of().right))', 'widens a field': 'd: face::Deck @ let n: i64 = d.two.left\nsink(n, n)',
    'clones': 'd: face::Deck @ take(d.clone())', 'keeps': 'd: face::Deck @ let e = d\nsink(e, e)', 'keeps a copy': 'd: face::Deck @ var e = d.two\ne.left = 1\nsink(e, e)', 'crosses': 'd: face::Deck @ cross(d, d)', 'crosses a hold': 'h: face::Hold @ cross(h, h)', 'crosses a pair': 'h: face::Hold @ cross(h.pair_of(), h.pair_of())', 'loops': 'h: face::Hold @ for x in h.all {\n    note(u32(x.right))\n}', 'makes one': ' @ let t = c::pair.zero()\nnote(u32(t.right))', 'makes a cell': ' @ let c = deep::Cell.new()\nnote(u32(c.two.right))',
    'indexes the room': 'd: face::Deck @ note(u32(d.room[7]))', 'indexes by the cap': ' @ let xs: [9]u8 = [9]u8.filled(1)\nnote(u32(xs[deep::CAP_OF]))', 'makes a byte of the cap': ' @ note(u32(u8(deep::CAP_OF)))', 'shifts by the cap': ' @ note(u32(1) << u32(deep::CAP_OF))', 'doubles': ' @ note(face::twin(2))', 'counts both': 'd: face::Deck @ note(deep::both(d.room, d.two))', 'counts both of texts': 'd: face::Deck @ note(deep::both(["a"], d.two))', 'takes the left': 'd: face::Deck @ note(deep::left_of(d.two))',
    'spawns': 'd: face::Deck, io: std::Io @ taskgroup (io) {\n    spawn cross(d, d)\n}', 'spawns with the left': 'd: face::Deck, io: std::Io @ taskgroup (io) {\n    spawn deep::left_of(d.two)\n}', 'an address': 'd: mut face::Deck @ sink(ptr::of(mut d.two.left), ptr::of(mut d.two.left))', 'an address in a cell': 'h: mut face::Hold @ sink(ptr::of(mut h.cell.two), ptr::of(mut h.cell.two))', 'locks': 'd: face::Deck @ let m = std::Mutex<c::pair>.new(d.two)\nlock m {\n    note(u32(m.right))\n}', 'shows a pair': 'd: face::Deck @ text("${d.two}")', 'goes on': 'x: c::node @ sink(x.v, x.v)', 'takes a hold': 'h: own face::Hold @ take(own h.cell)', 'compares pairs': 'd: face::Deck @ if d.num < 5 && d.two.left > -1 {\n    note(1)\n}',
}


def one(of):
    body = '\n'.join(PARTS[name][1][what] if what else PARTS[name][0] for name, what in of.items() if (PARTS[name][1][what] if what else PARTS[name][0]))
    return ('import std\n' if 'std::' in body else '') + ('import std::time\n' if 'time::' in body else '') + '\n' + body


def body_of(at, text, modules, test):
    given, _, body = text.partition(' @ ')
    known = modules | {'help': 'app::help', 'c': 'c', 'ptr': 'std::ptr', 'std': 'std'}
    # The helpers of feature_pairs.py, in a module of their own.
    body = re.sub(r'\b(note|text|take|sink|cross|run)\(', r'help::\1(', body)
    xs = 'XS_OF' in body
    body = body.replace('XS_OF', f'XS_{at}_OF')
    found = sorted({known[m] for m in re.findall(r'\b(\w+)::', given + ' ' + body + (' deep::' if xs else '')) if m in known})
    head = ('const XS_OF: usize = deep::LONG_OF\n\n'.replace('XS_OF', f'XS_{at}_OF') if xs else '') + f'pub fn use_{at}({given}) {{\n{body}\n}}\n'
    if test and not given:
        head = ('const XS_OF: usize = deep::LONG_OF\n\n'.replace('XS_OF', f'XS_{at}_OF') if xs else '') + f'test "use {at}" {{\n{body}\n}}\n'
    return ''.join(f'import {m}\n' for m in found) + '\n' + head


def program(c=False, test=False):
    """The files, and (what, path, text) for each edit."""
    helpers = re.sub(r'pub fn run\(.*?\n}\n', '', HELPERS, flags=re.S) + '\npub fn run(f: fn(u32) u32) u32 {\n    return f(1)\n}\n'
    modules = {'face': 'app::face', 'deep': 'app::deep'}
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n', 'src/help/help.kova': helpers}
    if c:
        files |= {'c.h': HEADER, 'src/deep/deep.kova': C_DEEP, 'src/face/face.kova': C_FACE}
        changes = [(f'c.h: {what}', 'c.h', HEADER.replace(old, new)) for what, (old, new) in HEADERS.items()]
        assert all(text != HEADER for _, _, text in changes)
    else:
        files |= {'src/one/one.kova': one(ONE), 'src/two/one/one.kova': one(TWO), 'src/deep/deep.kova': DEEP, 'src/face/face.kova': FACE}
        changes = [(f'one: {name} {what}', 'src/one/one.kova', one(ONE | {name: what})) for name, (_, others) in PARTS.items() for what in others]
        for what, (old, new) in DEEP_EDITS.items():
            assert old in DEEP, what
            changes.append((f'deep: {what}', 'src/deep/deep.kova', DEEP.replace(old, new)))
    for at, text in enumerate((C_USES if c else HEAD_USES).values()):
        files[f'src/uses/use_{at}{".test" if test else ""}.kova'] = body_of(at, text, modules, test)
    return files, changes


def turns(c, rng, n):
    """(what, files) after each of `n` edits in turn, one or two things of the text changed or put back at a time."""
    of, deep, header = dict(ONE), None, None
    for _ in range(n):
        told = []
        for _ in range(rng.choice((1, 1, 2))):
            if c:
                header = rng.choice((None, *HEADERS)) if header is None or rng.random() < 0.5 else None
                told.append(f'c.h: {header}')
            elif rng.random() < 0.3:
                deep = None if deep else rng.choice(list(DEEP_EDITS))
                told.append(f'deep: {deep}')
            else:
                name = rng.choice(list(PARTS))
                of[name] = None if of[name] and rng.random() < 0.7 else rng.choice(list(PARTS[name][1]))
                told.append(f'one: {name} {of[name]}')
        yield ', '.join(told), {'c.h': HEADER.replace(*HEADERS[header]) if header else HEADER} if c else {
            'src/one/one.kova': one(of), 'src/deep/deep.kova': DEEP.replace(*DEEP_EDITS[deep]) if deep else DEEP}


# Bodies and heads in which a word means something that is theirs: the word, and its file. A declaration of that name in
# another file of the module may be what the word means then, or be in its way.
OWN_NAMES = {
    'a name': ('wa', 'pub fn use_{}() u32 {{\n    let wa: u32 = 1\n    return wa\n}}\n'), 'a var': ('wb', 'pub fn use_{}() u32 {{\n    var wb: u32 = 1\n    wb += 1\n    return wb\n}}\n'), 'a parameter': ('wc', 'pub fn use_{}(wc: u32) u32 {{\n    return wc\n}}\n'), 'a loop': ('wd', 'pub fn use_{}(xs: []u32) {{\n    for wd in xs {{\n        note(wd)\n    }}\n}}\n'),
    'an index': ('we', 'pub fn use_{}(xs: []u32) {{\n    for we, x in xs {{\n        note(x + u32(we))\n    }}\n}}\n'), 'a range': ('wf', 'pub fn use_{}() {{\n    for wf in 0..<3 {{\n        sink(wf, wf)\n    }}\n}}\n'), 'a parameter of a closure': ('wg', 'pub fn use_{}() u32 {{\n    return apply(1, 2, fn(wg: u32) u32 {{\n        return wg\n    }})\n}}\n'),
    'a name in a closure': ('wh', 'pub fn use_{}() u32 {{\n    return run(fn() u32 {{\n        let wh: u32 = 1\n        return wh\n    }})\n}}\n'), 'a receiver': ('wi', 'pub struct Has{0} {{\n    pub n: u32,\n}}\n\npub fn (wi: Has{0}).get() u32 {{\n    return wi.n\n}}\n'), 'a field': ('wj', 'pub struct Has{0} {{\n    pub wj: u32,\n}}\n\npub fn (h: Has{0}).get() u32 {{\n    return h.wj\n}}\n\npub fn use_{0}() Has{0} {{\n    return Has{0}{{ wj: 1 }}\n}}\n'),
    'a function of a type': ('wk', 'pub struct Has{0} {{\n    pub n: u32,\n}}\n\npub fn (h: Has{0}).wk() u32 {{\n    return h.n\n}}\n\npub fn use_{0}(xs: []Has{0}) u32 {{\n    return xs[0].wk()\n}}\n'), 'a function that a type calls': ('wl', 'pub struct Has{0} {{\n    pub n: u32,\n}}\n\npub fn Has{0}.wl() Has{0} {{\n    return Has{0}{{ n: 1 }}\n}}\n\npub fn use_{0}() u32 {{\n    return Has{0}.wl().n\n}}\n'),
    'a module': ('json', 'import std::json\n\npub fn use_{}(s: String) bool {{\n    return json::parse(s).error == null\n}}\n'), 'a module whose name a function has': ('mem', 'import std::mem\n\npub fn use_{}(a: mut u32) u32 {{\n    return mem::replace(mut a, 1)\n}}\n'), 'std': ('std', 'import std\n\npub fn use_{}(d: std::Duration) bool {{\n    return d == d\n}}\n'), 'a parameter of an interface': ('wm', 'pub interface Has{} {{\n    fn (x: Self).get(wm: u32) u32\n}}\n'),
    'a name in a text': ('wn', 'pub fn use_{}() String {{\n    let wn: usize = 4\n    return "${{1:>wn$}}"\n}}\n'), 'a name of a loop of values': ('wo', 'pub fn use_{}(xs: mut List<u32>) {{\n    for let wo = xs->pop() {{\n        note(wo)\n    }}\n}}\n'), 'a name in a match': ('wp', 'pub fn use_{}(n: ?u32) u32 {{\n    let wp = n\n    if wp == null {{\n        return 0\n    }}\n    return wp\n}}\n'), 'a parameter of a generic body': ('wq', 'pub fn use_{}<T>(wq: T, _: T) T in wq {{\n    return wq\n}}\n'),
    'a parameter of an operator': ('wr', 'pub struct Has{0} {{\n    pub n: u32,\n}}\n\npub fn (a: Has{0}) + (wr: Has{0}) u32 {{\n    return a.n + wr.n\n}}\n'), 'a parameter of an iterator': ('ws', 'pub iterator use_{}(ws: u32) u32 {{\n    yield ws\n}}\n'), 'a place of a lock': ('wt', 'import std\n\npub fn use_{}() {{\n    let wt = std::Mutex<u32>.new(1)\n    lock wt {{\n        note(wt)\n    }}\n}}\n'), 'a place of a task': ('wu', 'import std\n\npub fn use_{}(io: std::Io) u32 {{\n    let wu: u32\n    taskgroup (io) {{\n        wu = spawn many_of([1])\n    }}\n    return wu\n}}\n\npub fn many_of(xs: []u32) u32 {{\n    return u32(xs.len())\n}}\n'),
    'an argument by a name of the callee': ('_x', None),
    'a type parameter': ('Tpa', 'pub fn use_{}<Tpa>(a: Tpa, _: Tpa) Tpa in a {{\n    return a\n}}\n'), 'a type parameter of a type': ('Tpb', 'pub struct Has{}<Tpb> {{\n    pub it: Tpb,\n    pub two: Tpb,\n}}\n'), 'a variant': ('Vara', 'pub enum Has{0} {{\n    Vara,\n    Other,\n}}\n\npub fn use_{0}() Has{0} {{\n    return Has{0}.Vara\n}}\n\npub fn (h: Has{0}).get() u32 {{\n    match h {{\n        Has{0}.Vara => return 1\n        Has{0}.Other => return 2\n    }}\n}}\n'),
    'a type of std': ('Duration', 'import std\n\npub fn use_{}(d: std::Duration) bool {{\n    return d == 1s\n}}\n'), 'a type of the language': ('List', 'pub fn use_{}() usize {{\n    let xs: List<u32> = [1]\n    return xs.len()\n}}\n'), 'a map': ('Map', 'pub fn use_{}(m: Map<String, u32>) usize {{\n    return m.len()\n}}\n'), 'a pointer': ('Ptr', 'import std::ptr\n\npub fn use_{}(p: Ptr<u8>) u8 {{\n    return ptr::read(p)\n}}\n'), 'a number': ('u32', 'pub fn use_{}(n: u8) u32 {{\n    return u32(n)\n}}\n'), 'lanes': ('u8x16', 'pub fn use_{}() u8x16 {{\n    return u8x16.filled(1)\n}}\n'), 'a text': ('String', 'pub fn use_{}() String {{\n    return "a"\n}}\n'), 'Self': ('Self', 'pub interface Has{} {{\n    fn Self.make() Self\n}}\n'),
    'a call of a check': ('debug_print', 'pub fn use_{}(n: u32) {{\n    debug_print(n)\n}}\n'), 'a stop': ('panic', 'pub fn use_{}(n: u32) u32 {{\n    if n == 0 {{\n        panic("none")\n    }}\n    return n\n}}\n'), 'the package': ('app', 'pub fn use_{}() u32 {{\n    return 1\n}}\n'), 'an interface of the language': ('Equality', 'import std\n\npub struct Has{} implements std::Equality {{\n    pub n: u32,\n}}\n'),
    'a name behind an underscore': ('_wv', 'pub fn use_{}(_: u32) {{}}\n'), 'a test': ('waa', None), 'a name that a type is given': ('Core', 'pub fn use_{}(c: Core) u32 {{\n    let d = c\n    note(d.n)\n    return d.n\n}}\n\npub struct Core {{\n    pub n: u32,\n    pub m: List<u32>,\n}}\n'),
}
NEW = {
    'a function': 'pub fn NAME() u32 {\n    return 1\n}\n', 'a function of one': 'fn NAME(n: u32) u32 {\n    return n\n}\n', 'a constant': 'pub const NAME: u32 = 1\n', 'a struct': 'pub struct NAME {\n    pub n: u32,\n}\n', 'an enum': 'pub enum NAME {\n    One,\n}\n', 'an interface': 'pub interface NAME {\n    fn (x: Self).one() u32\n}\n',
    'an alias': 'pub type NAME = u64\n', 'an iterator': 'pub iterator NAME() u32 {\n    yield 1\n}\n', 'an export': 'export c fn NAME(n: u32) u32 {\n    return n\n}\n', 'a type with a parameter': 'pub struct NAME<T> {\n    pub n: T,\n}\n', 'a function with a parameter': 'pub fn NAME<T>(a: []T) u32 {\n    return u32(a.len())\n}\n', 'a function type': 'pub type NAME = fn(u32) u32\n',
}


def new_names():
    """The files, and (what, path, text) for an edit that declares each of the names in each way."""
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n', HELP: HELPERS, 'src/leaf.kova': 'pub fn spare() u32 {\n    return 1\n}\n'}
    for at, (_, text) in enumerate(OWN_NAMES.values()):
        if text:
            files[f'src/use_{at}.kova'] = text.format(at)
    changes = []
    for what, (name, text) in OWN_NAMES.items():
        for kind, new in NEW.items():
            type_like = kind in ('a struct', 'an enum', 'an interface', 'an alias', 'a type with a parameter', 'a function type')
            if text and name[0].isupper() != type_like and name not in ('u32', 'u8x16', 'app', 'std', 'json'):
                continue
            if text:
                changes.append((f'{kind} has the name of {what}', 'src/leaf.kova', files['src/leaf.kova'] + '\n' + new.replace('NAME', name)))
        for kind in ('a function', 'a struct', 'a constant'):
            if text:
                changes.append((f'{kind} of a test file has the name of {what}', 'src/leaf.test.kova', NEW[kind].replace('pub ', '').replace('NAME', name)))
        if text:
            changes.append((f'a module has the name of {what}', f'src/{name.lower()}/it.kova', 'pub fn one() u32 {\n    return 1\n}\n'))
    return files, changes


# Why a body may have what a warning would else speak of: something in `leaf` or `mid` asks for it. (path, text), and edits.
REASON_LEAF = """import std
import std::time

pub interface Base {
    fn (x: mut Self)->put(n: u32, more: u32) u32
    fn (x: Self).see(n: u32) u32
}

pub struct Item implements std::Cleanup {
    pub n: u32,
}

pub fn (i: mut Item)->cleanup() {
    i.n = 0
}

pub enum Kind {
    One,
    Two,
    Three,
}

pub enum Fault implements std::Error {
    Low,
    High,
}

pub fn calls_all() u32 {
    return quiet_fn(1) + twice(value_fn) + u32(QUIET_LEN) + QuietType{ n: 1 }.n + u32([LEN_OF]u8.filled(0)[0])
}

pub fn twice(f: fn(u32) u32) u32 {
    return f(1) + f(2)
}

pub fn works(cpu: std::Cpu) usize {
    return cpu.parallelism()
}

pub fn waits(io: std::Io) {
    debug_print(time::sleep(1s, io).error == null)
}

pub fn spins(io: std::Io) usize {
    let cpu = io.cpu()
    waits(io)
    return works(cpu)
}

pub fn takes(_: fn(std::Io) usize) {}

pub fn gives_all() {
    takes(value_io_fn)
}

pub fn (x: mut Item)->writes() {
    x.n += 1
}

pub fn (x: own Item).keeps() u32 {
    return (own x).keeps_on()
}

pub fn (x: own Item).keeps_on() u32 {
    let y = own x
    return y.n
}
"""
REASON_MID = """import std

pub interface Middle extends Base {
    fn (x: Self).far() u32
}

pub type Other = Item

pub struct Holder {
    pub it: Item,
}

pub type Asks = Middle

pub fn passes_cpu(io: std::Io) usize {
    let cpu = io.cpu()
    waits(io)
    return works(cpu)
}

pub struct Full {
    pub kind: Kind,
}

pub struct Crate<T> {
    pub all: List<T> = List<T>.new(),
    pub n: u32 = 0,
}

pub fn (f: Full).fault() u32!Fault {
    if f.kind == null {
        return Fault.Low
    }
    return 1
}
""".replace("    if f.kind == null {\n        return Fault.Low\n    }\n    return 1\n", "    match f.kind {\n        Kind.One => return Fault.Low\n        _ => return 1\n    }\n")
IMPLEMENTS = 'pub struct {0} implements {1} {{\n    pub n: u32,\n}}\n\npub fn (x: mut {0})->put(n: u32, _: u32) u32 {{\n    return n\n}}\n\npub fn (_: {0}).see(_: u32) u32 {{\n    return 1\n}}\n\npub fn (_: {0}).far() u32 {{\n    return 1\n}}\n'
REASONS = {
    'implements': IMPLEMENTS.replace('(x: mut {0})', '(_: mut {0})').format('ImpA', 'Base').replace('pub fn (_: ImpA).far() u32 {\n    return 1\n}\n', ''), 'implements further up': IMPLEMENTS.replace('(x: mut {0})', '(_: mut {0})').format('ImpB', 'Middle'), 'implements an alias': IMPLEMENTS.replace('(x: mut {0})', '(_: mut {0})').format('ImpC', 'Asks'),
    'a `mut` that only reads': IMPLEMENTS.replace('return n\n', 'return n + x.n\n').format('ImpD', 'Middle'), 'conditional': IMPLEMENTS.replace('(x: mut {0})', '(_: mut {0})').format('ImpE', 'Middle').replace('ImpE implements Middle {\n    pub n: u32', 'ImpE<T> implements Middle if T: Base {\n    pub n: T').replace('mut ImpE)', 'mut ImpE<T: Base>)').replace('_: ImpE)', '_: ImpE<T: Base>)'),
    'takes to clean up': 'pub fn ends_a(_: []u8, _: own Item) {}\n', 'takes an alias': 'pub fn ends_b(_: []u8, _: own Other) {}\n', 'takes a holder': 'pub fn ends_c(_: []u8, _: own Holder) {}\n', 'takes one that may be null': 'pub fn ends_d(_: own ?Item) {}\n', 'takes many': 'pub fn ends_e(_: own List<Item>) {}\n', 'takes a map': 'pub fn ends_f(x: own Map<String, Holder>) usize {\n    return x.len()\n}\n', 'takes to read': 'pub fn ends_g(_: []u8, x: own Holder) u32 {\n    return x.it.n\n}\n',
    'is called': 'fn quiet_fn(n: u32) u32 {\n    return quiet_deep(n)\n}\n\nfn quiet_deep(n: u32) u32 {\n    return n\n}\n', 'is a value': 'fn value_fn(n: u32) u32 {\n    return n\n}\n', 'is a constant': 'const QUIET_LEN: usize = 3\n\nconst LEN_OF: usize = QUIET_LEN\n', 'is a type': 'struct QuietType {\n    n: u32,\n}\n',
    'needs its io': 'pub fn needs_a(io: std::Io) usize {\n    waits(io)\n    let cpu = io.cpu()\n    return works(cpu)\n}\n', 'needs its io for one': 'pub fn needs_b(io: std::Io) usize {\n    return spins(io)\n}\n', 'needs its io by one between': 'pub fn needs_c(io: std::Io) usize {\n    return passes_cpu(io)\n}\n', 'is given as it takes io': 'fn value_io_fn(io: std::Io) usize {\n    let cpu = io.cpu()\n    return works(cpu)\n}\n', 'needs its io for a task': 'pub fn needs_d(io: std::Io) {\n    taskgroup (io) {\n        spawn waits(io)\n    }\n}\n',
    'writes by another': 'pub fn writes_a(_: u32, x: mut Item) u32 {\n    return x->hands()\n}\n\npub fn (x: mut Item)->hands() u32 {\n    x->writes()\n    return 1\n}\n', 'a var by another': 'pub fn writes_b() u32 {\n    var x = Item{ n: 1 }\n    x->writes()\n    return x.n\n}\n', 'keeps by another': 'pub fn keeps_a(_: u32, x: own Item) u32 {\n    return (own x).keeps()\n}\n',
    'matches the rest': 'pub fn rest_a(_: []u8, k: Kind) u32 {\n    match k {\n        Kind.One => return 1\n        Kind.Two => return 2\n        _ => return 3\n    }\n}\n', 'matches the rest of a holder': 'pub fn rest_b(xs: []Full) u32 {\n    for f in xs {\n        match f.kind {\n            Kind.One, Kind.Two => return 1\n            _ => return 3\n        }\n    }\n    return 1\n}\n', 'matches the rest of faults': 'pub fn rest_c(xs: []Full) u32 {\n    let r = xs[0].fault()\n    if r.error != null {\n        match r.error {\n            Fault.Low => return 1\n            _ => return 2\n        }\n    }\n    return r\n}\n',
    'a function of a holder': 'pub fn (h: Holder).width() u32 {\n    return h.it.n\n}\n\npub iterator (h: Holder).parts() u32 {\n    yield h.it.n\n}\n\npub fn Holder.fresh() Holder {\n    return Holder{ it: Item{ n: 1 } }\n}\n', 'a function of an enum': 'pub fn Kind.best() Kind {\n    return Kind.One\n}\n\npub fn (k: Kind).rank() u32 {\n    match k {\n        Kind.One => return 1\n        _ => return 2\n    }\n}\n',
    'a function of a type with a parameter': 'pub fn (c: Crate<T>).size() u32 {\n    return c.n\n}\n\npub fn Crate<T>.empty() Crate<T> {\n    return Crate<T>{ .. }\n}\n', 'a pair of functions': '#also_mut\npub fn (h: Holder).first() Item in h {\n    return h.it\n}\n', 'a function that writes a holder': 'pub fn (h: mut Holder)->clear() {\n    h.it.n = 0\n}\n', 'a function of an interface alone': 'pub interface Wide {\n    fn (x: Self).wide() u32\n}\n\npub fn wides(a: Wide) u32 {\n    return a.wide()\n}\n',
    'sums the parts': 'pub fn sums(xs: []Full) u32 {\n    var n: u32 = 0\n    for f in xs {\n        let r = f.fault()\n        if r.error == null {\n            n += r\n        }\n    }\n    return n\n}\n',
}
REASON_EDITS = (
    ('the crate asks for an order', 'mid', 'struct Crate<T>', 'struct Crate<T: std::Order>'), ('the crate has another parameter', 'mid', 'struct Crate<T>', 'struct Crate<T, U>'), ('the crate has none', 'mid', 'struct Crate<T> {\n    pub all: List<T> = List<T>.new(),', 'struct Crate {'), ('the crate compares if', 'mid', 'struct Crate<T>', 'struct Crate<T> implements std::Equality if T: std::Equality'),
    *((f'a field {n}', 'mid', 'it: Item,', f'it: Item,\n    pub {n}: u32 = 1,') for n in ('width', 'parts', 'fresh', 'first', 'clear')), *((f'the field is {n}', 'mid', 'pub it: Item,', f'pub {n}: Item,') for n in ('width', 'parts', 'fresh', 'first', 'clear')),
    *((f'a function {n}', 'mid', 'pub struct Full', f'pub fn (h: Holder).{n}() u32 {{\n    return h.it.n\n}}\n\npub struct Full') for n in ('width', 'parts', 'fresh', 'first', 'clear')), *((f'a function that writes, {n}', 'mid', 'pub struct Full', f'pub fn (h: mut Holder)->{n}() {{\n    h.it.n = 1\n}}\n\npub struct Full') for n in ('width', 'parts', 'first', 'clear')),
    *((f'a variant {n}', 'leaf', '    Three,\n', f'    Three,\n    {n},\n') for n in ('Best', 'best', 'rank')), *((f'a field of a payload {n}', 'leaf', '    Three,\n', f'    Three {{\n        {n}: u32,\n    }},\n') for n in ('best', 'rank')), *((f'a field {n} of a type with a parameter', 'mid', 'pub n: u32 = 0,', f'pub n: u32 = 0,\n    pub {n}: u32 = 0,') for n in ('size', 'empty')),
    ('put asks less', 'leaf', '(n: u32, more: u32) u32', '(n: u32) u32'), ('put is not asked', 'leaf', '    fn (x: mut Self)->put(n: u32, more: u32) u32\n', ''), ('see is not asked', 'leaf', '    fn (x: Self).see(n: u32) u32\n', ''), ('put only reads', 'leaf', '(x: mut Self)->put', '(x: Self).put'), ('see is of the type', 'leaf', 'fn (x: Self).see(n: u32) u32', 'fn Self.see(n: u32) u32'),
    ('the base is renamed', 'leaf', 'interface Base', 'interface OtherBase'),
    ('see has another name', 'leaf', '.see(', '.look('), ('middle stands alone', 'mid', 'Middle extends Base', 'Middle'), ('far is not asked', 'mid', '    fn (x: Self).far() u32\n', '    fn (x: Self).near() u32\n'), ('asks is the base', 'mid', 'Asks = Middle', 'Asks = Base'),
    ('no cleanup', 'leaf', ' implements std::Cleanup {\n    pub n: u32,\n}\n\npub fn (i: mut Item)->cleanup() {\n    i.n = 0\n}\n', ' {\n    pub n: u32,\n}\n'), ('an owner without a cleanup', 'leaf', ' implements std::Cleanup {\n    pub n: u32,\n}\n\npub fn (i: mut Item)->cleanup() {\n    i.n = 0\n}\n', ' {\n    pub n: u32,\n    pub all: List<u32> = List<u32>.new(),\n}\n'),
    ('other is a text', 'mid', 'Other = Item', 'Other = String'), ('the holder holds a number', 'mid', 'it: Item,', 'it: u32,'), ('the holder holds a list', 'mid', 'it: Item,', 'it: List<u32>,'),
    ('quiet is not called', 'leaf', 'quiet_fn(1) + ', ''), ('value is not given', 'leaf', 'twice(value_fn) + ', ''), ('no constant', 'leaf', 'u32(QUIET_LEN) + ', ''), ('no constant, by its user', 'leaf', ' + u32([LEN_OF]u8.filled(0)[0])', ''), ('no constants', 'leaf', 'u32(QUIET_LEN) + QuietType{ n: 1 }.n + u32([LEN_OF]u8.filled(0)[0])', 'QuietType{ n: 1 }.n'), ('no type', 'leaf', ' + QuietType{ n: 1 }.n', ''), ('calls in a name', 'leaf', 'quiet_fn(1)', '1 // quiet_fn'),
    ('waits does with cpu', 'leaf', 'waits(io: std::Io) {\n    debug_print(time::sleep(1s, io).error == null)', 'waits(cpu: std::Cpu) {\n    debug_print(cpu.parallelism())'), ('waits needs no io', 'leaf', 'pub fn waits(io: std::Io) {\n    debug_print(time::sleep(1s, io).error == null)', 'pub fn waits(_: std::Io) {'), ('works needs io', 'leaf', 'works(cpu: std::Cpu) usize {\n    return cpu.parallelism()', 'works(io: std::Io) usize {\n    debug_print(time::sleep(1s, io).error == null)\n    return 1'), ('spins with cpu', 'leaf', 'spins(io: std::Io) usize {\n    let cpu = io.cpu()\n    waits(io)\n', 'spins(cpu: std::Cpu) usize {\n'),
    ('passes with cpu', 'mid', 'passes_cpu(io: std::Io) usize {\n    let cpu = io.cpu()\n    waits(io)\n', 'passes_cpu(cpu: std::Cpu) usize {\n'), ('io value is not given', 'leaf', '    takes(value_io_fn)\n', ''), ('io value is called', 'leaf', 'takes(value_io_fn)', 'takes(fn(io: std::Io) usize {\n        return value_io_fn(io)\n    })'), ('writes only reads', 'leaf', '(x: mut Item)->writes() {\n    x.n += 1', '(x: Item).writes() {\n    debug_print(x.n)'), ('keeps only reads', 'leaf', '(x: own Item).keeps() u32 {\n    return (own x).keeps_on()', '(x: Item).keeps() u32 {\n    return x.n'), ('keeps no more', 'leaf', 'return (own x).keeps_on()', 'return x.n'),
    ('a kind less', 'leaf', '    Three,\n', ''), ('two kinds less', 'leaf', '    Two,\n    Three,\n', ''), ('a kind more', 'leaf', '    Three,\n', '    Three,\n    Four,\n'), ('a fault less', 'leaf', '    High,\n}\n\npub fn calls', '}\n\npub fn calls'), ('it never fails', 'mid', 'fault() u32!Fault {\n    match f.kind {\n        Kind.One => return Fault.Low', 'fault() u32 {\n    match f.kind {\n        Kind.One => return 2'), ('full holds a number', 'mid', 'kind: Kind,', 'kind: u32,'),
)


def reasons():
    texts = {'leaf': REASON_LEAF, 'mid': REASON_MID}
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n', 'src/leaf.kova': REASON_LEAF, 'src/mid.kova': REASON_MID}
    for at, text in enumerate(REASONS.values()):
        files[f'src/use_{at}.kova'] = ('import std\n\n' if 'std::' in text else '') + text
    changes = []
    for what, where, old, new in REASON_EDITS:
        assert old in texts[where], what
        changes.append((what, f'src/{where}.kova', texts[where].replace(old, new)))
    return files, changes


# A constant of the edited file, and what of another file it goes through: declarations, and how a use names the number then.
LINKS = {
    'itself': ('', 'BASE_ONE'), 'another constant': ('pub const NEXT_ONE: TYPE = BASE_ONE\n', 'NEXT_ONE'), 'two constants': ('pub const NEXT_ONE: TYPE = BASE_ONE\n\npub const LAST_ONE: TYPE = NEXT_ONE\n', 'LAST_ONE'),
    'a sum': ('pub const NEXT_ONE: TYPE = BASE_ONE + 1\n', 'NEXT_ONE'), 'a field of a constant': ('pub struct Conf {\n    pub size: TYPE,\n}\n\npub const CONF_ONE: Conf = Conf{ size: BASE_ONE }\n', 'CONF_ONE.size'),
    'a default in a literal': ('pub struct Conf {\n    pub size: TYPE = BASE_ONE,\n}\n', 'Conf{ .. }.size'), 'an item of a constant': ('pub const MANY_ONE: [2]TYPE = [BASE_ONE, 1]\n', 'MANY_ONE[0]'),
    'a default in a constant': ('pub struct Conf {\n    pub size: TYPE = BASE_ONE,\n}\n\npub const CONF_ONE: Conf = Conf{ .. }\n', 'CONF_ONE.size'),
    'the length of a field': ('pub struct Conf {\n    pub buf: [BASE_ONE]u8,\n}\n', 'c.buf.len()'), 'the length of a result': ('pub fn buffer() [BASE_ONE]u8 {\n    return [BASE_ONE]u8.filled(0)\n}\n', 'buffer().len()'), 'a number of an alias': ('pub type Num = TYPE\n\npub const NEXT_ONE: Num = BASE_ONE\n', 'NEXT_ONE'),
    'a name of the body': ('', None),
}
NUMBERS = {
    'indexes an array': 'let all: [4]u32 = [1, 2, 3, 4]\nnote(all[usize(K)])', 'indexes, bare': 'let all: [4]u32 = [1, 2, 3, 4]\nnote(all[K])', 'indexes from the end': 'let all: [4]u32 = [1, 2, 3, 4]\nnote(all[3 - K])', 'slices': 'let all: [4]u32 = [1, 2, 3, 4]\nnote(many(all[K..]))', 'slices to it': 'let all: [4]u32 = [1, 2, 3, 4]\nnote(many(all[..<K]))', 'slices between': 'let all: [4]u32 = [1, 2, 3, 4]\nnote(many(all[K..<3]))',
    'divides': 'sink(12 / K, 1)', 'leaves a rest': 'sink(12 % K, 1)', 'subtracts': 'sink(K - 1, 1)', 'adds near the most': 'let n: u8 = 253 + K\nnote(u32(n))', 'multiplies': 'let n: u8 = 100 * K\nnote(u32(n))', 'shifts': 'let n: u8 = 1 << K\nnote(u32(n))', 'converts': 'let n = u8(K)\nnote(u32(n))', 'converts a product': 'let n = u8(K * 100)\nnote(u32(n))', 'converts less': 'let n = i8(K - 3)\nsink(n, n)',
    'covers': 'match i {\n    0 => note(0)\n    K => note(1)\n    _ => note(2)\n}', 'covers a range': 'match i {\n    0..=K => note(0)\n    3 => note(1)\n    _ => note(2)\n}', 'covers from it': 'match i {\n    K..=9 => note(0)\n    1 => note(1)\n    _ => note(2)\n}', 'counts': 'for k in 0..<K {\n    sink(k, k)\n}', 'counts from it': 'for k in K..<5 {\n    sink(k, k)\n}', 'counts over an array': 'let all: [4]u32 = [1, 2, 3, 4]\nfor k in 0..<K {\n    note(all[k])\n}',
    'makes an array': 'let all = [K]u8.filled(0)\nnote(many(all))', 'wants an array': 'let all: [K]u8 = [1, 2]\nnote(many(all))', 'wants a run': 'var all: [4]u32 = [1, 2, 3, 4]\nall[0..<K] = [7, 8]\nnote(all[0])', 'takes chunks': 'let all: [4]u32 = [1, 2, 3, 4]\nfor run in all.chunks(K) {\n    note(many(run))\n}', 'limits tasks': 'taskgroup (io, limit: K) {\n    spawn note(1)\n}', 'makes a channel': 'let ch = std::Channel<u32>.new(K)\nsink(ch.sender, ch.sender)', 'waits': 'sink(std::Duration.from_ms(K), std::Duration.from_ms(K))',
    'compares': 'if K > 3 {\n    note(1)\n}', 'compares with nothing': 'if K >= 0 {\n    note(1)\n}', 'shows places': 'text("${1.5:.K$}")', 'shows a width': 'text("${1:>K$}")', 'shows zeros': 'text("${1.5:0K$}")', 'fills a list': 'let all = List<u8>.filled(K, 0)\nsink(all, all)', 'gets an item': 'let all = [_]u32([1, 2, 3])\nnote(all.get(K) ?? 0)', 'is negative': 'let n: i8 = -K\nsink(n, n)', 'wraps': 'let n: u8 = 1 +% K\nnote(u32(n))',
    'keeps the first': 'var all = List<u32>.from([1, 2, 3])\nall->keep_first(K)\nsink(all, all)', 'inserts': 'var all = List<u32>.from([1, 2, 3])\nall->insert_at(K, 1)\nsink(all, all)', 'assigns an item': 'var all: [4]u32 = [1, 2, 3, 4]\nall[K] = 2\nnote(all[0])', 'indexes a literal': 'note([_]u32([1, 2, 3, 4])[K])', 'masks': 'sink(K & 1, 1)', 'closes over': 'note(run(fn() u32 {\n    let all: [4]u32 = [1, 2, 3, 4]\n    return all[K]\n}))',
    'defaults': 'let n: ?u8 = null\nnote(u32(n ?? K))', 'takes a byte': 'let n: u8 = K\nnote(u32(n))', 'takes a size': 'let n: usize = K\nsink(n, n)', 'takes as an argument': 'note(K)', 'indexes a table': 'note(u32(TABLE_ONE[K]))', 'indexes by two': 'let all: [4]u32 = [1, 2, 3, 4]\nlet n = K\nnote(all[n])', 'locks a number': 'let m = std::Mutex<u8>.new(K)\nlock mut m {\n    m.* = K\n}',
}
VALUES = ('0', '1', '3', '4', '5', '8', '64', '255', '256', '70000')


def numbers(link, kind):
    """The files with a constant of type `kind` behind `link`, and the edits."""
    more, name = LINKS[link]
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n', HELP: HELPERS, LEAF: f'pub const BASE_ONE: {kind} = 2\n\npub fn spare() u32 {{\n    return 1\n}}\n'}
    files[MID] = more.replace('TYPE', kind) + '\npub const TABLE_ONE: [4]u8 = [1, 2, 3, 4]\n'
    for at, text in enumerate(NUMBERS.values()):
        text = re.sub(r'\bK\b', name or 'k', text.replace('0K$', '0' + (name or 'k') + '$'))
        given = ', '.join([*(['_: u32, c: Conf'] if 'c.buf' in text else []), *([f'i: {kind}'] if 'match i' in text else []), *(['io: std::Io'] if '(io,' in text else [])])
        body = f'pub fn use_{at}({given}) {{\n{"let k = BASE_ONE" if name is None else ""}\n{text}\n}}\n'
        files[f'src/use_{at}.kova'] = imports(body) + body
    was = files[LEAF]
    changes = [(f'its value is {v}', was.replace('= 2', f'= {v}')) for v in VALUES if int(v) < {'u8': 256}.get(kind, 1 << 30)]
    changes += [(f'it is of type {k}', was.replace(f': {kind} ', f': {k} ')) for k in ('u8', 'u32', 'usize', 'i64') if k != kind]
    return files, changes + [('it is gone', 'pub fn spare() u32 {\n    return 1\n}\n'), ('it is an array', f'pub const BASE_ONE: [1]{kind} = [2]\n')]


# An interface, and what of others rests on it.
FACE = 'pub interface Base {\n    fn (x: Self).low() u32\n    fn (x: mut Self)->put(n: u32)\n    fn (x: Self).label() String in x\n    fn Self.kind() u32\n}\n'
FACES = """import std

pub interface Middle extends Base {
    fn (x: Self).mid() u32
}

pub interface Crossing extends Base, std::AnyThread {
    fn (x: Self).far() u32
}

pub struct Tub implements Middle {
    pub n: u32,
    pub text: String,
    pub all: List<u32>,
}

pub fn (t: Tub).mid() u32 {
    return t.n
}

pub fn (t: Tub).low() u32 {
    return t.n
}

pub fn (t: mut Tub)->put(n: u32) {
    t.n = n
}

pub fn (t: Tub).label() String in t {
    return t.text
}

pub fn Tub.kind() u32 {
    return 1
}

pub struct Plain implements Middle {
    pub n: u32,
    pub text: String,
}

pub fn (t: Plain).mid() u32 {
    return t.n
}

pub fn (t: Plain).low() u32 {
    return t.n
}

pub fn (t: mut Plain)->put(n: u32) {
    t.n = n
}

pub fn (t: Plain).label() String in t {
    return t.text
}

pub fn Plain.kind() u32 {
    return 2
}

pub struct Case<T: Base> {
    pub it: T,
}

pub fn (c: Case<T>).low() u32 {
    return c.it.low() + T.kind()
}

pub struct Maybe<T> implements Middle if T: Base {
    pub it: T,
}

pub fn (c: Maybe<T: Base>).mid() u32 {
    return c.it.low()
}

pub fn (c: Maybe<T: Base>).low() u32 {
    return c.it.low()
}

pub fn (c: mut Maybe<T: Base>)->put(n: u32) {
    c.it->put(n)
}

pub fn (c: Maybe<T: Base>).label() String in c {
    return c.it.label()
}

pub fn Maybe<T: Base>.kind() u32 {
    return T.kind()
}

pub struct Tray {
    pub tub: Tub,
    pub plain: Plain,
    pub case: Case<Tub>,
    pub maybe: Maybe<Plain>,
}

pub fn wants(x: Base) u32 {
    return x.low()
}

pub fn wants_mid(x: Middle) u32 {
    return x.mid()
}

pub fn both<T: Base>(a: T, b: T) u32 {
    return a.low() + b.low() + T.kind()
}

pub fn both_mid<T: Middle>(a: T, b: T) u32 {
    return a.low() + b.mid()
}
"""
FACE_USES = {
    'passes a value': 'p: Tray @ note(wants(p.tub))', 'passes a value further up': 'p: Tray @ note(wants_mid(p.plain))', 'passes to a constraint': 'p: Tray @ note(both(p.tub, p.tub))', 'passes to a constraint further up': 'p: Tray @ note(both_mid(p.plain, p.plain))', 'passes a conditional one': 'p: Tray @ note(wants(p.maybe))', 'passes a conditional one to a constraint': 'p: Tray @ note(both(p.maybe, p.maybe))',
    'calls by the interface': 'm: Middle @ note(m.low())', 'calls by the interface to write': 'm: mut Middle @ m->put(1)', 'passes an interface on': 'm: Middle @ note(wants(m))', 'reads a text': 'm: Middle @ text(m.label())', 'names a text': 'm: Middle @ let t = m.label()\ntext(t)\ntext(t)', 'names a text, then writes': 'm: mut Middle @ let t = m.label().clone()\nm->put(1)\ntext(t)',
    'calls the value': 'p: Tray @ note(p.tub.low())', 'writes the value': 'p: mut Tray @ p.tub->put(1)', 'calls in a type with a constraint': 'p: Tray @ note(p.case.low())', 'spawns one': 'c: Crossing, io: std::Io @ let n: u32\ntaskgroup (io) {\n    n = spawn c.low()\n}\nnote(n)', 'spawns with one': 'p: Tray, io: std::Io @ let n: u32\ntaskgroup (io) {\n    n = spawn wants(p.tub)\n}\nnote(n)',
    'asks its kind': ' @ note(Tub.kind())', 'gives its function': 'p: Tray @ note(apply(p.tub, p.tub, Tub.low))', 'closes over one': 'm: Middle @ note(run(fn() u32 {\n    return m.low()\n}))', 'locks one': 'p: Tray @ let c = std::Mutex<Plain>.new(p.plain.clone())\nlock c {\n    note(wants(c))\n}', 'loops': 'xs: List<Tub> @ for x in xs {\n    note(wants(x))\n}', 'loops to write': 'xs: mut List<Tub> @ for x in mut xs {\n    x->put(1)\n}',
    'makes one with a constraint': ' @ let c = Case<Plain>{ it: Plain{ n: 1, text: "a" } }\nnote(c.low())', 'may be null': 'xs: List<Plain> @ let x = xs.get(0)\nif x != null {\n    note(wants(x))\n}', 'shows one': 'm: Middle @ text("${m.low()}")',
}
FACE_GENERIC = {
    'a body with the constraint': 'pub fn use_{}<T: Middle>(a: mut T, b: T) u32 {{\n    a->put(1)\n    return a.low() + b.mid() + T.kind()\n}}\n', 'a body that passes it on': 'pub fn use_{}<T: Middle>(a: T, b: T) u32 {{\n    return both(a, b) + wants(a)\n}}\n', 'a holder with the constraint': 'pub struct Holds_{}<T: Middle> {{\n    pub it: Case<T>,\n}}\n'.replace('_', ''),
    'another that implements': 'pub struct Has{0} implements Middle {{\n    pub n: u32,\n    pub text: String,\n}}\n\npub fn (t: Has{0}).mid() u32 {{\n    return t.n\n}}\n\npub fn (t: Has{0}).low() u32 {{\n    return t.n\n}}\n\npub fn (t: mut Has{0})->put(n: u32) {{\n    t.n = n\n}}\n\npub fn (t: Has{0}).label() String in t {{\n    return t.text\n}}\n\npub fn Has{0}.kind() u32 {{\n    return 1\n}}\n',
    'two that ask': 'pub interface Also{0} {{\n    fn (x: Self).low() u32\n    fn (x: Self).more() u32\n}}\n\npub struct Has{0} implements Base, Also{0} {{\n    pub n: u32,\n    pub text: String,\n}}\n\npub fn (t: Has{0}).more() u32 {{\n    return t.n\n}}\n\npub fn (t: Has{0}).low() u32 {{\n    return t.n\n}}\n\npub fn (t: mut Has{0})->put(n: u32) {{\n    t.n = n\n}}\n\npub fn (t: Has{0}).label() String in t {{\n    return t.text\n}}\n\npub fn Has{0}.kind() u32 {{\n    return 1\n}}\n',
    'one that extends two': 'pub interface Also{0} {{\n    fn (x: Self).low() u32\n    fn (x: Self).more() u32\n}}\n\npub interface Both{0} extends Base, Also{0} {{\n    fn (x: Self).near() u32\n}}\n', 'one that asks for the same': 'pub interface Same{} extends Base {{\n    fn (x: Self).more(n: u32) u32\n}}\n', 'one with a field of the name': 'pub struct Has{0} {{\n    pub more: u32,\n    pub tub: Tub,\n}}\n\npub fn (h: Has{0}).use_{0}() u32 {{\n    return h.tub.low() + h.more\n}}\n',
    'a view of its text': 'pub fn (m: Tub).use_{}() String in m {{\n    return m.label()\n}}\n', 'a list of it': 'pub fn use_{}<T: Base>(xs: []T) u32 {{\n    var n: u32 = 0\n    for x in xs {{\n        n += x.low()\n    }}\n    return n\n}}\n',
}


def faces():
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n', HELP: HELPERS, LEAF: FACE, MID: FACES}
    at = 0
    for text in FACE_USES.values():
        given, _, body = text.partition(' @ ')
        body = f'pub fn use_{at}({given}) {{\n{body}\n}}\n'
        first = re.match(r'(\w+): (mut )?(Tray)', given)
        if first:
            rest = given.partition(', ')[2]
            body = body.replace(f'use_{at}({given})', f'({first[0]}){"->" if first[2] else "."}use_{at}({rest})')
        files[f'src/use_{at}.kova'] = imports(body) + body
        at += 1
    for text in FACE_GENERIC.values():
        files[f'src/use_{at}.kova'] = text.format(at)
        at += 1
    lines = FACE.splitlines(True)
    changes = [(f'without `{line.strip()}`', FACE.replace(line, '')) for line in lines[1:-1]]
    for what, old, new in (('one more', '    fn Self.kind', '    fn (x: Self).more() u32\n    fn Self.kind'), ('it extends', 'Base {', 'Base extends Named {'), ('it extends std', 'Base {', 'Base extends std::AnyThread {'), ('low gives more', 'low() u32', 'low() u64'), ('low writes', '(x: Self).low', '(x: mut Self)->low'), ('low takes', 'low()', 'low(n: u32)'),
                           ('put only reads', '(x: mut Self)->put', '(x: Self).put'), ('put gives', 'put(n: u32)', 'put(n: u32) u32'), ('put takes an owner', 'put(n: u32)', 'put(n: own String)'), ('label gives its own', 'String in x', 'String'), ('label may be null', 'String in x', '?String in x'), ('kind takes', 'kind()', 'kind(n: u32)'), ('kind is of a value', 'Self.kind()', '(x: Self).kind()'),
                           ('low may fail', 'low() u32', 'low() u32!Oops'), ('its name is another', 'Base', 'Basis'), ('it is a struct', FACE, 'pub struct Base {\n    pub n: u32,\n}\n'), ('it is an alias', FACE, 'pub type Base = u32\n'), ('it is the one of another', FACE, 'pub type Base = Named\n')):
        text = FACE.replace(old, new, 1)
        changes.append((what, ('import std\n\n' if 'std::' in text else '') + text))
    return files, changes


# What goes over a wire: types that hold each other in three files, and what is read and written of the outermost.
WIRE_LEAF = """import std
import std::serde

pub struct Part implements serde::Serialize, serde::Deserialize, std::Equality {
    pub id: u64 #key("id"),
    pub name: String #key("name"),
    pub note: ?String = null #key("note", omit_null),
}

pub enum Tone implements serde::Serialize, serde::Deserialize, std::Equality {
    Low #value("low"),
    High #value("high"),
}

#key("type")
pub enum Pay implements serde::Serialize, serde::Deserialize, std::Equality {
    Card #value("card") {
        last: String #key("last"),
    },
    Bill #value("bill"),
}

pub struct Hand implements serde::Serialize, serde::Deserialize, std::Equality {
    pub n: u32,
}

pub fn (h: Hand).serialize(s: mut serde::Serializer) !serde::SerializeError {
    try h.n.serialize(mut s)
}

pub fn Hand.deserialize(d: mut serde::Deserializer) Hand!serde::DeserializeError {
    return Hand{ n: try u32.deserialize(mut d) }
}

pub type Amount = u32

pub const FIRST_OF: u32 = 3
"""
WIRE_MID = """import std
import std::serde

pub struct Order implements serde::Serialize, serde::Deserialize, std::Equality {
    pub part: Part #key("part"),
    pub many: List<Part> #key("many"),
    pub by_name: Map<String, Part> #key("byName"),
    pub maybe: ?Part = null #key("maybe", omit_null),
    pub patch: serde::Presence<Part> #key("patch"),
    pub amount: Amount = FIRST_OF #key("amount"),
}

pub struct Song implements serde::Serialize, serde::Deserialize, std::Equality {
    pub tone: Tone #key("tone"),
    pub tones: List<Tone> #key("tones"),
    pub pay: Pay #key("pay"),
    pub hand: Hand #key("hand"),
}

#key("kind")
pub enum Event implements serde::Serialize, serde::Deserialize, std::Equality {
    Sent #value("sent") {
        order: Order #key("order"),
    },
    Paid #value("paid") {
        pay: Pay #key("pay"),
    },
}

pub struct Reply implements serde::Serialize {
    pub order: Order #key("order"),
    pub hand: Hand #key("hand"),
}

pub type Other = Order
"""
WIRES = {
    'writes': 'fn (_: u8, o: Order) String!serde::SerializeError @ return try json::serialize(o)', 'writes many': 'fn (xs: List<Order>) String!serde::SerializeError @ return try json::serialize(xs)', 'writes an alias': 'fn (_: u8, o: Other) String!serde::SerializeError @ return try json::serialize_indented(o, 2)', 'reads': 'fn (s: String) Order!serde::DocumentError @ return try json::deserialize<Order>(s.clone())', 'reads strictly': 'fn (s: String) Order!serde::DocumentError @ return try json::deserialize_strict<Order>(s.clone())',
    'reads many': 'fn (s: String) List<Order>!serde::DocumentError @ return try json::deserialize<List<Order>>(s.clone())', 'reads a song': 'fn (s: String) Song!serde::DocumentError @ return try json::deserialize<Song>(s.clone())', 'writes a song': 'fn (_: u8, o: Song) String!serde::SerializeError @ return try json::serialize(o)', 'writes an event': 'fn (_: u8, o: Event) String!serde::SerializeError @ return try json::serialize(o)', 'reads an event': 'fn (s: String) Event!serde::DocumentError @ return try json::deserialize<Event>(s.clone())',
    'writes a reply': 'fn (_: u8, o: Reply) String!serde::SerializeError @ return try json::serialize(o)', 'writes what one holds': 'fn (_: u8, o: Order) String!serde::SerializeError @ return try json::serialize(o.part)', 'writes many that one holds': 'fn (_: u8, o: Order) String!serde::SerializeError @ return try json::serialize(o.many)', 'writes a tone': 'fn (_: u8, o: Song) String!serde::SerializeError @ return try json::serialize(o.tone)',
    'tests the fault': 'fn (s: String) bool @ let r = json::deserialize<Order>(s.clone())\nif r.error != null {\n    return r.error.fault == serde::Fault.Missing\n}\nreturn r.part.id == 1', 'reads one of its fields': 'fn (s: String) u64!serde::DocumentError @ let o = try json::deserialize<Order>(s.clone())\nreturn o.part.id', 'writes a new one': 'fn (n: u64) String!serde::SerializeError @ return try json::serialize(fresh(n))', 'writes by a constraint': 'fn (_: u8, o: Order) String!serde::SerializeError @ return try sent(o, o)', 'reads by a parameter': 'fn (s: String) Order!serde::DocumentError @ return try got<Order>(s.clone())',
    'writes by an interface': 'fn (_: u8, o: Order) String!serde::SerializeError @ return try told(o)', 'calls what is written': 'fn (_: u8, o: Order, s: mut serde::Serializer) !serde::SerializeError @ try o.serialize(mut s)', 'calls what reads': 'fn (d: mut serde::Deserializer) Order!serde::DeserializeError @ return try Order.deserialize(mut d)', 'compares': 'fn (_: u8, a: Order, b: Order) bool @ return a == b', 'compares songs': 'fn (_: u8, a: Song, b: Song) bool @ return a == b', 'clones': 'fn (_: u8, a: Reply) Reply @ return a.clone()',
}
WIRE_HEADS = {
    'holds one': 'pub struct Has{} implements serde::Serialize, serde::Deserialize {{\n    pub it: Order #key("it"),\n}}\n', 'holds many': 'pub struct Has{} implements serde::Serialize {{\n    pub it: List<?Order> #key("it"),\n}}\n', 'holds a tone or none': 'pub struct Has{} implements serde::Serialize, serde::Deserialize {{\n    pub it: ?Tone = null #key("it", omit_null),\n}}\n', 'holds the amount': 'pub struct Has{} implements serde::Serialize, serde::Deserialize {{\n    pub it: ?Amount = null #key("it", omit_null),\n    pub all: List<Amount> #key("all"),\n}}\n',
    'has a payload': '#key("t")\npub enum Has{} implements serde::Deserialize {{\n    One #value("one") {{\n        it: Song #key("it"),\n    }},\n    Two #value("two"),\n}}\n', 'has a set': 'pub struct Has{} implements serde::Deserialize {{\n    pub it: Set<Amount> #key("it"),\n}}\n', 'takes a parameter': 'pub struct Has{0}<T> implements serde::Serialize if T: serde::Serialize {{\n    pub it: T #key("it"),\n    pub part: Part #key("part"),\n}}\n\npub fn use_{0}(x: Has{0}<Part>) String!serde::SerializeError {{\n    return try json::serialize(x)\n}}\n',
    'has a text of its own': 'pub struct Has{0} implements serde::Serialize {{\n    pub it: Order,\n}}\n\npub fn (h: Has{0}).serialize(s: mut serde::Serializer) !serde::SerializeError {{\n    try h.it.part.serialize(mut s)\n}}\n',
}
WIRE_HELP = 'pub fn sent<T: serde::Serialize>(a: T, _: T) String!serde::SerializeError {\n    return try json::serialize(a)\n}\n\npub fn got<T: serde::Deserialize>(s: String) T!serde::DocumentError {\n    return try json::deserialize<T>(s.clone())\n}\n\npub fn told(a: serde::Serialize) String!serde::SerializeError {\n    return try json::serialize(a)\n}\n\npub fn fresh(n: u64) Part {\n    return Part{ id: n, name: "a", .. }\n}\n'
BOTH = 'implements serde::Serialize, serde::Deserialize, std::Equality'
WIRE_EDITS = (
    *((f'{of} is only {what}', f'{of} {BOTH}', f'{of} {line}') for of in ('struct Part', 'enum Tone', 'enum Pay') for what, line in (('written', 'implements serde::Serialize, std::Equality'), ('read', 'implements serde::Deserialize, std::Equality'), ('on the wire', 'implements serde::Serialize, serde::Deserialize'))), *((f'{of} is on no wire', f'{of} {BOTH}', f'{of} implements std::Equality') for of in ('struct Part', 'enum Tone', 'enum Pay')),
    *((f'the id is {kind}', 'pub id: u64', f'pub id: {kind}') for kind in ('u8', 'String', '?u64', '??u64', '[2]u8', 'Map<u32, String>', 'Map<String, u8>', 'List<u8>', 'fn(u32) u32', 'std::Duration', 'std::Instant', 'f64', 'Tone', 'Hand', 'json::Value', 'Part', '?indirect Part', 'List<Part>', 'std::Mutex<u32>', '?Ptr<u8>', 'Set<u32>', 'Set<Tone>')),
    ('the key is another', '#key("id")', '#key("nr")'), ('the keys are the same', '#key("id")', '#key("name")'), ('no key', ' #key("id")', ''), ('no key twice', 'name: String #key("name")', 'name: String'), ('a default', 'pub id: u64 #key', 'pub id: u64 = 1 #key'), ('a field more', '    pub name: String', '    pub more: u32 #key("more"),\n    pub name: String'), ('a field that has no wire', '    pub name: String', '    pub more: [2]u32 #key("more"),\n    pub name: String'), ('a field less', '    pub name: String #key("name"),\n', ''), ('the note is always written', ', omit_null', ''), ('the note is no optional', '?String = null', 'String = "a"'), ('the note is needed', '?String = null', '?String'), ('the note may be absent', '?String = null #key("note", omit_null)', 'serde::Presence<String> #key("note")'), ('a field is hidden', 'pub name', 'name'),
    ('a tone without a value', ' #value("low")', ''), ('tones of one value', '#value("high")', '#value("low")'), ('a tone more', '    High #value("high"),\n', '    High #value("high"),\n    Mid #value("mid"),\n'), ('a tone with a field', '    High #value("high"),\n', '    High #value("high") {\n        n: u32 #key("n"),\n    },\n'), ('no tag', '#key("type")\n', ''), ('another tag', '#key("type")', '#key("last")'), ('a payment that has no wire', 'last: String', 'last: [2]String'), ('a payment that holds a part', 'last: String', 'last: Part'),
    ('hand is written by the compiler', WIRE_LEAF[WIRE_LEAF.index('pub struct Hand'):WIRE_LEAF.index('pub type Amount')], 'pub struct Hand implements serde::Serialize, serde::Deserialize, std::Equality {\n    pub n: u32 #key("n"),\n}\n\n'), ('hand is only written', WIRE_LEAF[WIRE_LEAF.index('pub fn Hand.des'):WIRE_LEAF.index('pub type Amount')], ''), ('hand has no reader', 'struct Hand implements serde::Serialize, serde::Deserialize', 'struct Hand implements serde::Serialize'), ('hand has no function', WIRE_LEAF[WIRE_LEAF.index('pub fn (h: Hand)'):WIRE_LEAF.index('pub fn Hand.des')], ''), ('hand gives nothing back', 's: mut serde::Serializer) !serde::SerializeError {\n    try h.n.serialize(mut s)', 's: mut serde::Serializer) {\n    debug_print(h.n)'), ('hand has a mark', 'pub n: u32,', 'pub n: u32 #key("n"),'),
    *((f'the amount is {kind}', 'Amount = u32', f'Amount = {kind}') for kind in ('u8', 'String', '?u32', 'f64', '[2]u8', 'List<u8>', 'Tone', 'Part', 'fn(u32) u32', 'json::Value')), ('the first is a text', 'FIRST_OF: u32 = 3', 'FIRST_OF: String = "a"'), ('the first is large', 'FIRST_OF: u32 = 3', 'FIRST_OF: u64 = 70000'), ('part writes itself', 'pub enum Tone', 'pub fn (p: Part).serialize(s: mut serde::Serializer) !serde::SerializeError {\n    try p.id.serialize(mut s)\n}\n\npub enum Tone'), ('part has another function', 'pub enum Tone', 'pub fn (p: Part).serialize(n: u32) u64 {\n    return p.id + u64(n)\n}\n\npub enum Tone'),
)


def wires():
    known = {'json': 'std::json', 'serde': 'std::serde'}

    def headed(text):
        return ''.join(f'import {m}\n' for w, m in known.items() if f'{w}::' in text) + '\n' + text
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n', LEAF: WIRE_LEAF, MID: WIRE_MID, HELP: headed(WIRE_HELP)}
    at = 0
    for text in WIRES.values():
        head, _, body = text.partition(' @ ')
        files[f'src/use_{at}.kova'] = headed(f'pub {head.replace("fn ", f"fn use_{at}", 1)} {{\n{body}\n}}\n')
        at += 1
    for text in WIRE_HEADS.values():
        files[f'src/use_{at}.kova'] = headed(text.format(at))
        at += 1
    changes = []
    for what, old, new in WIRE_EDITS:
        assert old in WIRE_LEAF, what
        text = WIRE_LEAF.replace(old, new, 1)
        changes.append((what, text.replace('import std::serde\n', 'import std::json\nimport std::serde\n') if 'json::' in text else text))
    return files, changes


def in_turn(changes, rng, n):
    """`n` of the changes one after the other, now and then the first text again. What a change adds goes with it."""
    for _ in range(n):
        yield ('as it was', {}) if rng.random() < 0.25 else rng.choice(changes)


def programs(seed, n):
    """(name, files, edits, `n` edits in turn) of each; an edit is what it does and the files it changes."""
    for name, (files, changes) in (('new names', new_names()), ('reasons', reasons())):
        changes = [(what, {path: text}) for what, path, text in changes]
        yield name, files, changes, list(in_turn(changes, random.Random(f'{seed} {name}'), n))
    for name, c, test in (('names', False, False), ('names in tests', False, True), ('names of C', True, False), ('names of C in tests', True, True)):
        files, changes = program(c, test)
        yield name, files, [(what, {path: text}) for what, path, text in changes], list(turns(c, random.Random(f'{seed} {name}'), n))
    for name, (files, changes) in (('an interface', faces()), ('wires', wires()), *((f'{kind} by {link}', numbers(link, kind)) for link in LINKS for kind in ('u8', 'u32', 'usize'))):
        changes = [(what, {LEAF: text}) for what, text in changes]
        yield name, files, changes, list(in_turn(changes, random.Random(f'{seed} {name}'), n))

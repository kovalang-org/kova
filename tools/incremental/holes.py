"""Edit pairs that exercise resolution, inlining, locations, rewrites and instances."""

TOML = 'name = "{0}"\nversion = "0.1.0"\n'

H1_UTIL = 'pub fn rate() u32 {{\n    return {0}\n}}\n'
H1_MAIN = """import std
import std::stdout
import {a}
import {b}

fn main(io: std::Io) !std::IoError {{
    try stdout::print("${{old_util::rate()}} ${{util::rate()}}\\n", io)
}}
"""

H2_OLD = """pub struct Thing {
    pub a: u32,
}

pub fn make_thing() Thing {
    return Thing{ a: 1 }
}

pub fn (t: Thing).weight() u32 {
    return 1
}
"""
H2_FRESH = """pub struct Thing {
    pub pad: u64,
    pub a: u32,
}

pub fn make_thing() Thing {
    return Thing{ pad: 0, a: 1 }
}

pub fn (t: Thing).weight() u32 {
    return 2
}
"""
H2_A = "import {0}\n\nfn keep(t: util::Thing) u32 {{\n    return t.a\n}}\n"
H2_B = "import {0}\n\nfn make() util::Thing {{\n    return util::make_thing()\n}}\n"
H2_C = """import std
import std::stdout

fn main(io: std::Io) !std::IoError {
    try stdout::print("${make().weight()} ${keep}\\n", io)
}
"""

H3 = """import std::json
import std::serde

pub struct Line implements serde::Serialize {{
    pub sku: String #key("sku"),
}}

#key("{0}")
pub enum Payment implements serde::Serialize {{
    Card #value("card") {{
        last4: String #key("last4"),
    }},
    Invoice #value("invoice"),
}}

fn (p: Payment).show() String!serde::SerializeError {{
    return try json::serialize(p)
}}

fn main() u8 {{
    let s: String!serde::SerializeError = Payment.Invoice.show()
    if s.error != null {{
        return 1
    }}
    return 0
}}
"""

WIRE_TYPES = """import std::json
import std::serde

pub struct Line implements serde::Serialize, serde::Deserialize {
    pub qty: u32 #key("qty"),
}

pub struct Page<T> implements
    serde::Serialize if T: serde::Serialize,
    serde::Deserialize if T: serde::Deserialize,
{
    pub item: T #key("item"),
}
"""

WIRE = WIRE_TYPES + """
test "round trip" {
    let text: String = try json::serialize(Page<Line>{ item: Line{ qty: 2 } })
    let page: Page<Line> = try json::deserialize<Page<Line>>(own text)
    if page.item.qty != 2 {
        panic("wrong quantity")
    }
}
"""

H4 = """const FEE: u64 = {0}

struct Money {{
    cents: u64,
}}

fn (a: Money) + (b: Money) Money {{
    return Money{{ cents: a.cents + b.cents + FEE }}
}}

fn (a: Money).joined(b: Money) u64 {{
    let s: Money = a + b
    return s.cents
}}

fn main() u8 {{
    if Money{{ cents: 1 }}.joined(Money{{ cents: 2 }}) == 3 {{
        return 0
    }}
    return 1
}}
"""

PICK = """fn pick(xs: List<u32>, i: usize) u32 {{
{0}    return xs[i]
}}

fn main() u8 {{
    var xs: List<u32> = List<u32>.new()
    xs->push(1)
    return u8.wrap(pick(xs, 0))
}}
"""

H6 = """fn size(xs: List<u32>) usize {{
    let n = xs.len()
    return n
}}

fn broken() u32 {{
    return {0}
}}

fn main() u8 {{
    var xs: List<u32> = List<u32>.new()
    xs->push(1)
    return u8.wrap(size(xs) + usize.wrap(broken()))
}}
"""

TWIN_PATH = """struct Cell<T> {
    value: T,
}

#also_mut
fn (c: Cell<T>).get() T in c {
    return c.read()
}

{0}fn (c: Cell<T>).read() T in c {
    return c.value
}
"""

OPTIONAL_DEFAULT = """struct Maybe {
    value: ?u8 = 1,
}

fn main() u8 {
    let x: Maybe = Maybe{ .. }
    return x.value ?? 0
}
"""

GENERIC_DEFAULT = """import std

const OFFSET: u8 = 1

struct Scale<T: std::Integer> {
    value: T = T.MAX - T(OFFSET),
}

fn main() u8 {
    let x: Scale<u8> = Scale<u8>{ .. }
    return x.value
}
"""

WITNESS = """interface Shape {
    fn (s: Self).area() u32
}

struct Square implements Shape {
    side: u32,
}

fn (s: Square).area() u32 {
    return s.side * s.side
}

fn show(s: Shape) String {
    return "${s.area()}"
}

fn main() u8 {
    return u8.wrap(show(Square{ side: 2 }).len())
}
"""

WARN = """fn value() u8 {{
    return 2
}}

fn main() u8 {{
    return {0}
}}
"""

H7_TYPES = "pub struct P {{\n    pub x: u32,{0}\n}}\n"
H7_MAIN = """import shop::kinds

fn add(xs: mut List<kinds::P>, p: kinds::P) {
    xs->push(p)
}

fn count(xs: List<kinds::P>) usize {
    return xs.len()
}

fn main() u8 {
    var xs: List<kinds::P> = List<kinds::P>.new()
    add(mut xs, kinds::make())
    return u8.wrap(count(xs))
}
"""
H7_MAKE = "pub fn make() P {{\n    return P{{ x: 1{0} }}\n}}\n"

# String.trim calls trim_start. A method of that name on a package type
# cannot change the call in the carried library.
TRIM = '''fn main() u8 {
    return u8.wrap(" x ".trim().len())
}
'''
LABEL = '''struct Label {
    text: String,
}

fn (l: Label).trim_start() String in l {
    return l.text
}
'''

# json's member_in compares src.get(pos) to a quote. Inference looks up
# generic candidates named get before it knows the type of src.
MEMBER = '''import std::json
import std::serde

fn main() u8 {
    let v: json::Value!serde::DocumentError = json::deserialize<json::Value>("{}")
    if v.error != null {
        return 1
    }
    return 0
}
'''
GET = '''struct Label {
    text: String,
}

fn (_: Label).get<T>(x: own T) T {
    return x
}
'''

# A package operator on a library operand, beside the library's own +.
DURATION = '''import std

struct Delay {
    span: std::Duration,
}

fn (a: Delay) + (b: std::Duration) Delay {
    return Delay{ span: a.span + b }
}

fn main() u8 {
    let d: Delay = Delay{ span: 1ms } + 2ms
    return u8(d.span / 1ms)
}
'''

SCORE = '''struct Score {
    v: u8,
}

fn (a: Score) + (b: Score) Score {
    return Score{ v: a.v + b.v }
}
'''

TOTAL = '''fn main() u8 {
    let total: Score = Score{ v: 9 } + Score{ v: 2 }
    return total.v
}
'''

READER = '''import std
import std::stream

struct Input implements std::Reader {
    next: u8 = 1,
}

fn (r: mut Input)->read(buf: mut []u8, _: std::Io) ?[]u8!std::IoError in buf {
    buf[0] = r.next
    r.next += 1
    return buf[..<1]
}

fn main(io: std::Io) !std::IoError {
    var r = Input{ .. }
    var buf = [2]u8.filled(0)
    if (try stream::read_exact(mut r, mut buf, io)) == null {
        panic("short read")
    }
}
'''

CRC = '''import std::checksum

fn main() u8 {
    return u8.wrap(checksum::crc32("abc"))
}
'''
IO_EXPORT = '''import std

export c fn probe(n: u32, io: std::Io) u32 {
    return n
}
'''

# Reaching json and serde adds library implementations and functions the
# shared library bodies of the first build never saw.
REACH = '''fn main() u8 {
    var xs: List<u32> = List<u32>.new()
    xs->push(2)
    xs->push(1)
    xs->sort()
    let text: String = " ${xs[0]} ${true} "
    return u8.wrap(text.trim().len())
}
'''
JSON = '''import std::json

fn encoded() usize {
    let s: String = json::serialize(true) ?? ""
    return s.len()
}
'''

# Context: a package with a panic site, a closure, a string and a test.
CTX_A = """{top}import std
import std::stdout

fn pick(xs: List<u32>, i: usize) u32 {{
    return xs[i]
}}
{mid}
fn total(xs: List<u32>) u32 {{
    var t: u32 = 0
    for x in xs {{
        t += x
    }}
    return t
}}

fn label(n: u32) String {{
    return "n=${{n}}"
}}

fn main(io: std::Io) !std::IoError {{
    var xs: List<u32> = List<u32>.new()
    xs->push(3)
    try stdout::print("${{label(total(xs) + pick(xs, 0) + twice(at(xs, 0)))}}\\n", io)
}}
"""
CTX_B = """fn twice(x: u32) u32 {
    return x * 2
}

fn at(xs: List<u32>, i: usize) u32 {
    return xs[i]
}
"""
CTX_TEST = """import std::testing

test "pick" {
    var xs: List<u32> = List<u32>.new()
    xs->push(3)
    testing::expect(pick(xs, 0) == total(xs))
    testing::expect(twice(at(xs, 0)) == 6)
}
"""


def ctx(top="", mid="", b_name="b.kova"):
    return {
        "pkg/kova.toml": TOML.format("app"),
        "pkg/src/app.kova": CTX_A.format(top=top, mid=mid),
        "pkg/src/" + b_name: CTX_B,
        "pkg/src/app.test.kova": CTX_TEST,
    }


NUMS = 'name = "nums"\nversion = "0.1.0"\n'
NUMS_SRC = "pub fn pick(xs: List<u32>, i: usize) u32 {\n    return xs[i]\n}\n"
APP = """import nums

fn main() u8 {
    var xs: List<u32> = List<u32>.new()
    xs->push(1)
    return u8.wrap(nums::pick(xs, 0))
}
"""


TREE = """struct Tree {
    code: u32,
    children: List<Tree>,
}

fn show() String {
    let t: Tree = Tree{ code: 1, children: List<Tree>.new() }
    return "${t}"
}

fn main() u8 {
    return u8.wrap({0}show().len())
}
"""

N1_MAIN = """fn names() usize {
    var xs: List<String> = List<String>.new()
    xs->push("a")
    return xs.len()
}

fn main() u8 {
    return u8.wrap({0}names())
}
"""
N1_EXTRA = """fn other() usize {
    var m: Map<u32, List<String>> = Map<u32, List<String>>.new()
    var ys: List<List<u8>> = List<List<u8>>.new()
    ys->push(List<u8>.new())
    return m.len() + ys.len()
}
"""


def header(code):
    return {
        "pkg/kova.toml": TOML.format("app"),
        "pkg/src/main.kova": "import c\n\n" + TRIM.replace('return ', 'return u8(c::CODE) + '),
        "pkg/c.h": f"enum {{ CODE = {code} }};\n",
    }


def operator_edits():
    """Keep the callers and their positions fixed, including generated callers."""
    def pair(caller, before, after):
        def tree(ops):
            return {'pkg/kova.toml': TOML.format('shop'), 'pkg/src/main.kova': caller, 'pkg/src/ops.kova': ops}
        return tree(before), tree(after), ['build']

    method = SCORE.replace('struct Score', 'struct Score implements Points')
    indirect = '''interface Points {
    fn (p: Self).total() u8
}

fn (p: Score).total() u8 {
    return (p + Score{ v: 2 }).v
}

fn read(p: Points) u8 {
    return p.total()
}

fn apply(f: fn(Score) Score) u8 {
    return f(Score{ v: 9 }).v
}

fn main() u8 {
    let n: u8 = apply(fn(p: Score) Score {
        return p + Score{ v: 2 }
    })
    return n + read(Score{ v: 9 })
}
'''
    order = '''import std

struct Rank implements std::Order {
    n: u8 = 2,
}

fn (a: Rank) < (b: Rank) bool {
    return a.n < b.n
}
'''
    initial = '''import std

fn initial() Rank {
    return Rank{ .. }
}
'''
    generic = initial + '''
fn later<T: std::Order>(a: T, b: T) bool {
    return a >= b
}

fn main() u8 {
    if later(initial(), Rank{ n: 3 }) {
        return 1
    }
    return 0
}
'''
    equal = order.replace('Order', 'Equality').replace(' < ', ' == ')
    by_tens = equal.replace('a.n == b.n', 'a.n / 10 == b.n / 10')
    derived = initial + '''
struct Pair implements std::Equality {
    rank: Rank,
}

fn main() u8 {
    if Pair{ rank: initial() } != Pair{ rank: Rank{ n: 3 } } {
        return 1
    }
    return 0
}
'''
    helper = '''
fn sum(a: u8, b: u8) u8 {
    return a + b
}
'''
    multiply = SCORE.replace(' + ', ' * ')
    factor = '''
fn factor() Score {
    return Score{ v: 2 }
}
'''
    scale = '''
fn (a: Score) * (b: u8) Score {
    return Score{ v: a.v * b + 1 }
}

fn factor() u8 {
    return 2
}
'''
    return {
        'operator-dispatch': pair(indirect, method, method.replace('a.v + b.v', 'a.v - b.v')),
        'operator-order': pair(generic, order, order.replace('a.n < b.n', 'a.n > b.n')),
        'operator-default': pair(generic, order, order.replace('= 2,', '= 4,')),
        'operator-derived': pair(derived, equal, by_tens),
        'operator-added': pair(derived, equal.split('fn (a:')[0], by_tens),
        'inline-operator': pair(TOTAL, SCORE, SCORE.replace('a.v + b.v', 'a.v - b.v')),
        'operator-leaf': pair(TOTAL, SCORE + helper, SCORE.replace('a.v + b.v', 'sum(a.v, b.v)') + helper),
        'operator-overload': pair(TOTAL.replace(' + Score{ v: 2 }', ' * factor()'), multiply + factor, multiply + scale),
    }


def operator_budget(count):
    # Sixteen extra instances would consume an image-wide 8 MiB budget
    # in panic literals alone. They must not change the code of points.
    op = SCORE.replace('Score', 'Score<T>').replace('    return', '''    if a.v == b.v {
        panic("%s")
    }
    return''' % ('x' * (512 * 1024)))
    points = TOTAL.replace('main', 'points').replace('Score', 'Score<u8>')
    terms = []
    for i in range(count):
        ty = f'Score<[{i + 1}]u8>'
        terms.append(f'({ty}{{ v: 3 }} + {ty}{{ v: 1 }}).v')
    value = ' + '.join([*terms, 'points()'])
    return {'pkg/kova.toml': TOML.format('shop'), 'pkg/src/ops.kova': op,
            'pkg/src/main.kova': points + f'\nfn main() u8 {{\n    return {value}\n}}\n'}


def replay_edits():
    """Unchanged callers, with a different comparison, display or library instance."""
    scalar = """fn sample(n: u8) u8 {
    return n
}
"""
    exact = """import std

struct Item implements std::Equality {
    n: u8,
}

fn sample(n: u8) Item {
    return Item{ n: n }
}
"""
    derived = exact.replace('n: n }', 'n: n / 10 }')
    declared = exact + """
fn (a: Item) == (b: Item) bool {
    return a.n / 10 == b.n / 10
}
"""
    custom = exact.replace('std::Equality', 'std::Format') + """
fn (a: Item).format(out: mut String) {
    out->append("item ${a.n}")
}
"""
    compare = """fn main() u8 {
    if sample(3) == sample(4) {
        return 7
    }
    return 9
}
"""
    # Rematerialization must visit score before index and request the
    # generated clone and equality helpers in order among the calls.
    recipes = """import std

struct Label implements std::Equality {
    text: String,
}

fn index() usize {
    return 1
}

fn label(text: String) Label {
    return Label{ text: text.clone() }
}

fn main() u8 {
    var scores: [2]u8 = [0, 0]
    scores[index()] = score()
    let a: Label = label("a")
    let b: ?Label = a.clone()
    if b == a && label("b") != a {
        return scores[1]
    }
    return 0
}
"""
    score = "fn score() u8 {\n    return 9\n}\n"
    # A derived recipe must follow a new operator on a nested field. Both
    # assignment calls have the same signature, so swapping them type-checks.
    nested = """import std

struct Parcel implements std::Equality {
    ticket: Ticket,
}

fn index() usize {
    return 1
}

fn score() usize {
    return 7
}

fn main() u8 {
    var scores: [2]usize = [0, 0]
    scores[index()] = score()
    let a: Parcel = Parcel{ ticket: Ticket{ text: "a", n: 3 } }
    let b: Parcel = a.clone()
    if b.ticket.n != 4 {
        panic("wrong clone")
    }
    if b == a {
        return u8.wrap(scores[1])
    }
    return 9
}
"""
    ticket = """import std

struct Ticket implements std::Cleanup, std::Clone, std::Equality {
    text: String,
    n: usize,
}

fn (_: mut Ticket)->cleanup() {}

fn (t: Ticket).clone() Ticket {
    return Ticket{ text: t.text.clone(), n: t.n + 1 }
}
"""
    operator = """
fn (a: Ticket) == (b: Ticket) bool {
    if a.n != 4 {
        panic("wrong left operand")
    }
    return a.text == b.text
}
"""
    display = """fn main() u8 {
    match "${sample(3)}" {
        "item 3" => return 7
        _ => return 9
    }
}
"""
    library = """import std
import std::base64

fn decode(text: String) List<u8>!std::DecodeError {
    return try base64::decode(text)
}

fn first(xs: []u8) u8 {
    return xs[0]
}

fn main() u8 {
    let n: u8 = u8.wrap(sample(3))
    let items: [2]u8 = [n, n + 1]
    let decoded: List<u8>!std::DecodeError = decode("YWI=")
    if decoded.error == null && usize(first([items[0], n])) == decoded.len() {
        return 7
    }
    return 9
}
"""
    def pair(caller, before, after):
        def tree(data):
            return {'pkg/kova.toml': TOML.format('shop'), 'pkg/src/main.kova': caller, 'pkg/src/data.kova': data}
        return tree(before), tree(after), ['build']

    return {
        'derived-equality': pair(compare, scalar, derived),
        'declared-equality': pair(compare, exact, declared),
        'recipe-order': pair(recipes, score, score.replace('9', '7')),
        'recipe-hooks': pair(nested, ticket, ticket + operator),
        'custom-display': pair(display, scalar, custom),
        'library-instance': pair(library, scalar, scalar.replace('u8', 'u32').replace('return n', 'return n - 1')),
    }


def holes():
    """name: (base files, changed files, forms)."""
    h1 = lambda a, b: {
        "pkg/kova.toml": TOML.format("shop"),
        "pkg/src/old/util/util.kova": H1_UTIL.format(1),
        "pkg/src/fresh/util/util.kova": H1_UTIL.format(2),
        "pkg/src/shop.kova": H1_MAIN.format(a=a, b=b),
    }
    h2 = lambda a, b: {
        "pkg/kova.toml": TOML.format("shop"),
        "pkg/src/old/util/util.kova": H2_OLD,
        "pkg/src/fresh/util/util.kova": H2_FRESH,
        "pkg/src/a.kova": H2_A.format(a),
        "pkg/src/b.kova": H2_B.format(b),
        "pkg/src/c.kova": H2_C,
    }
    inferred = lambda alias: {
        "pkg/kova.toml": TOML.format("shop"),
        "pkg/src/old/util/util.kova": H2_OLD,
        "pkg/src/fresh/util/util.kova": H2_FRESH,
        "pkg/src/factory.kova": H2_B.format("shop::fresh::util"),
        "pkg/src/main.kova": f"import shop::old::util{alias}\n\n" + """fn main() u8 {
    let t = make()
    return u8.wrap(t.a)
}
""",
    }
    # A public return type the caller can name only after the manifest edit.
    app = TOML.format('shop') + '\n[deps]\napi = { path = "../api" }\n'
    util = 'util = { path = "../util" }\n'
    caller = {
        'pkg/kova.toml': app,
        'pkg/src/main.kova': 'import api\n\nfn main() u8 {\n    let t = api::make()\n    return u8.wrap(t.a)\n}\n',
    }
    private = {
        **caller,
        'api/kova.toml': TOML.format('api'),
        'api/src/api.kova': H2_B.format('api::util').replace('fn make', 'pub fn make'),
        'api/src/util/util.kova': H2_OLD,
    }
    transitive = {
        **caller,
        'api/kova.toml': TOML.format('api') + '\n[deps]\n' + util,
        'api/src/api.kova': H2_B.format('util').replace('fn make', 'pub fn make'),
        'util/kova.toml': TOML.format('util'),
        'util/src/util.kova': H2_OLD,
    }

    # An extra slot moves the display entry used by the inherited format dispatch.
    dispatch = WITNESS.replace('    return "${s.area()}"', '    var out = ""\n    s.format(mut out)\n    return out')
    wider = (dispatch.replace('interface Shape {', 'interface Shape {\n    fn (s: Self).size() u32')
             + '\nfn (s: Square).size() u32 {\n    return s.side\n}\n')
    # Recovery treats the reserved word as a reference to the refused constant,
    # even before its declaration. Without it the very same token is a literal.
    answer = 'pub fn answer() bool {\n    return true\n}\n'
    one = lambda text, name="shop": {"pkg/kova.toml": TOML.format(name), "pkg/src/main.kova": text}
    wire = {'pkg/kova.toml': TOML.format('shop'), 'pkg/src/line.test.kova': WIRE}
    crc = lambda export: {**one(CRC), 'pkg/src/io.kova': export}
    array = H7_MAIN.replace('List<kinds::P>', 'List<[2]kinds::P>').replace('xs->push(p)', 'xs->push([p, p])')
    h7 = lambda extra, extra_make, main=H7_MAIN: {
        "pkg/kova.toml": TOML.format("shop"),
        "pkg/src/kinds/kinds.kova": H7_TYPES.format(extra) + "\n" + H7_MAKE.format(extra_make),
        "pkg/src/main.kova": main,
    }
    return {
        "H1": (h1("shop::fresh::util", "shop::old::util as old_util"), h1("shop::fresh::util as old_util", "shop::old::util"), ["build"]),
        "H2": (h2("shop::old::util", "shop::fresh::util"), h2("shop::fresh::util", "shop::old::util"), ["build"]),
        "H3": (one(H3.format("type")), one(H3.format("kind")), ["build"]),
        # Both readers rename their field slot, moving a call in the concrete body and the generic instance.
        "wire-local": (wire, {**wire, 'pkg/src/other.kova': 'pub fn slot_0() u32 {\n    return 1\n}\n'}, ['test']),
        "H4": (one(H4.format(0)), one(H4.format(1)), ["build"]),
        **replay_edits(),
        **operator_edits(),
        "operator-budget": (operator_budget(0), operator_budget(16), ["build"]),
        "H5a": (one(PICK.format("")), one(PICK.format("    // one\n\n    // two\n")), ["build"]),
        "H6": (one(H6.format("missing(1)")), one(H6.format("1")), ["build"]),
        "reserved-name": (one(answer + "\nconst true: u32 = 1\n"), one(answer), ["check"]),
        "inferred-import": (inferred(""), inferred(" as other"), ["build"]),
        "public-import": (private, {**private, 'api/kova.toml': TOML.format('api') + 'public = ["util"]\n'}, ["check"]),
        "direct-import": (transitive, {**transitive, 'pkg/kova.toml': app + util}, ["check"]),
        "early-error": (one(H6.format("1") + "\nfn bad() Bad {\n    return 1\n}\n"), one(H6.format("1")), ["build"]),
        "format": (one(WITNESS.replace("side: 2", "side:2")), one(WITNESS), ["build"]),
        "std-method": (one(TRIM), {**one(TRIM), "pkg/src/label.kova": LABEL}, ["build"]),
        "std-context": (one(MEMBER), {**one(MEMBER), "pkg/src/label.kova": GET}, ["build"]),
        "std-operator": (one(DURATION), one(DURATION.replace("a.span + b", "a.span + b + b")), ["build"]),
        "add-operator": (one(TRIM), one(DURATION.replace('return u8(d.span / 1ms)',
                                                         'return u8(d.span / 1ms) + u8.wrap(" x ".trim().len())')), ["build"]),
        "std-reader": (one(READER), one(READER.replace("+= 1", "+= 2")), ["build"]),
        "std-default": (one(READER), one(READER.replace("= 1,", "= 2,")), ["build"]),
        "std-reach": (one(REACH), {**one(REACH), "pkg/src/extra.kova": JSON}, ["build"]),
        "std-export": (crc(IO_EXPORT.replace(", io: std::Io", "")), crc(IO_EXPORT), ["build"]),
        "twin-path": (one(TWIN_PATH.replace("{0}", "")), one(TWIN_PATH.replace("{0}", "#also_mut\n")), ["check"]),
        "optional-default": (one(OPTIONAL_DEFAULT), one(OPTIONAL_DEFAULT.replace("= 1,", "= 2,")), ["build"]),
        "generic-default": (one(GENERIC_DEFAULT), one(GENERIC_DEFAULT.replace("= 1", "= 2")), ["build"]),
        "format-dispatch": (one(dispatch), one(wider), ["build"]),
        "witness-display": (one(WITNESS), one(WITNESS.replace("${s.area()}", "${s}")), ["build"]),
        "H7": (h7("", ""), h7("\n    pub y: u32,", ", y: 2"), ["build"]),
        "H7-array": (h7("", "", array), h7("\n    pub y: u32,", ", y: 2", array), ["build"]),
        # Adding a drop elsewhere must not change the code of `names`.
        "N1-cleanup-ids": ({"pkg/kova.toml": TOML.format("shop"), "pkg/src/main.kova": N1_MAIN.replace("{0}", "")}, {"pkg/kova.toml": TOML.format("shop"), "pkg/src/main.kova": N1_MAIN.replace("{0}", "other() + "), "pkg/src/aa.kova": N1_EXTRA}, ["build"]),
        "recursive-visit": (one(TREE.replace("{0}", "")), {**one(TREE.replace("{0}", "other() + ")), "pkg/src/aa.kova": N1_EXTRA}, ["build"]),
        # Context: same bodies, different context.
        "ctx-comment-top": (ctx(), ctx(top="// a comment line\n"), ["test", "build", "run"]),
        "ctx-line-above": (ctx(), ctx(mid="\n// a line between bodies\n"), ["test", "build"]),
        "ctx-file-renamed": (ctx(), ctx(b_name="c.kova"), ["test", "build"]),
        "ctx-system-link": (ctx(), {**ctx(), "pkg/src/probe.kova": "export c fn probe() u32 {\n    return 0\n}\n"}, ["build"]),
        "ctx-header": (header(1), header(2), ["build"]),
        "ctx-use": (one(WARN.format("1")), one(WARN.format("value()")), ["build"]),
        "ctx-file-order": (ctx(), ctx(b_name="aa.kova"), ["test", "build"]),
    }

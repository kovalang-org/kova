"""An operand kept while a later one changes the place it named, in every place that evaluates two operands.

A case is a payload, up to two `?` around it, where the place lies, how it is lent, what changes it, and what takes both operands. The first
operand is what the place held before the later one ran, so each case knows its value without a model. A run takes a sample of the {count} cases."""
import functools
import itertools
import random
import re

from mixed_area import Area, Function

KIT = '''import std

pub struct Flat implements std::Equality {
    a: u64,
    b: u64,
    c: u64,
    d: u64,
}

pub struct Six implements std::Equality {
    a: u64,
    b: u64,
    c: u64,
    d: u64,
    e: u64,
    f: u64,
}

pub struct Rec implements std::Equality {
    at: [2]u64,
    n: u64,
}

pub struct Inn implements std::Equality {
    q: ?[2]u64,
    n: u64,
}

pub enum Shape implements std::Equality {
    One {
        at: [2]u64,
    },
    Two {
        n: u64,
    },
}

pub struct Named implements std::Equality {
    name: String,
    at: [2]u64,
}

pub enum Fail implements std::Error {
    Bad,
}

pub struct Two<X> {
    a: X,
    b: u64,
}

pub struct Hold<X> {
    n: u64,
    f: X,
}

pub fn (h: Hold<X>).get() X in h {
    return h.f
}

pub fn (h: mut Hold<X>)->place() mut X in h {
    return h.f
}

pub fn (h: mut Hold<X>)->turn(y: own X) u64 {
    h.f = own y
    return 7
}

pub enum Em<X> {
    None,
    Both {
        a: X,
        b: u64,
    },
}

pub fn look<X>(x: X) X in x {
    return x
}

pub fn slot<X>(x: mut X) mut X in x {
    return x
}

pub fn some<X>(x: X, yes: bool) ?X in x {
    if yes {
        return x
    }
    return null
}

pub fn may<X>(x: X, yes: bool) X!Fail in x {
    if yes {
        return x
    }
    return Fail.Bad
}

pub fn nth<X>(x: mut X, _: u64) mut X in x {
    return x
}

pub fn poke<X>(x: mut X, y: own X) u64 {
    x.* = own y
    return 7
}

pub fn owned<X>(x: own X, n: u64) Two<X> {
    stir(n)
    return Two<X>{ a: own x, b: n }
}

pub fn stir(n: u64) u64 {
    let xs = [160]u64.filled(n)
    var sum: u64 = 0
    for x in xs {
        sum += x
    }
    return sum
}

pub fn mk_num(n: u64) u64 {
    return n
}

pub fn mk_flat(n: u64) Flat {
    return Flat{ a: n, b: n + 1, c: n + 2, d: n + 3 }
}

pub fn mk_six(n: u64) Six {
    return Six{ a: n, b: n + 1, c: n + 2, d: n + 3, e: n, f: n }
}

pub fn mk_arr(n: u64) [2]u64 {
    return [n, n + 1]
}

pub fn mk_tiny(n: u64) [3]u8 {
    return [u8(n), u8(n + 1), u8(n + 2)]
}

pub fn mk_rec(n: u64) Rec {
    return Rec{ at: [n, n + 1], n: n + 2 }
}

pub fn mk_row(n: u64) [2]Flat {
    return [mk_flat(n), mk_flat(n + 4)]
}

pub fn mk_inn(n: u64) Inn {
    return Inn{ q: [n, n + 1], n: n }
}

pub fn mk_shape(n: u64) Shape {
    return Shape.One{ at: [n, n + 1] }
}

pub fn mk_text(n: u64) String {
    return "text ${n}"
}

pub fn mk_named(n: u64) Named {
    return Named{ name: "name ${n}", at: [n, n + 1] }
}

pub fn mk_list(n: u64) List<u64> {
    return List<u64>.from([n, n + 1])
}

pub fn dig_num(_: u64, x: u64) u64 {
    return x
}

pub fn dig_flat(_: u64, x: Flat) u64 {
    return ((x.a * 31 + x.b) * 31 + x.c) * 31 + x.d
}

pub fn dig_six(_: u64, x: Six) u64 {
    return ((((x.a * 31 + x.b) * 31 + x.c) * 31 + x.d) * 31 + x.e) * 31 + x.f
}

pub fn dig_arr(_: u64, x: [2]u64) u64 {
    return x[0] * 31 + x[1]
}

pub fn dig_tiny(_: u64, x: [3]u8) u64 {
    return (u64(x[0]) * 31 + u64(x[1])) * 31 + u64(x[2])
}

pub fn dig_rec(_: u64, x: Rec) u64 {
    return (x.at[0] * 31 + x.at[1]) * 31 + x.n
}

pub fn dig_row(_: u64, x: [2]Flat) u64 {
    return dig_flat(0, x[0]) * 7 + dig_flat(0, x[1])
}

pub fn dig_inn(_: u64, x: Inn) u64 {
    let q: ?[2]u64 = x.q
    if q == null {
        return x.n
    }
    return x.n * 5 + dig_arr(0, q)
}

pub fn dig_shape(_: u64, x: Shape) u64 {
    match x {
        Shape.One => return dig_arr(0, x.at)
        Shape.Two => return x.n
    }
}

pub fn dig_text(_: u64, x: String) u64 {
    var t: u64 = 0
    for b in x.bytes() {
        t = (t * 31 + u64(b)) % 1000003
    }
    return t
}

pub fn dig_named(_: u64, x: Named) u64 {
    return dig_text(0, x.name) * 7 + dig_arr(0, x.at)
}

pub fn dig_list(_: u64, x: List<u64>) u64 {
    return x[0] * 31 + x[1]
}

pub struct Big implements std::Equality {
    at: [40]u64,
}

pub enum Kind implements std::Equality {
    A,
    B,
    C,
}

pub struct Eq<X: std::Equality> implements std::Equality {
    a: X,
    b: u64,
}

pub fn mk_big(n: u64) Big {
    var b = Big{ at: [40]u64.filled(n) }
    b.at[39] = n + 3
    return b
}

pub fn dig_big(_: u64, x: Big) u64 {
    return x.at.sum()
}

pub fn mk_vec(n: u64) u64x4 {
    return u64x4.filled(n)
}

pub fn dig_vec(_: u64, x: u64x4) u64 {
    return x.sum()
}

pub fn mk_kind(n: u64) Kind {
    if n % 2 == 0 {
        return Kind.A
    }
    if n % 5 == 0 {
        return Kind.B
    }
    return Kind.C
}

pub fn dig_kind(_: u64, x: Kind) u64 {
    match x {
        Kind.A => return 1
        Kind.B => return 2
        Kind.C => return 3
    }
}

pub fn mk_flt(n: u64) f32 {
    return f32(n)
}

pub fn dig_flt(_: u64, x: f32) u64 {
    return u64(x)
}

pub fn mk_opts(n: u64) [2]?u64 {
    return [n, null]
}

pub fn dig_opts(_: u64, x: [2]?u64) u64 {
    return (x[0] ?? 77) * 3 + (x[1] ?? 5)
}

pub fn fails(n: u64) u64!Fail {
    if n == 99 {
        return Fail.Bad
    }
    return n
}

pub fn perhaps<X>(x: own X) ?X {
    if stir(1) == 3 {
        return null
    }
    return x
}

pub fn result<X>(x: own X) X!Fail {
    if stir(1) == 3 {
        return Fail.Bad
    }
    return x
}

pub fn need(got: u64, want: u64) {
    if got != want {
        panic("got ${got}, want ${want}")
    }
}

pub fn change_map<X>(m: mut Map<u64, X>, y: own X) u64 {
    m->put(1, own y)
    return 7
}

pub fn call(f: fn() u64) u64 {
    return f()
}

pub fn with<X>(x: mut X, f: fn(mut X) u64) u64 {
    return f(mut x)
}

pub fn (h: Hold<X>).also(n: u64) u64 {
    stir(n)
    return h.n + n
}

pub struct Tri<X> {
    a: X,
    b: u64,
    c: X,
}

pub fn poke2<X>(x: mut X, y: own X, n: u64) u64 {
    stir(n)
    x.* = own y
    return n
}
'''
PAY = {'num': 'u64', 'flat': 'Flat', 'six': 'Six', 'arr': '[2]u64', 'tiny': '[3]u8', 'rec': 'Rec', 'row': '[2]Flat', 'inn': 'Inn', 'shape': 'Shape', 'text': 'String', 'named': 'Named', 'list': 'List<u64>', 'big': 'Big', 'vec': 'u64x4', 'kind': 'Kind', 'flt': 'f32', 'opts': '[2]?u64'}


def kit_of(pays):
    """The kit with what these payloads need. All of it is `pub`: a case uses some."""
    out = [KIT]
    for p in pays:
        T = PAY[p]
        for k in (0, 1, 2):
            D, n, inner = '?' * k + T, p + 'o' * k, p + 'o' * (k - 1)
            if k: out.append(f'''pub fn mk_{n}(n: u64) {D} {{
    return mk_{inner}(n)
}}

pub fn dig_{n}(_: u64, x: {D}) u64 {{
    if x == null {{
        return {90000 + k}
    }}
    return dig_{inner}(0, x) + {k}
}}
''')
            out.append(f'''pub fn pair_{n}(n: u64) {D} {{
    return mk_{n}(1 + n % 7)
}}

pub fn both_{n}(_: u64, x: {D}, n: u64) u64 {{
    stir(n)
    return dig_{n}(0, x) * 10 + n
}}

pub fn three_{n}(n: u64, x: {D}, y: {D}) u64 {{
    stir(n)
    return dig_{n}(0, x) * 10 + dig_{n}(0, y) % 2 * 0 + n
}}

pub fn two_{n}(_: u64, x: Two<{D}>) u64 {{
    stir(1)
    return dig_{n}(0, x.a) * 10 + x.b
}}

pub fn later_{n}(x: Two<{D}>, n: u64) u64 {{
    stir(n)
    return dig_{n}(0, x.a) * 10 + n
}}

pub iterator walk_{n}(_: u64, x: {D}, n: u64) Two<{D}> {{
    stir(n)
    yield Two<{D}>{{ a: x{'.clone()' if p in ('text', 'named', 'list') else ''}, b: n }}
}}
''')
    return '\n'.join(out)


def homes(p, w):
    X = '?' * w + PAY[p]; n = p + 'o' * w; f, l = f'mk_{n}(1)', f'mk_{n}(5)'
    # name, before, open, A forms (expr, extra wraps), C forms, close
    lend = lambda pl, m=True: [('name', pl, 0), ('look', f'look({pl})', 0), ('some', f'some({pl}, true)', 1)] + ([('slot', f'slot(mut {pl})', 0)] if m else [])
    yield 'var', [f'var v: {X} = {f}'], [], lend('v'), {'poke': f'poke(mut v, {l})', 'anon': f'with(mut v, fn(x: mut {X}) u64 {{ return poke(mut x, {l}) + 0 }})'}, []
    yield 'boundmut', [f'var v: {X} = {f}', f'let vv: mut {X} = mut v'], [], lend('vv'), {'poke': f'poke(mut vv, {l})'}, []
    if w < 2:
        yield 'narrowed', [f'var q: ?{X} = perhaps({f})'], ['if q != null {'], lend('q') + [('lookpart', 'look(q)', 0)], {'null': 'poke(mut q, null)', 'poke': f'poke(mut q, {l})'}, ['}']
        yield 'narrowedfield', [f'var h: Hold<?{X}> = Hold<?{X}>{{ n: 1, f: perhaps({f}) }}'], ['if h.f != null {'], lend('h.f') + [('get', 'h.get()', 1)], {'null': 'h->turn(null)', 'poke': f'h->turn({l})'}, ['}']
    yield 'arm', [f'var e: Em<{X}> = Em<{X}>.Both{{ a: {f}, b: 3 }}'], ['match e {', f'Em<{X}>.Both => {{'], lend('e.a'), {'none': f'poke(mut e, Em<{X}>.None)', 'poke': f'poke(mut e.a, {l})'}, ['}', f'Em<{X}>.None => {{}}', '}']
    yield 'loop', [f'var ls: [2]{X} = [{f}, {f}]'], ['for x in mut ls {'], lend('x'), {'poke': f'poke(mut x, {l})'}, ['}']
    yield 'erred', [f'var r9: {X}!Fail = result({f})'], ['if r9.error == null {'], lend('r9'), {'poke': f'poke(mut r9, {l})', 'bad': 'poke(mut r9, Fail.Bad)'}, ['}']
    yield 'deep', [f'var d: [2][2]{X} = [[{f}, {f}], [{f}, {f}]]', 'let i: usize = usize(stir(0))'], [], lend('d[i + 1][i]') + [('row', 'look(d[i + 1])[i]', 0), ('rowget', 'look(d)[i + 1].get(i)', 1)], {'poke': f'poke(mut d[i + 1][i], {l})', 'row': f'poke(mut d[i + 1], [{l}, {l}])', 'all': f'poke(mut d, [[{l}, {l}], [{l}, {l}]])'}, []
    yield 'part', [f'var t: Two<Two<{X}>> = Two<Two<{X}>>{{ a: Two<{X}>{{ a: {f}, b: 2 }}, b: 3 }}'], [], lend('t.a.a') + [('of', 'look(t).a.a', 0), ('of2', 'look(t.a).a', 0), ('mof', 'slot(mut t).a.a', 0)], {'poke': f'poke(mut t.a.a, {l})', 'mid': f'poke(mut t.a, Two<{X}>{{ a: {l}, b: 2 }})'}, []
    if p not in ('text', 'named', 'list'):
        yield 'map', [f'var m: Map<u64, {X}> = Map<u64, {X}>.new()', f'm->put(1, {f})'], [], [('mget', 'm.get(1)', 1), ('mor', f'(m.get(1) ?? {l})', 0)], {'put': f'change_map(mut m, {l})'}, []
        yield 'listget', [f'var ls: List<{X}> = List<{X}>.from([{f}, {f}])'], [], [('lget', 'ls.get(1)', 1), ('lat', 'ls[1]', 0), ('last', 'ls.last()', 1)], {'poke': f'poke(mut ls[1], {l})', 'whole': f'poke(mut ls, List<{X}>.from([{l}, {l}]))'}, []

def ctxs(p, D, nd, A, C, wd):
    """name, lines (each checks itself), extra functions; F is the wanted digest"""
    F, d = f'dig_{nd}(0, mk_{nd}(1))', f'dig_{nd}(0, '
    if wd > 2: return
    TT = f'Two<{D}>'; lit = f'{TT}{{ a: {A}, b: {C} }}'
    ok = lambda r: [f'need({d}{r}.a), {F})', f'need({r}.b, 7)']
    yield 'struct', [f'let r: {TT} = {lit}', 'stir(1)', *ok('r')]
    yield 'three', [f'let r: Tri<{D}> = Tri<{D}>{{ a: {A}, b: {C}, c: {A} }}', 'stir(1)', *ok('r')]
    yield 'fallible', [f'let r: {TT} = {TT}{{ a: {A}, b: try fails({C}) }}', 'stir(1)', *ok('r')]
    yield 'opt lit', [f'let r: Two<?{TT}> = Two<?{TT}>{{ a: {lit}, b: 1 }}', 'stir(1)', 'let ra = r.a', 'if ra == null {', 'panic("none")', '}', *ok('ra')]
    yield 'items', [f'let r: [2]{TT} = [{TT}{{ a: {A}, b: 7 }}, {TT}{{ a: {A}, b: {C} }}]', 'stir(1)', *ok('r[0]'), *ok('r[1]')]
    yield 'opt items', [f'let r: [2]?{D} = [{A}, pair_{nd}({C})]', 'stir(1)', 'let r0 = r[0]', 'if r0 == null {', 'panic("none")', '}', f'need({d}r0), {F})'] if wd == 0 else None
    yield 'deep lit', [f'let r: Two<?Two<{D}>> = Two<?Two<{D}>>{{ a: {TT}{{ a: {A}, b: 7 }}, b: {C} }}', 'stir(1)', 'let ra = r.a', 'if ra == null {', 'panic("none")', '}', *ok('ra')]
    yield 'arr in lit', [f'let r: Two<[2]{D}> = Two<[2]{D}>{{ a: [{A}, {A}], b: {C} }}', 'stir(1)', f'need({d}r.a[0]), {F})', f'need({d}r.a[1]), {F})']
    yield 'pushed', [f'var l: List<{TT}> = List<{TT}>.new()', f'l->push({lit})', 'stir(1)', *ok('l[0]')]
    yield 'result', [f'let r = Two<{TT}!Fail>{{ a: {lit}, b: 1 }}', 'stir(1)', 'let ra = r.a', 'if ra.error != null {', 'panic("bad")', '}', *ok('ra')]
    yield 'equal', [f'let same = {A} == pair_{nd}({C})', 'if !same {', 'panic("differs")', '}']
    yield 'unequal', [f'if {A} != pair_{nd}({C}) {{', 'panic("differs")', '}']
    yield 'equal flipped', [f'if pair_{nd}(7) != {A} || {C} != 7 {{', 'panic("differs")', '}']
    yield 'and', [f'if {A} == mk_{nd}(1) && {C} == 7 {{', 'stir(1)', '} else {', 'panic("differs")', '}']
    yield 'equal literals', [f'let same = Eq<{D}>{{ a: {A}, b: 7 }} == Eq<{D}>{{ a: mk_{nd}(1), b: {C} }}', 'if !same {', 'panic("differs")', '}']
    yield 'equal own literal', [f'let same = Eq<{D}>{{ a: {A}, b: {C} }} == Eq<{D}>{{ a: mk_{nd}(1), b: 7 }}', 'if !same {', 'panic("differs")', '}']
    yield 'literal arg', [f'need(two_{nd}(0, {TT}{{ a: {A}, b: 7 }}), {F} * 10 + 7)', f'need({C}, 7)']
    yield 'literal, then arg', [f'need(later_{nd}({TT}{{ a: {A}, b: 7 }}, {C}), {F} * 10 + 7)']
    yield 'literal receiver', [f'need(Hold<{D}>{{ n: 1, f: {A} }}.also({C}), 8)']
    yield 'args', [f'need(both_{nd}(0, {A}, {C}), {F} * 10 + 7)']
    yield 'args3', [f'need(three_{nd}(7, {A}, pair_{nd}({C})), {F} * 10 + 7)']
    yield 'indirect', [f'let g: fn(u64, {D}, u64) u64 = both_{nd}', f'need(g(0, {A}, {C}), {F} * 10 + 7)']
    yield 'owned', [f'let r: {TT} = owned({A}, {C})', 'stir(1)', *ok('r')]
    yield 'walk', [f'for z in walk_{nd}(0, {A}, {C}) {{', *ok('z'), '}']
    yield 'default', [f'let r: Two<{D[1:]}> = Two<{D[1:]}>{{ a: {A} ?? mk_{nd[:-1]}(4), b: {C} }}', 'stir(1)', f'need(dig_{nd[:-1]}(0, r.a) + {wd}, {F})', 'need(r.b, 7)'] if wd else None
    yield 'default later', [f'let zero: ?u64 = null', f'let r: {TT} = {TT}{{ a: {A}, b: zero ?? {C} }}', 'stir(1)', *ok('r')]
    yield 'let', [f'let r: {D} = {A}', f'let b: u64 = {C}', 'stir(1)', f'need({d}r) * 10 + b, {F} * 10 + 7)']
    yield 'let literal', [f'let r = {TT}{{ a: {A}, b: 7 }}', f'let b: u64 = {C}', 'stir(1)', *ok('r'), 'need(b, 7)']
    yield 'let once', [f'let r: {D}', 'if stir(1) == 160 {', f'r = {A}', '} else {', f'r = {A}', '}', f'let b: u64 = {C}', 'stir(1)', f'need({d}r) * 10 + b, {F} * 10 + 7)']
    yield 'replace', [f'var z: {D} = mk_{nd}(3)', f'need(poke2(mut z, {A}, {C}), 7)', f'need({d}z), {F})']
    yield 'store item', [f'var z: [2]{D} = [mk_{nd}(3), mk_{nd}(3)]', f'z[1] = {A}', f'need({C}, 7)', f'need({d}z[1]), {F})']
    yield 'store late', [f'var z: Two<{TT}> = Two<{TT}>{{ a: {TT}{{ a: mk_{nd}(3), b: 7 }}, b: 7 }}', f'nth(mut z, {C}).a.a = {A}', *ok('z.a')]
    yield 'store late literal', [f'var z: {TT} = {TT}{{ a: mk_{nd}(3), b: 7 }}', f'nth(mut z, {C}).* = {TT}{{ a: {A}, b: 7 }}', *ok('z')]
    yield 'store late array', [f'var z: Two<[2]{D}> = Two<[2]{D}>{{ a: [mk_{nd}(3), mk_{nd}(3)], b: 7 }}', f'nth(mut z, {C}).a = [{A}, {A}]', f'need({d}z.a[1]), {F})']
    yield 'text', [f'let s: String = "${{{A}}} ${{{C}}}"', f'let ws: String = "${{mk_{nd}(1)}} 7"', 'if s != ws {', 'panic("got ${s}, want ${ws}")', '}']
    yield 'text3', [f'let s: String = "x${{{A}}}${{{C}}}${{{A}}}"', f'if !s.starts_with("x${{mk_{nd}(1)}}7") {{', 'panic("got ${s}")', '}']
    yield 'return', [f'let r: {TT} = ret@(0, mut $)', *ok('r')]


@functools.lru_cache(4)
def cases(p):
    """Every case of a payload: its lines, but `@` where its number goes."""
    out = []
    for w in (0, 1, 2):
        for home, before, open_, lent, changes, close in homes(p, w):
            for (_, A, k), C in itertools.product(lent, changes.values()):
                for wd in range(w + k, min(3, w + k + 2)):
                    D, nd = '?' * wd + PAY[p], p + 'o' * wd
                    for name, lines in ctxs(p, D, nd, A, C, wd):
                        if lines is None: continue
                        fn = []
                        if name == 'return':
                            if home != 'var': continue
                            fn = [f'fn ret@(_: u64, v: mut {"?" * w + PAY[p]}) Two<{D}> {{', f'    return Two<{D}>{{ a: {A}, b: {C} }}', '}', '']
                            lines = [l.replace('$', 'v') for l in lines]
                        fails = any('try ' in l for l in lines)
                        out.append([f'fn case@(){" !Fail" if fails else ""} {{', *('    ' + l for l in [*before, *open_, *lines, *close]), '}', '', *fn,
                                    'test "f@" {', f'    {"try " if fails else ""}case@()', '}'])
    return out


class Operands(Area):
    name = 'operands'
    size = 150
    pays = list(PAY)

    def numbers(self, seed, start, size):
        """A package has one payload, and so a small kit. A number is its payload's place in PAY and the case's among the payload's."""
        p = start // self.size % len(PAY)
        return sorted(p * 100000 + i for i in random.Random(f'{seed}/operands/{start}').sample(range(len(cases(self.pays[p]))), size))

    def prelude(self, functions):
        return kit_of(sorted({self.pays[f.number // 100000] for f in functions}))

    def made(self, seed, number, drop=()):
        return Function(number, [l.replace('@', str(number)) for l in cases(self.pays[number // 100000])[number % 100000]])


AREA = Operands()

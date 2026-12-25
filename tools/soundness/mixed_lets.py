"""Every kind of `let` (`T`, `?T`, `T!E`, `?T!E`) from every source that fits it (a place, a view, a writable view, a writable name, `??`, `try`), and what is
done with it, for five payloads, generic or not. Each function is run with a value, a null and an error. The grid is small, so a run has all of it."""
import itertools

from mixed_area import Area, Function

PAY = {  # payload -> (type, its declaration, a new one from n, the number it holds times 11)
    'rec': ('Rec', 'struct Rec {\n    x: u64,\n    at: [4]u64,\n}', 'Rec{ x: n, at: [n, 3, 5, 9] }', 'return v.x * 10 + v.at[0]'),
    'own': ('Own', 'struct Own {\n    s: String,\n    at: [2]u64,\n}', 'Own{ s: "s${n}", at: [n, 3] }', 'return u64(v.s.len()) * 0 + v.at[0] * 11'),
    'enum': ('Either', 'enum Either {\n    Many {\n        at: [2]u64,\n    },\n    One {\n        n: u64,\n    },\n}', 'Either.Many{ at: [n * 10, n] }',
             'match v {\n        Either.Many => return v.at[0] + v.at[1]\n        Either.One => return v.n\n    }'),
    'big': ('Big', 'struct Big {\n    a: u64,\n    b: u64,\n    c: u64,\n    d: u64,\n    e: u64,\n    f: u64,\n    g: u64,\n    h: u64,\n    i: u64,\n}', 'Big{ a: n * 10, b: n, c: 3, d: 4, e: 5, f: 6, g: 7, h: 8, i: 9 }',
            'return v.a + v.b'),
    'small': ('Small', 'struct Small {\n    a: u64,\n}', 'Small{ a: n * 10 + n }', 'return v.a')}
KIT = '''import std

pub enum Fail implements std::Error {
    Bad,
}

pub struct Crat<T> {
    v: T,
    q: ?T,
    r: ?T,
}

pub fn look<T>(x: T) T in x {
    return x
}

pub fn slot<T>(x: mut T) mut T in x {
    return x
}

pub fn olook<T>(x: ?T) ?T in x {
    return x
}

pub fn oslot<T>(x: mut ?T) mut ?T in x {
    return x
}

pub fn some<T>(x: T, yes: bool) ?T in x {
    if yes {
        return x
    }
    return null
}

pub fn msome<T>(x: mut T, yes: bool) ?mut T in x {
    if yes {
        return x
    }
    return null
}

pub fn may<T>(x: T, yes: bool) T!Fail in x {
    if yes {
        return x
    }
    return Fail.Bad
}

pub fn mmay<T>(x: mut T, yes: bool) mut T!Fail in x {
    if yes {
        return x
    }
    return Fail.Bad
}

pub fn osm<T>(x: ?T, yes: bool) ?T!Fail in x {
    if yes {
        return x
    }
    return Fail.Bad
}

pub fn mosm<T>(x: mut ?T, yes: bool) mut ?T!Fail in x {
    if yes {
        return x
    }
    return Fail.Bad
}

// Overwrites the stack that a call before it used.
pub fn over(n: u64) u64 {
    var a: [64]u64 = [64]u64.filled(n + 7)
    a[usize(n % 64)] = 3
    var t: u64 = 0
    for x in a {
        t += x
    }
    return t
}
'''
for name, (T, declared, new, held) in PAY.items():
    KIT += f'''
pub {declared}

pub struct Crat{T} {{
    v: {T},
    q: ?{T},
    r: ?{T},
}}

pub fn id_{name}(_: u64, v: {T}) u64 {{
    {held}
}}

pub fn made_{name}(n: u64) {T} {{
    return {new}
}}

pub fn opt_{name}(w: u64) ?{T} {{
    if w == 1 {{
        return null
    }}
    return made_{name}(5)
}}
'''
# source -> (text, what it gives: V a value, O an optional, R a result, S a result of an optional; what it is in world w: 7 is in `v`, 5 or null in `q`)
SOURCES = {
    'v': ('b.v', 'V', lambda w, q: 7), 'look': ('look(b.v)', 'V', lambda w, q: 7), 'slot': ('slot(mut b.v)', 'V', lambda w, q: 7),
    'q': ('b.q', 'O', lambda w, q: q), 'olook': ('olook(b.q)', 'O', lambda w, q: q), 'oslot': ('oslot(mut b.q)', 'O', lambda w, q: q),
    'some': ('some(b.v, w != 1)', 'O', lambda w, q: None if w == 1 else 7), 'msome': ('msome(mut b.v, w != 1)', 'O', lambda w, q: None if w == 1 else 7),
    'may': ('may(b.v, w != 2)', 'R', lambda w, q: 'error' if w == 2 else 7), 'mmay': ('mmay(mut b.v, w != 2)', 'R', lambda w, q: 'error' if w == 2 else 7),
    'osm': ('osm(b.q, w != 2)', 'S', lambda w, q: 'error' if w == 2 else q), 'mosm': ('mosm(mut b.q, w != 2)', 'S', lambda w, q: 'error' if w == 2 else q),
    'name': ('name{n}(0, mut b.v)', 'O', lambda w, q: 7),
    'default': ('olook(b.q) ?? b.v', 'V', lambda w, q: q or 7), 'default some': ('some(b.v, w != 1) ?? look(b.v)', 'V', lambda w, q: 7),
    'try may': ('try may(b.v, w != 2)', 'V', lambda w, q: 'error' if w == 2 else 7), 'try mmay': ('try mmay(mut b.v, w != 2)', 'V', lambda w, q: 'error' if w == 2 else 7),
    'try osm': ('try osm(b.q, w != 2)', 'O', lambda w, q: 'error' if w == 2 else q), 'try mosm': ('try mosm(mut b.q, w != 2)', 'O', lambda w, q: 'error' if w == 2 else q)}
FITS = {'V': 'VORS', 'O': 'OS', 'R': 'RS', 'S': 'S'}
USES = ('test', 'return', 'return a view', 'store', 'twice', 'no let')


def type_of(kind, T):
    return {'V': T, 'O': '?' + T, 'R': T + '!Fail', 'S': f'?{T}!Fail'}[kind]


def rows():
    for pay, generic, source, use in itertools.product(PAY, (True, False), SOURCES, USES):
        gives = SOURCES[source][1]
        for kind in FITS[gives]:
            if use == 'store' and (pay == 'own' or kind in 'RS') or use == 'return a view' and kind not in 'VO' or use == 'no let' and kind != gives:
                continue
            yield pay, generic, source, kind, use


ROWS = list(rows())


def made(n):
    pay, generic, source, kind, use = ROWS[n]
    text, gives, holds = SOURCES[source]
    text = text.format(n=n)
    C = PAY[pay][0]
    T, crate, whole = ('T', 'Crat<T>', f'Crat<{C}>') if generic else (C, f'Crat{C}', f'Crat{C}')
    named = [f'fn name{n}{"<T>" if generic else ""}(_: u64, x: mut {T}) ?mut {T} in x {{', '    return x', '}', ''] if source == 'name' else []
    mut = 'mut ' if 'mut ' in text or use == 'store' else ''
    dot = '->' if mut else '.'
    if use == 'no let':
        lines = [f'return {text}']
    elif use == 'twice':
        lines = [f'let y: {type_of(kind, T)} = {text}', f'let x: {type_of(kind, T)} = y']
    else:
        lines = [f'let x: {type_of(kind, T)} = {text}']
    fails, view, ident, r = 'u64!Fail', '', '', f'walk{n}(w)'
    if use == 'test':
        if gives in 'RS':
            lines += ['if x.error != null {', '    return 2000', '}']
        if gives in 'OS':
            lines += ['if x == null {', '    return 1000', '}']
        lines += ['return id(0, x)']
        ident, r = f', id: fn(u64, {T}) u64', f'walk{n}(w, id_{pay})'
    elif use == 'store':
        lines += ['b.r = x', 'return 1']
    else:
        fails, view = f'?{T}!Fail', ' in b'
    if use in ('return', 'return a view', 'twice'):
        if gives in 'RS':
            lines += ['if x.error != null {', '    return Fail.Bad', '}']
        lines += ['return ' + ({'V': 'look(x)', 'O': 'olook(x)'}[kind] if use == 'return a view' else 'x')]
    walk = [f'fn (b: {mut}{crate}){dot}walk{n}({"w" if "w " in text else "_"}: u64{ident}) {fails}{view} {{', *('    ' + l for l in lines), '}']
    error = ['if r.error != null {', '    return 2000', '}']
    if use == 'test':
        shown = [f'let r: u64!Fail = b{dot}{r}', *error, 'return r']
    elif use == 'store':
        shown = [f'let r: u64!Fail = b{dot}{r}', *error, 'if b.r == null {', '    return 1000', '}', f'return id_{pay}(0, b.r) + r - r']
    else:
        shown = [f'let r: ?{C}!Fail = b{dot}{r}', 'let u: u64 = over(w)', *error, 'if r == null {', '    return 1000', '}', f'return id_{pay}(0, r) + u - u']
    show = [f'fn show{n}(w: u64, b: {mut}{whole}) u64 {{', *('    ' + l for l in shown), '}']
    # The number in the payload times 11, 1000 for a null, 2000 for an error.
    want = [{'error': 2000, None: 1000}.get(got, got if isinstance(got, str) or got is None else got * 11)
            for got in (holds(w, None if w == 1 else 5) for w in range(3))]
    test = [f'test "f{n}" {{', f'    let want: [3]u64 = {want}', '    for i, x in want {', '        let w = u64(i)',
            f'        {"var" if mut else "let"} b = {whole}{{ v: made_{pay}(7), q: opt_{pay}(w), r: opt_{pay}(w + 1) }}', f'        let got = show{n}(w, {mut}b)',
            '        if got != x {', '            panic("w=${w} got ${got} want ${x}")', '        }', '    }', '}']
    return [f'// {pay}, {"generic" if generic else "written out"}, {source} as {type_of(kind, "T")}, {use}', *named, *walk, '', *show, '', *test]


class Lets(Area):
    name = 'lets'
    most = len(ROWS)

    def prelude(self, functions):
        return KIT

    def made(self, seed, number, drop=()):
        return Function(number, made(number)) if number < len(ROWS) else None


AREA = Lets()

"""Random loop bodies, each written twice: over an iterator's items, and over a range with the item in a `let`. Both must make, read and drop the
same parts in the same order for 64 conditions, and all that is made has to be dropped once."""
import random

from mixed_area import Area, Function

KIT = '''import std
import std::ptr
import std::testing

pub export struct Cells {
    pub h: u64,
    pub made: u64,
    pub gone: u64,
}

type Log = Ptr<Cells>

struct Part implements std::Cleanup {
    log: Log,
    id: u64,
    text: String,
}

fn say(l: Log, id: u64) {
    var c: Cells = ptr::read(l)
    c.h = (c.h * 31 + id) % 1000000007
    ptr::write(l, c)
}

fn (p: mut Part)->cleanup() {
    var c: Cells = ptr::read(p.log)
    c.gone += p.id * p.id
    c.h = (c.h * 31 + p.id) % 1000000007
    ptr::write(p.log, c)
}

fn part(l: Log) Part {
    var c: Cells = ptr::read(l)
    c.made += 1
    ptr::write(l, c)
    return Part{ log: l, id: c.made, text: "text long enough for the heap ${c.made}" }
}

fn text(l: Log) String {
    return "text long enough for the heap ${part(l).id}"
}

fn number(l: Log) u64 {
    return part(l).id
}

fn perhaps(l: Log) ?Part {
    let p = part(l)
    if p.id % 3 == 0 {
        return null
    }
    return p
}

fn many(l: Log) List<Part> {
    var xs = List<Part>.new()
    xs->push(part(l))
    xs->push(part(l))
    return xs
}

enum Fail implements std::Error {
    Bad,
}

fn fails(yes: bool) !Fail {
    if yes {
        return Fail.Bad
    }
}

fn hit(k: u64, n: u64, s: u64) bool {
    return (k >> ((n * 2 + s) % 6)) % 2 == 1
}

struct Nest<T> {
    p: T,
    q: T,
}

struct Big<T> {
    n: u64,
    a: T,
    nest: Nest<T>,
    b: T,
}

enum Wrap<T> {
    None,
    One {
        n: u64,
        a: T,
        nest: Nest<T>,
        b: T,
    },
    Two {
        n: u64,
        c: T,
        a: T,
    },
}

fn big<T>(l: Log, n: u64, make: fn(Log) T) Big<T> {
    return Big<T>{ n: n, a: make(l), nest: Nest<T>{ p: make(l), q: make(l) }, b: make(l) }
}

fn wrap<T>(l: Log, n: u64, make: fn(Log) T) Wrap<T> {
    if n % 3 == 0 {
        return Wrap<T>.One{ n: n, a: make(l), nest: Nest<T>{ p: make(l), q: make(l) }, b: make(l) }
    }
    if n % 3 == 1 {
        return Wrap<T>.Two{ n: n, c: make(l), a: make(l) }
    }
    return Wrap<T>.None
}

fn maybe<T>(l: Log, n: u64, make: fn(Log) T) ?Big<T> {
    if n == 1 {
        return null
    }
    return big(l, n, make)
}

iterator bigs<T>(l: Log, n: u64, make: fn(Log) T) Big<T> {
    for i in 0..<n {
        yield big(l, i, make)
    }
}

iterator held<T>(l: Log, n: u64, make: fn(Log) T) Big<T> {
    for i in 0..<n {
        let w = big(l, i, make)
        yield w
    }
}

iterator handed<T>(l: Log, n: u64, make: fn(Log) T) Big<T> {
    for w in bigs(l, n, make) {
        yield w
    }
}

iterator maybes<T>(l: Log, n: u64, make: fn(Log) T) ?Big<T> {
    for i in 0..<n {
        yield maybe(l, i, make)
    }
}

iterator wraps<T>(l: Log, n: u64, make: fn(Log) T) Wrap<T> {
    for i in 0..<n {
        yield wrap(l, i, make)
    }
}

fn eat<T>(l: Log, x: own T) {
    let y = own x
    say(l, 7)
    look(l, y)
}

fn look(l: Log, _: std::Format) {
    say(l, 5)
}

fn call(f: fn()) {
    f()
}

fn cells() Cells {
    return Cells{ h: 1, made: 0, gone: 0 }
}

fn squares(n: u64) u64 {
    var s: u64 = 0
    for i in 0..<n {
        s += (i + 1) * (i + 1)
    }
    return s
}

fn all_used<T>(l: Log, make: fn(Log) T) {
    for w in held(l, 1, make) {
        look(l, w.a)
    }
    for w in handed(l, 1, make) {
        look(l, w.a)
    }
    for w in maybes(l, 1, make) {
        look(l, w)
    }
    for w in wraps(l, 1, make) {
        look(l, w)
    }
    var kept = List<T>.new()
    kept->push(make(l))
    for x in kept {
        look(l, x)
    }
    call(fn() {
        eat(l, make(l))
    })
}

test "kit" {
    var c = cells()
    let l: Log = ptr::of(mut c)
    all_used(l, part)
    all_used(l, text)
    all_used(l, number)
    all_used(l, perhaps)
    all_used(l, many)
    testing::expect(fails(hit(1, 2, 3)).error == null || fails(false).error == null)
    testing::expect(ptr::read(l).gone == squares(ptr::read(l).made))
}

'''
KIND = {'Part': 'part', 'String': 'text', 'u64': 'number', '?Part': 'perhaps', 'List<Part>': 'many'}
LEAF = ['a', 'nest.p', 'nest.q', 'b']


class Gen:
    def __init__(s, r, it, ty, drop):
        s.r, s.it, s.ty, s.i, s.out, s.depth, s.names = r, it, ty, 0, [], 1, 0
        s.drop, s.number, s.locks = drop, 0, 0
        s.iter = r.random() < .2     # the function is an iterator itself
        s.fail = not s.iter and r.random() < .4
        s.budget = r.randint(5, 16)

    def w(s, t):
        s.out.append('    ' * s.depth + t)

    def cond(s, st):
        v = s.r.choice([v for v in st if st[v]['*'] == 'live'] or [''])
        if not v:
            return f'hit(k, 1, {s.r.randint(0, 5)})'
        return f'hit(k, {v}.n, {s.r.randint(0, 5)})'

    def join(s, ends):
        ends = [e for e in ends if e is not None]
        if not ends:
            return None
        return {v: {p: ends[0][v][p] if all(e[v][p] == ends[0][v][p] for e in ends) else 'maybe' for p in ends[0][v]} for v in ends[0]}

    def copy(s, st):
        return {v: dict(p) for v, p in st.items()}

    def paths(s, st, vs):
        """What can move now: every leaf of it live."""
        r = []
        for v in vs:
            live = [p for p, x in st[v].items() if x == 'live' and p != '*']
            r += [(v, p, [p]) for p in live]
            if 'nest.p' in live and 'nest.q' in live:
                r.append((v, 'nest', ['nest.p', 'nest.q']))
        return r

    def block(s, st, own, seen, loop, tail=False):
        """Statements; own are names that may move here, seen those a loop outside owns. Gives the state after, None where it can't be reached."""
        s.depth += 1
        for _ in range(s.r.randint(1, 4)):
            s.budget -= 1
            # A statement draws from a source of its own, so leaving one out keeps the others.
            s.number += 1
            number, r, at = s.number, s.r, len(s.out)
            s.r = random.Random(r.random())
            after = s.stmt(st, own, seen, loop)
            s.r = r
            if number in s.drop:
                del s.out[at:]
                continue
            st = after
            if st is None:
                break
        s.depth -= 1
        return st

    def leave(s, loop):
        ways = ['return'] + (['break', 'continue'] * 2 if loop else []) + (['bad'] if s.fail else [])
        x = s.r.choice(ways)
        s.w({'bad': 'return Fail.Bad'}.get(x, x))
        return x

    def stmt(s, st, own, seen, loop):
        r = s.r
        every = own + seen
        kinds = ['move'] * 5 + ['look', 'say']
        if s.budget > 0:
            kinds += ['if'] * 5 + ['ifelse'] * 3 + ['lock', 'loop', 'loop', 'count', 'fn', 'last']
        if s.fail:
            kinds += ['try'] * 2
        if s.iter:
            kinds += ['yield'] * 2
        x = r.choice(kinds)
        if x == 'move':
            can = s.paths(st, own)
            if own and r.random() < .12:
                v = r.choice(own)
                if all(q == 'live' for q in st[v].values()):
                    s.w(f'eat(l, own {v})')
                    st = s.copy(st)
                    st[v] = dict.fromkeys(st[v], 'gone')
                    return st
            if not can:
                return st
            v, p, leaves = r.choice(can)
            way = r.random()
            if p == 'nest' or way < .5:
                s.w(f'eat(l, own {v}.{p})')
            elif way < .7:
                s.names += 1
                s.w(f'let t{s.names} = own {v}.{p}')
                s.w(f'look(l, t{s.names})')
            elif way < .85:
                s.w(f'last = own {v}.{p}')
            else:
                s.w(f'kept->push(own {v}.{p})')
            st = s.copy(st)
            for q in leaves:
                st[v][q] = 'gone'
            return st
        if x == 'look':
            can = s.paths(st, every)
            if can:
                v, p, _ = r.choice(can)
                s.w(f'look(l, {v}.{p})')
        if x == 'fn':
            can = s.paths(st, [v for v in every if all(q == 'live' for q in st[v].values())])
            if can:
                v, p, _ = r.choice(can)
                s.w('call(fn() {')
                s.w(f'    look(l, {v}.{p})')
                s.w('})')
        if x == 'say':
            s.w(f'say(l, {r.randint(10, 99)})')
        if x == 'last':
            s.w('last = make(l)')
        if x == 'yield' and not s.locks:
            s.w('yield 1')
        if x == 'try':
            s.w(f'try fails({s.cond(st)})')
        if x in ('if', 'ifelse'):
            s.w(f'if {s.cond(st)} {{')
            a = s.block(st, own, seen, loop)
            if a is not None and r.random() < .35:
                s.depth += 1
                s.leave(loop)
                s.depth -= 1
                a = None
            b = st
            if x == 'ifelse':
                s.w('} else {')
                b = s.block(st, own, seen, loop)
            s.w('}')
            return s.join([a, b])
        if x == 'lock':
            if s.locks:
                return st
            s.locks = 1
            s.w('lock mut m {')
            s.w('    m.* += 1')
            st = s.block(st, own, seen, loop)
            s.w('}')
            s.locks = 0
        if x == 'count':
            s.names += 1
            j = f'j{s.names}'
            s.w(f'for {j} in u64(0)..<2 {{')
            can = s.paths(st, own)
            after = [st]
            s.depth += 1
            s.w(f'say(l, {j})')
            if can and r.random() < .7:   # a part of the loop outside moves, then the loop is left
                v, p, leaves = r.choice(can)
                s.w(f'if hit(k, {j}, {r.randint(0, 5)}) {{')
                s.w(f'    eat(l, own {v}.{p})')
                out = r.choice(['break', 'break', 'return'])
                s.w(f'    {out}')
                s.w('}')
                if out == 'break':
                    e = s.copy(st)
                    for q in leaves:
                        e[v][q] = 'gone'
                    after.append(e)
            s.depth -= 1
            s.w('}')
            return s.join(after)
        if x == 'loop' and s.depth < 6:
            s.loop(st, every)
        return st

    def loop(s, st, seen):
        r = s.r
        s.i += 1
        v = f'w{s.i}'
        n = r.randint(1, 3)
        kind = r.choice(['bigs', 'bigs', 'held', 'handed', 'maybes', 'wraps', 'wraps', 'index'])
        one = {'maybes': 'maybe', 'wraps': 'wrap'}.get(kind, 'big')
        source = 'bigs' if kind == 'index' else kind
        if s.it:
            s.w(f'for {"x" + v + ", " if kind == "index" else ""}{v} in {source}(l, {n}, make) {{')
            if kind == 'index':
                s.w(f'    say(l, u64(x{v}))')
        else:
            s.w(f'for i{v} in u64(0)..<{n} {{')
            s.w(f'    let {v} = {one}(l, i{v}, make)')
            if kind == 'index':
                s.w(f'    say(l, i{v})')
        if one == 'big':
            s.w(f'    say(l, {v}.n)')
        if kind == 'maybes':
            if r.random() < .5:
                s.w(f'    if {v} == null {{')
                s.w('        continue')
                s.w('    }')
                shut = 0
            else:
                s.w(f'    if {v} != null {{')
                shut = 1
        else:
            shut = 0
        new = lambda ps: {**s.copy(st), v: dict.fromkeys([*ps, '*'], 'live')}
        if kind == 'wraps':
            s.depth += 1
            s.w(f'match {v} {{')
            s.w(f'    Wrap<{s.ty}>.None => {{}}')
            for arm, ps in ('One', LEAF), ('Two', ['c', 'a']):
                s.w(f'    Wrap<{s.ty}>.{arm} => {{')
                s.depth += 1
                s.block(new(ps), [v], seen, True)
                s.depth -= 1
                s.w('    }')
            s.w('}')
            s.depth -= 1
        else:
            s.depth += shut
            s.block(new(LEAF), [v], seen, True)
            s.budget += 2
            s.depth -= shut
            if shut:
                s.w('    }')
        s.w('}')

    def text(s, name):
        s.depth = 1
        for _ in range(s.r.randint(1, 2)):
            s.loop({}, [])
        body = '\n'.join(s.out)
        T = 'T' if s.ty == 'T' else s.ty
        g = '<T>' if s.ty == 'T' else ''
        head = ('iterator' if s.iter else 'fn') + f' {name}{g}(l: Log, k: u64, make: fn(Log) {T})' + (' u64' if s.iter else ' !Fail' if s.fail else '') + ' {\n'
        pre = '    say(l, k)\n'
        if 'last = ' in body:
            pre += f'    var last: {T} = make(l)\n'
        if 'kept->' in body:
            pre += f'    var kept = List<{T}>.new()\n'
        if 'lock mut m' in body:
            pre += '    let m = std::Mutex<u64>.new(0)\n'
        end = '\n    look(l, last)' if 'last = ' in body else ''
        return head + pre + body + end + '\n}\n\n'


def program(seed, n, drop):
    r = random.Random(f'{seed}/drops/{n}')
    ty = r.choice(['Part', 'T', 'T', '?Part', 'String', 'List<Part>'])
    a, b = (Gen(random.Random(f'{seed}/drops/{n}/body'), items, ty, drop) for items in (True, False))
    text = a.text(f'a{n}') + b.text(f'b{n}')
    for T in ['Part', 'String', 'u64', '?Part'] if ty == 'T' else [ty]:
        make = KIND[T]
        nm = f's{n}_{make}'
        text += f'fn {nm}(which: bool, k: u64) Cells {{\n    var c = cells()\n    let l: Log = ptr::of(mut c)\n    if which {{\nA\n    }} else {{\nB\n    }}\n    return ptr::read(l)\n}}\n\n'
        for A, f in ('A', f'a{n}'), ('B', f'b{n}'):
            if a.iter:
                x = f'        var n: u64 = 0\n        for x in {f}(l, k, {make}) {{\n            n += x\n            if n > k % 4 {{\n                break\n            }}\n        }}\n        say(l, n)'
            elif a.fail:
                x = f'        if {f}(l, k, {make}).error != null {{\n            say(l, 3)\n        }}'
            else:
                x = f'        {f}(l, k, {make})'
            text = text.replace(f'{{\n{A}\n', f'{{\n{x}\n')
        text += f'test "{nm}" {{\n    for k in u64(0)..<64 {{\n        let a = {nm}(true, k)\n        let b = {nm}(false, k)\n'
        text += f'        if a.h != b.h || a.made != b.made || a.gone != squares(a.made) || b.gone != a.gone {{\n            panic("BAD {nm} k=${{k}} h ${{a.h}} ${{b.h}} made ${{a.made}} gone ${{a.gone}} ${{b.gone}}")\n        }}\n    }}\n}}\n\n'
    return text


class Drops(Area):
    name = 'drops'
    size = 25
    statements = 60
    modes = ('test --release --sanitize',)

    def prelude(self, functions):
        return KIT

    def made(self, seed, number, drop=()):
        return Function(number, program(seed, number, drop).rstrip('\n').split('\n'))


AREA = Drops()

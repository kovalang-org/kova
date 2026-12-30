"""Random programs that change and read plain data in memory, for difftest.py: no recorded result, so both tiers must agree.

A program is a few groups, each with its own types and one function that mixes writes of a whole value, of a nested one and of
single leaves, then reads everything back. Sizes stand on both sides of the compiler's limits (copied by words, by vectors, by a
call), and a write is repeated or run into its neighbour on purpose: that is what makes a remembered value go out of date."""

from dataclasses import dataclass
import re

BYTES = {'u64': 8, 'u32': 4, 'u16': 2, 'u8': 1}
WORDS = (1, 2, 3, 7, 8, 9, 10, 12, 15, 16, 17, 24, 32, 33)
GROUPS = 6
UNUSED = re.compile(r'^\S+?:(\d+):\d+: (?:error|warning)\[(unused-[\w-]+|unchanged-var)\]', re.M)


@dataclass(frozen=True)
class Type:
    name: str
    fields: tuple = ()  # of a struct
    variants: tuple = ()  # of an enum: the fields of each
    of: object = None  # an array's item
    count: int = 0

    def align(self):
        if self.name in BYTES:
            return BYTES[self.name]
        if self.of:
            return self.of.align()
        tag = [4] if self.variants else []
        return max([*tag, *(f.align() for row in self.variants or (self.fields,) for f in row)])

    def bytes(self):
        if self.name in BYTES:
            return BYTES[self.name]
        if self.of:
            return self.count * self.of.bytes()
        rows = self.variants or (self.fields,)
        return max(packed(row, 4 if self.variants else 0, self.align()) for row in rows)

    def leaves(self, path=''):
        """The scalars reachable by a path; an enum is read by its own function."""
        if self.name in BYTES:
            return [(path, self)]
        if self.of:
            return [(f'{path}[{i}]', self.of) for i in range(self.count)]
        return [leaf for i, f in enumerate(self.fields) for leaf in f.leaves(f'{path}.m{i}')]

    def parts(self, path=''):
        """Every value inside that is not a scalar, this one first."""
        if self.name in BYTES:
            return []
        # Arrays contain scalars; only structs have nested places we can assign.
        inner = [p for i, f in enumerate(self.fields) for p in f.parts(f'{path}.m{i}')]
        return [(path, self), *inner]


def packed(fields, start, align):
    at = start
    for f in fields:
        at = -(-at // f.align()) * f.align() + f.bytes()
    return -(-at // align) * align


SCALARS = tuple(Type(name) for name in BYTES)
WORD = SCALARS[0]


def array(of, count):
    return Type(f'[{count}]{of.name}', of=of, count=count)


def rows(fields, pad):
    return ''.join(f'{" " * pad}m{i}: {f.name},\n' for i, f in enumerate(fields))


def literal(values):
    return '{ ' + ', '.join(f'm{i}: {v}' for i, v in enumerate(values)) + ' }'


def read(place, t):
    return place if t == WORD else f'u64({place})'


def whole(v):
    return 'x.*' if v == 'x' else v


def indent(lines, pad):
    return [pad + line for line in lines]


class Group:
    def __init__(self, r, n):
        self.r, self.n, self.decls, self.types, self.labels = r, n, [], 0, 0
        self.names = ('n', 'h')  # what a value may be made of here
        self.mixed = self.chance(30)  # else words only, which the compiler joins most readily
        # A large nested value and one that holds it at an offset, now and then among smaller ones.
        self.flat = self.chance(65)  # numbers alone: a C struct, which a pointer may reach
        self.inner = self.struct(r.pick(WORDS), (), 'c struct' if self.flat else 'struct')
        # Read as words, its bytes must all be a field's, and whole words.
        self.flat = self.flat and self.inner.bytes() % 8 == 0 and self.inner.bytes() == sum(f.bytes() for f in self.inner.fields)
        subs = [self.inner]
        if self.chance(45):
            subs.append(self.enum(subs))
        if self.chance(45):
            subs.append(self.struct(r.pick(WORDS), tuple(subs)))
        self.outer = self.struct(sum(t.bytes() for t in subs) // 8 + r.pick((1, 2, 8, 9, 16)), tuple(subs), must=subs)
        self.leaves, self.parts = self.outer.leaves(), self.outer.parts()
        self.hot = [r.pick(self.leaves) for _ in range(4)]

    def chance(self, percent):
        return self.r.below(100) < percent

    def scalar(self):
        return self.r.pick(SCALARS) if self.mixed else WORD

    def declare(self, kind):
        self.types += 1
        return f'{kind}{self.n}x{self.types}'

    def struct(self, words, subs, kind='struct', must=()):
        r, fields = self.r, [*must]
        while sum(f.bytes() for f in fields) < words * 8:
            left = words * 8 - sum(f.bytes() for f in fields)
            some = [t for t in subs if t.bytes() <= left]
            if some and self.chance(45):
                fields.append(r.pick(some))
            elif kind == 'struct' and left >= 16 and self.chance(25):
                item = self.scalar()
                fields.append(array(item, r.below(min(left // item.bytes(), 17)) + 1))
            else:
                fields.append(self.scalar())
        r.shuffle(fields)
        t = Type(self.declare('S'), fields=tuple(fields))
        self.decls.append(f'{kind} {t.name} {{\n' + rows(fields, 4) + '}\n')
        self.digest(t, ''.join(f'    d = {self.fold("d", f"v.m{i}", f)}\n' for i, f in enumerate(fields)))
        return t

    def enum(self, subs):
        r = self.r
        variants = ((), (r.pick(subs),), (self.scalar(), array(WORD, r.below(12) + 1)))
        t = Type(self.declare('E'), variants=variants)
        self.decls.append(f'enum {t.name} {{\n' + ''.join(
            f'    V{i} {{\n{rows(v, 8)}    }},\n' if v else f'    V{i},\n' for i, v in enumerate(variants)) + '}\n')
        self.digest(t, '    match v {\n' + ''.join(
            f'        {t.name}.V{i} => {{\n            d = d *% 31 +% {i + 1}\n' + ''.join(
                f'            d = {self.fold("d", f"v.m{j}", f)}\n' for j, f in enumerate(v)) + '        }\n'
            for i, v in enumerate(variants)) + '    }\n')
        return t

    def digest(self, t, body):
        self.decls.append(f'fn (v: {t.name}).digest(h: u64) u64 {{\n    var d: u64 = h\n{body}    return d\n}}\n')

    def fold(self, d, place, t):
        if t.of:
            for i in range(t.count):
                d = self.fold(d, f'{place}[{i}]', t.of) if i in (0, t.count // 2, t.count - 1) else d
            return d
        if t.name not in BYTES:
            return f'{place}.digest({d})'
        return f'({d} *% 33 +% {read(place, t)})'

    # Values and statements. `x` is the caller's; `y` and `z` are locals; `p` and `o` are lent.

    def value(self, t, zero=40, used=False):
        r = self.r
        if t.name in BYTES:
            if not used and self.chance(zero):
                return '0'
            e = f'{self.names[0]} +% {r.below(99) + 1}'
            e = e if used else r.pick((e, *self.names, str(r.below(99) + 1)))
            return e if t == WORD or e.isdigit() else f'{t.name}.wrap({e})'
        if t.of:
            if self.chance(50):
                return f'[{t.count}]{t.of.name}.filled({self.value(t.of, zero)})'
            return '[' + ', '.join(self.value(t.of, zero) for _ in range(t.count)) + ']'
        if t.variants:
            i = r.below(3)
            return f'{t.name}.V{i}' + (literal(self.value(f, zero) for f in t.variants[i]) if i else '')
        if t == self.inner and self.chance(40):
            return r.pick(('p', 'o'))
        return t.name + literal(self.value(f, zero) for f in t.fields)

    def source(self, place, t):
        """A value for `place`: a literal, or the same type elsewhere, which makes the copies the compiler follows."""
        same = [f'{v}{path}' for v in 'xyz' for path, u in self.parts if u == t and f'{v}{path}' != place and path]
        return self.r.pick(same) if same and self.chance(60) else self.value(t, self.r.pick((40, 80, 97)))

    def leaf(self):
        return self.r.pick(self.hot) if self.chance(60) else self.r.pick(self.leaves)

    def place(self, path):
        """Now and then an index the compiler can't know."""
        at = path.rfind('[')
        if at < 0 or not path.endswith(']') or not self.chance(25):
            return path
        return f'{path[:at]}[k % {int(path[at + 1:-1]) + 1}]'

    def store(self, v):
        path, t = self.leaf()
        return f'{v}{self.place(path)} = {self.value(t, 20)}'

    def look(self, v):
        path, t = self.leaf()
        return f'h = h *% 31 +% {read(v + self.place(path), t)}'

    def chain(self, v):
        """The whole value, a nested one, then leaves of it, some twice."""
        r, out = self.r, []
        if self.chance(70):
            out.append(f'{whole(v)} = {self.value(self.outer, r.pick((40, 80, 97)))}')
        for _ in range(r.below(3) + 1):
            path, t = r.pick(self.parts[1:])
            out.append(f'{v}{path} = {self.source(v + path, t)}')
            inside = t.leaves(path)
            for _ in range(r.below(3) + 1):
                if inside:
                    at, u = r.pick((inside[0], inside[-1], r.pick(inside)))
                    out += [f'{v}{at} = {self.value(u, 20)}' for _ in range(r.pick((1, 2, 2, 3)))]
                    if self.chance(25):
                        at, u = r.pick((inside[0], inside[-1], r.pick(inside)))
                        out.append(f'h = h *% 31 +% {read(v + at, u)}')
        return out

    def raw(self):
        """Moves through pointers that may run into each other: into the caller's array, or a local one."""
        r, last = self.r, self.span - self.inner.bytes() // 8
        a, b, c = (r.below(last + 1) for _ in range(3))
        if self.chance(50):
            b = min(last, a + r.below(self.inner.bytes() // 8 + 1))
        w = r.pick('wl')

        def at(k):
            return f'at{self.n}(mut {w}, {k})'

        def word():  # one the pointers reach, as a rule
            return f'{w}[{r.pick((a, b)) + r.below(self.inner.bytes() // 8)}]'

        if self.chance(40):  # pointers kept while the array itself is written and read
            self.labels += 1
            q, o = f'q{self.labels}', f'o{self.labels}'
            use = [f'{word()} = n', f'h = h *% 31 +% {word()}', f'ptr::write({q}, {self.source("", self.inner)})',
                   f'ptr::write({q}, ptr::read({o}))', f'ptr::write({o}, ptr::read({q}))', f'{word()} = h']
            r.shuffle(use)
            return [f'let {q} = {at(a)}', f'let {o} = {at(b)}', *use, f'h = h *% 31 +% {word()}']
        if self.chance(50):  # a value kept past another write, or written on one path alone
            self.labels += 1
            v = f'v{self.labels}'
            path, u = r.pick(self.inner.leaves())
            put = f'ptr::write({at(b)}, {v})'
            return [f'let {v} = ptr::read({at(a)})', *r.pick((
                [f'ptr::write({at(c)}, {self.source("", self.inner)})', put],
                [f'{word()} = h', put],
                [put, f'ptr::write({at(c)}, {v})'],
                [put, f'h = h *% 31 +% {read(v + path, u)}'],
                ['if h % 3 == 1 {', '    ' + put, '}'],
                ['if n % 2 == 0 {', '    ' + put, '} else {', f'    ptr::write({at(c)}, {v})', '}'],
                [f'let {v}was = ptr::read({at(b)})', put, f'ptr::write({at(a)}, {v}was)'],
            )), f'h = h *% 31 +% {word()}']
        return r.pick((
            [f'ptr::write({at(b)}, ptr::read({at(a)}))'],
            [f'ptr::write({at(b)}, ptr::read({at(a)}))', f'ptr::write({at(c)}, ptr::read({at(b)}))',
             f'h = h *% 31 +% {word()}'],
            [f'ptr::write({at(a)}, {self.source("", self.inner)})', f'{w}[{r.below(self.span)}] = n'],
            [f'ptr::write({at(f"{a} + k")}, ptr::read({at(b)}))'] if a + 3 <= last else [f'{w}[{a}] = h']))

    def step(self):
        r, n, v, u = self.r, self.n, self.r.pick('xyz'), self.r.pick('xyz')
        pick = r.below(100)
        if pick < 34:
            return self.chain(v)
        if pick < 48:
            return [self.store(v), self.look(v)]
        if pick < 60 and self.flat:
            return self.raw()
        if pick < 66:
            return [f'{whole(v)} = {u}'] if u != v else [self.look(v)]
        if pick < 74:
            return [f'{v}->touch{n}(p, n)', self.look(v)]
        if pick < 80:
            return [f'h = {v}.digest(h)']
        if pick < 86:
            turned = r.pick((f'{u}.turn{n}(o, n)', f'through{n}({self.outer.name}.turn{n}, {u}, p, n)'))
            return [f'{whole(v)} = {turned}']
        if pick < 92:
            return [f'h = Own{n}{{ v: {v}, name: "own ${{n}}".clone(), items: List<u64>.from([n, 5]) }}.eat{n}(h)']
        group = [f'try spawn {v}->later{n}(p, n, io)']
        other = r.pick([w for w in 'xyz' if w != v])
        if self.chance(40):
            group.append(f'try spawn {other}->later{n}(o, h, io)')
        return ['taskgroup (io) {', *indent(group, '    '), '}', self.look(v)]

    def block(self, depth):
        r, out, pad = self.r, [], '    ' * (depth + 1)
        for _ in range(r.below(4) + (3 if depth == 0 else 1)):
            lines, pick = self.step(), r.below(100)
            if depth < 2 and pick < 14:
                out += [f'{pad}if {r.pick(("n % 2 == 0", "h % 3 == 1", "k > 1"))} {{', *indent(lines, pad + '    ')]
                if self.chance(50):
                    out += [pad + '} else {', *self.block(depth + 1)]
                out.append(pad + '}')
            elif depth < 2 and pick < 24:
                self.labels += 1
                j = f'j{self.labels}'
                out += [f'{pad}for {j} in 0..<{r.pick(("2", "3", "k"))} {{', *indent(lines, pad + '    '),
                        f'{pad}    h = h *% 7 +% u64({j})', pad + '}']
            else:
                out += indent(lines, pad)
        return out

    def text(self):
        r, n, t, i = self.r, self.n, self.outer.name, self.inner.name
        words = self.inner.bytes() // 8
        self.span = words * 3 + 5
        def nested(v):
            return v + r.pick([path for path, u in self.parts if u == self.inner])

        local = [f'    var l = [{self.span}]u64.filled(0)'] if self.flat else []
        body = [*local, f'    var y: {t} = {self.value(self.outer)}', f'    var z: {t} = {r.pick(("x", "y"))}', *self.block(0)]
        # Read it all, then use each function and parameter once: a release build refuses what is unused.
        read_all = 'h = z.digest(y.digest(x.digest(h)))'
        move = ['l[0] = h', f'ptr::write(at{n}(mut w, k), y{nested("")})'] if self.flat else []
        body += indent([read_all, 'w[k] = h', *move, f'y = z.turn{n}(o, n)', f'z = through{n}({t}.turn{n}, y, p, n)',
                        self.store('z'), f'x->touch{n}(p, n)', 'taskgroup (io) {', f'    try spawn x->later{n}(p, h, io)', '}',
                        read_all, f'h = Own{n}{{ v: x, name: "own ${{n}}".clone(), items: List<u64>.from([n, 5]) }}.eat{n}(h)'],
                       '    ')

        def keep(call):  # recursion keeps a function from being spliced into its caller
            return f'    if n > 1000 {{\n        {call}\n    }}\n' if self.chance(50) else ''

        def store(v, names=('n',)):
            self.names = names
            path, u = self.leaf()
            return f'    {v}{path} = {self.value(u, used=True)}\n'

        # The task changes a value, sleeps, and reads what it changed.
        moved = r.pick(self.leaves)
        last = r.pick([path for path, u in self.leaves if u == moved[1]])
        change = r.pick(('t.items[0] = h', f'change{n}(mut t.items[0..], h)', f't.items[0] = h\n    change{n}(mut t.items[0..], h)'))
        decls = '\n'.join(self.decls)
        read_local = '    for q in l {\n        h = h *% 33 +% q\n    }\n' if self.flat else ''
        far = f'    if k > 1000 {{\n        return at{n}(mut w, k - 1000)\n    }}\n' if self.chance(50) else ''
        pointer = f'''fn at{n}(w: mut [{self.span}]u64, k: usize) Ptr<{i}> {{
{far}    let q: Ptr<{i}> = ptr::cast(ptr::of(mut w[k]))
    return q
}}

''' if self.flat else ''
        return f'''{decls}
struct Own{n} {{
    v: {t},
    name: String,
    items: List<u64>,
}}

{pointer}fn (v: mut {t})->touch{n}(p: {i}, n: u64) {{
{keep(f"v->touch{n}(p, n - 1)")}    {nested("v")} = p
{store("v")}}}

fn (v: {t}).turn{n}(o: {i}, n: u64) {t} {{
{keep(f"return v.turn{n}(o, n - 1)")}    var t: {t} = v
    {nested("t")} = o
{store("t")}    return t
}}

fn through{n}(f: fn({t}, {i}, u64) {t}, v: {t}, o: {i}, n: u64) {t} {{
{keep(f"return through{n}(f, v, o, n - 1)")}    return f(v, o, n)
}}

fn change{n}(xs: mut []u64, h: u64) {{
{keep(f"change{n}(mut xs, h - 1)").replace("n > 1000", "h == 1000")}    xs[0] = xs[0] *% 3 +% h
}}

fn (own_: own Own{n}).eat{n}(h: u64) u64 {{
    let was: u64 = own_.items[0]
    var t: Own{n} = own own_
    {change}
{store("t.v", ("h",))}    return t.v.digest(h) *% 31 +% was *% 7 +% t.items[0] +% u64(t.name.len())
}}

fn (v: mut {t})->later{n}(p: {i}, n: u64, io: std::Io) !std::IoError {{
{store("v")}    {nested("v")} = p
    try time::sleep(1us, io)
    v{moved[0]} = v{last}
}}

fn (x: mut {t})->run{n}(p: {i}, o: {i}, w: mut [{self.span}]u64, n: u64, k: usize, io: std::Io) u64!std::IoError {{
    var h: u64 = n
{chr(10).join(body)}
    for q in w {{
        h = h *% 33 +% q
    }}
{read_local}    return h
}}

fn go{n}(d: u64, io: std::Io) u64!std::IoError {{
    var h: u64 = d
    let p: {i} = {self.seeded(self.inner)}
    let o: {i} = {self.seeded(self.inner)}
    var x: {t} = {self.seeded(self.outer)}
    var w = [{self.span}]u64.filled(0)
    change{n}(mut w[0..], d)
    for i in 0..<{self.span} {{
        w[i] = u64(i) + 100
    }}
    for s in 0..<4 {{
        h = h *% 33 +% try x->run{n}(p, o, mut w, u64(s), s, io)
    }}
    return h
}}
'''

    def seeded(self, t):
        """Distinct values, so that a stale one shows."""
        if t.name in BYTES:
            self.labels += 1
            return str(self.labels % 250 + 1)
        if t.of:
            return '[' + ', '.join(self.seeded(t.of) for _ in range(t.count)) + ']'
        if t.variants:
            return f'{t.name}.V1' + literal(self.seeded(f) for f in t.variants[1])
        return t.name + literal(self.seeded(f) for f in t.fields)


def program(rng, seed, picked=range(GROUPS)):
    """The program of `seed`, or some groups of it, each of which does what it does among the others."""
    groups = '\n'.join(Group(rng(seed * GROUPS + n), n).text() for n in picked)
    calls = ''.join(f'    d = d *% 33 +% try go{n}(d, io)\n' for n in picked)
    pointers = 'import std::ptr\n' if 'ptr::' in groups else ''
    return f'''import std
{pointers}import std::stdout
import std::time

{groups}
test "differential" (io: std::Io) {{
    var d: u64 = 7
{calls}    try stdout::print("digest ${{d}}\\n", io)
    panic("digest complete")
}}
'''


def balanced(lines):
    depth = 0
    for line in lines:
        text = line.strip()
        depth -= text.startswith(('}', ')', ']'))
        if depth < 0:
            return False
        depth += text.endswith(('{', '(', '['))
    return depth == 0


def tidy(source, log):
    """`source` without what the compiler's `log` calls unused, which a release build refuses; None if nothing helps."""
    lines, before = source.splitlines(), source
    for line, code in sorted({(int(a) - 1, b) for a, b in UNUSED.findall(log)}, reverse=True):
        if code == 'unchanged-var':
            lines[line] = lines[line].replace('var ', 'let ', 1)
        elif not lines[line].strip().startswith(('fn ', 'struct ', 'enum ', 'c struct ', 'let ', 'var ', 'import ')):
            return None  # a parameter, a field: its uses would have to follow
        else:
            end = next((j for j in range(line + 1, len(lines) + 1) if balanced(lines[line:j])), len(lines))
            del lines[line:end]
    after = '\n'.join(lines) + '\n'
    return after if after != before else None


def reduce(source, keep):
    """Leave out lines while `keep` gives back a program that is still wrong: runs of them, long ones first, then a block's
    braces."""
    lines = source.splitlines()

    def without(start, end, inside=()):
        """Whether the program is wrong without these lines, but for `inside`, too: then that is the program."""
        nonlocal lines
        rest = keep('\n'.join([*lines[:start], *inside, *lines[end:]]) + '\n')
        rest = rest and rest.splitlines()
        if not rest or len(rest) >= len(lines):
            return False
        lines = rest
        return True

    size, before = len(lines) // 2, None
    while size and before != (len(lines), size):
        before = len(lines), size
        i = 0
        while i < len(lines):
            if balanced(lines[i:i + size]) and without(i, i + size):
                continue
            if size == 1 and lines[i].endswith(('{', '(', '[')):
                end = next((j for j in range(i + 2, len(lines) + 1) if balanced(lines[i:j])), None)
                if end and (without(i, end) or without(i, end, lines[i + 1:end - 1])):
                    continue
            i += 1
        if size > 1:
            size, before = size // 2, None
    return '\n'.join(lines) + '\n'

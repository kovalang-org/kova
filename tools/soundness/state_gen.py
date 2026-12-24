"""Random Kova functions over a fixed vocabulary, for `state_fuzz.py`.

A name's first letter gives its type (`TYPES`), so a statement of one function still means something in another
and programs can be crossed. The generator keeps a rough model (proofs, moves, views, what a loop holds) and mostly
stays inside it; it isn't exact, and needn't be: `state_fuzz.py` removes what the checker refuses. `kit.kova` in
`state_kit` holds the types and the helpers.
"""

from dataclasses import dataclass, field
import re

TYPES = {
    's': 'String', 'r': 'Named', 'd': 'Duo', 'f': 'Deep', 'e': 'Cell', 'g': 'Nest', 'w': 'Tracked',
    'u': '?u64', 'q': '?String', 'z': '?Named', 'y': '?Cell',
    'l': 'List<String>', 'k': 'List<Named>', 'c': 'List<Cell>', 'o': 'List<?String>', 'm': 'Map<u64, String>',
    'h': '[2]String', 'n': 'u64', 'j': '[]String', 'v': 'String!Fail', 'i': 'usize',
    'a': 'std::Mutex<Nest>', 'b': 'std::Mutex<?String>',
    'x': 'T', 'p': '?T', 'xs': 'List<T>',
    'hm': 'std::HandleMap<String>', 'hd': 'std::Handle<String>', 'he': 'std::HandleEntry<String>', 'st': 'Set<String>',
    'fv': 'fn(String) u64', 'gd': 'guard::Guard', 'ch': 'std::Channel<String>',
    'tr': 'Tree', 'pk': 'Pocket<String>', 'ou': 'List<?u64>', 'us': 'List<usize>', 'er': '?Fail', 'fa': 'Fail', 'sh': 'Shared',
    'ti': 'Tile', 'sg': 'Shape', 'sb': 'Slab', 'si': 'Sign', 'bo': 'Board', 'ta': '[2]Tile', 'ro': '?[3]u64', 'ot': '?Shape',  # `ADDRESSED`
    'jv': '[]String!Miss', 'sv': 'String!Miss',  # views, or an error that owns nothing
    'nu': 'T', 'no': '?T', 'ns': 'List<T>', 'sp': 'Span<T>',  # T is a number
}
# What `--only` can ask for.
CONSTRUCTS = ('view', 'mut-view', 'let', 'assign', 'call', 'container', 'swap', 'exit', 'if', 'match', 'for-let', 'for-cond', 'for-range',
              'for-each', 'endless', 'late-let', 'lock', 'taskgroup', 'closure', 'constant', 'number', 'iterator', 'method', 'generic',
              'hold', 'handle-map', 'set', 'channel', 'fn-value', 'view-write', 'view-beside', 'view-paths', 'lent', 'failing-view')
EXTRA = ('hold', 'handle-map', 'set', 'channel', 'fn-value')
NUMBERS = ('std::Integer', 'std::Integer', 'std::Integer & std::Signed', 'std::Number', 'std::Float')
OWNERS = 'srdfegwqzylkcomh'
MADE = OWNERS + 'u'
RECORDS = (*'rdfegw', 'ti', 'sg', 'sb', 'si', 'bo')  # their reader and writer are methods
ADDRESSED = ('ti', 'sg', 'sb', 'si', 'bo', 'ta', 'ro', 'ot')  # a view of one is an address
PLAIN = ('ti', 'sb', 'bo', 'ta', 'ro')  # these own nothing
# What a function gives as a view, and the values of it that own nothing.
LENT = {'s': ('"lit"', 'WORD'), 'r': (), 'd': (), 'e': ('Cell.Empty',), 'u': ('null', 'n'), 'q': ('null', '"lit"'), 'z': ('null',), 'y': ('null', 'Cell.Empty'), 'ti': ('Tile{ n: n, at: [n, 2] }', 'mk_ti(n)', 'TILE'),
        'sg': ('Shape.Blank', 'Shape.Dot{ n: 1 }', 'Shape.Dot{ n: n }', 'Shape.Label{ text: "lit" }', 'Shape.Grid{ at: [n, 2], tile: Tile{ n: n, at: [3, 4] } }'), 'sb': ('mk_sb(n)',), 'si': (), 'h': (), 'bo': ('mk_bo(n)',), 'ta': ('[mk_ti(n), TILE]', 'mk_ta(n)'), 'ro': ('null', '[n, 1, 2]', 'mk_ro(n)'), 'ot': ('null', 'Shape.Dot{ n: 1 }')}
OF = {'ot': 'sg', 'q': 's', 'u': 'n', 'z': 'r', 'y': 'e', 'p': 'x', 'no': 'nu'}
# type -> (text of the step, type reached, proof it needs)
STEPS = {
    'r': [('.name', 's', ''), ('.id', 'n', '')],
    'd': [('.a', 's', ''), ('.b', 's', '')],
    'f': [('.at', 'u', ''), ('.text', 'q', ''), ('.named', 'z', '')],
    'e': [('.text', 's', 'Full'), ('.opt', 'q', 'Full'), ('.n', 'n', 'Full'), ('.who', 'r', 'Pair'), ('.at', 'u', 'Pair')],
    'g': [('.count', 'n', ''), ('.at', 'u', ''), ('.deep', 'f', ''), ('.duo', 'd', ''), ('.cell', 'e', ''), ('.items', 'l', ''),
          ('.kids', 'k', ''), ('.cells', 'c', ''), ('.map', 'm', ''), ('.tile', 'ti', ''), ('.shape', 'sg', ''), ('.slab', 'sb', ''), ('.sign', 'si', ''), ('.board', 'bo', ''), ('.maybe', 'ot', '')],
    'ti': [('.n', 'n', ''), ('.at[1]', 'n', '')], 'sb': [('.f', 'n', '')], 'bo': [('.one', 'ti', ''), ('.two', 'ta', ''), ('.row', 'ro', '')], 'ta': [('[#]', 'ti', '')], 'si': [('.at', 'h', ''), ('.n', 'n', '')], 'ot': [('', 'sg', 'some')],
    'w': [('.name', 's', ''), ('.at', 'u', '')],
    'q': [('', 's', 'some')], 'u': [('', 'n', 'some')], 'z': [('', 'r', 'some')], 'y': [('', 'e', 'some')],
    'p': [('', 'x', 'some')],
    'l': [('[#]', 's', '')], 'k': [('[#]', 'r', '')], 'c': [('[#]', 'e', '')], 'o': [('[#]', 'q', '')], 'h': [('[#]', 's', '')],
    'v': [('', 's', 'ok'), ('.error', 'er', '')], 'jv': [('', 'j', 'ok')], 'sv': [('', 's', 'ok')],
    'er': [('', 'fa', 'some')], 'fa': [('.msg', 's', 'Worse')],
    'tr': [('.name', 's', 'Node'), ('.at', 'u', 'Node'), ('.left', 'tr', 'Node'), ('.right', 'tr', 'Node')],
    'he': [('.value', 's', ''), ('.handle', 'hd', '')],
    'no': [('', 'nu', 'some')], 'ns': [('[#]', 'nu', '')], 'sp': [('.lo', 'nu', ''), ('.hi', 'nu', ''), ('.mid', 'no', ''), ('.n', 'n', '')],
    'pk': [('.item', 's', ''), ('.spare', 'q', ''), ('.more', 'l', '')], 'ou': [('[#]', 'u', '')], 'us': [('[#]', 'i', '')],
    'j': [('[#]', 's', '')], 'xs': [('[#]', 'x', '')],
}


def routes():
    out = {}
    for start in TYPES:
        todo = [((), start)]
        while todo:
            path, at = todo.pop()
            out.setdefault((start, at), []).append(path)
            if len(path) < 4:
                todo += [(path + (s,), s[1]) for s in STEPS.get(at, ())]
    return out


ROUTES = routes()


def lends(name, kind):
    """The ways from `name` to a `kind` that need no proof, the shortest first."""
    return sorted((way for way in ROUTES.get((letter(name), kind), ()) if not any(proof for _, _, proof in way)), key=len)


# The parts of a `Nest` that need no proof, as text, with their types.
PARTS = {''.join(step.replace('#', '0') for step, _, _ in way): kind for (start, kind), ways in ROUTES.items() if start == 'g' for way in ways if way and not any(proof for _, _, proof in way)}


@dataclass
class Node:
    text: str
    kids: list = None      # a block's statements
    other: list = None     # its `else`
    pinned: bool = False   # not to be removed or moved

    def packed(self):
        return [self.text, self.kids and [k.packed() for k in self.kids] if self.kids is not None else None,
                None if self.other is None else [k.packed() for k in self.other], self.pinned]

    @staticmethod
    def unpacked(p):
        text, kids, other, pinned = p
        return Node(text, None if kids is None else [Node.unpacked(k) for k in kids],
                    None if other is None else [Node.unpacked(k) for k in other], pinned)

    def copy(self):
        return Node(self.text, None if self.kids is None else [k.copy() for k in self.kids],
                    None if self.other is None else [k.copy() for k in self.other], self.pinned)

    def lines(self, depth, out):
        """Append (line, node)."""
        pad = '    ' * depth
        if self.kids is None:
            out.append((pad + self.text, self))
        elif not self.kids and self.other is None and self.text.endswith('=> {'):
            out.append((pad + self.text + '}', self))
        else:
            out.append((pad + self.text, self))
            for k in self.kids:
                k.lines(depth + 1, out)
            if self.other is not None:
                out.append((pad + '} else {', self))
                for k in self.other:
                    k.lines(depth + 1, out)
            out.append((pad + '}', self))


# The blocks a task can be started in, inside a `taskgroup`; `b8` and `a9` are mutexes. A task lives to the end of its group.
# The other branch leaves `t` alone: a task's result may be on its way into it.
WITHIN = {
    'lock': lambda k: [Node('lock b8 {', k)],
    'lock mut': lambda k: [Node('lock mut a9 {', k)],
    'if': lambda k: [Node('if flag(n) {', k)],
    'else': lambda k: [Node('if flag(n) {', [Node('if flag(2) {', [])], k)],
    'match': lambda k: [Node('match mk_e(n) {', [Node('Cell.Full => {', k, pinned=True), Node('Cell.Pair, Cell.Empty => {', [Node('if flag(2) {', [])], pinned=True)])],
    'for range': lambda k: [Node('for _ in 0..<2 {', k)],
    'for each': lambda k: [Node('for _ in mk_l(n) {', k)],
    'for let': lambda k: [Node('for let s9 = mk_q(n) {', k + [Node('break')])],
    'endless': lambda k: [Node('for {', k + [Node('break')])],
}
ONCE = ('lock', 'lock mut', 'if', 'else', 'match')  # a task that changes a value may start only once


@dataclass
class Func:
    params: list           # (name, mode): read, mut, own
    result: str            # '', a type letter, 'LETTER in NAME', with '!' after it when it may fail
    body: list
    kind: str = 'fn'       # fn, method, iterator, generic, test
    cpu: bool = False
    seed: str = ''         # where it came from

    def copy(self):
        return Func(list(self.params), self.result, [n.copy() for n in self.body], self.kind, self.cpu, self.seed)

    def packed(self):
        return [self.params, self.result, [n.packed() for n in self.body], self.kind, self.cpu]

    @staticmethod
    def unpacked(p):
        params, result, body, kind, cpu = p
        return Func([tuple(x) for x in params], result, [Node.unpacked(n) for n in body], kind, cpu)

    @property
    def fails(self):
        return self.result.endswith('!')

    @property
    def lent(self):
        """The type of the view it gives, or None."""
        return self.result.split(' in ')[0] if ' in ' in self.result else None

    @property
    def shown(self):
        """The type of a result that the test reads, once other calls have used the stack."""
        kind = self.result.rstrip('!').split(' in ')[0]
        return kind if kind in LENT else None

    def written_result(self):
        kind, _, name = self.result.rstrip('!').partition(' in ')
        return TYPES.get(kind, '') + '!Fail' * self.fails + f' in {name}' * bool(name)

    def head(self, name):
        params = ['n: u64'] + [f'{p}: {"" if m == "read" else m + " "}{type_of(p)}' for p, m in self.params]
        if self.cpu:
            params.append('cpu: std::Cpu')
        word, sign, after = 'fn', name, ''
        if self.kind == 'iterator':
            word = 'iterator'
        elif self.kind == 'generic':
            sign += '<T: std::Clone>'
        elif self.kind in NUMBERS:
            sign += f'<T: {self.kind}>'
        elif self.kind == 'method':
            own = params.pop(1)
            sign = f'({own}){"->" if self.params[0][1] == "mut" else "."}{name}'
        result = self.written_result()
        return f'pub {word} {sign}({", ".join(params)}){" " + result if result else ""} {{'

    def lines(self, name):
        out = [(self.head(name), None)]
        for n in self.body:
            n.lines(1, out)
        out.append(('}', None))
        return out

    def test(self, name0):
        """A test that calls it."""
        if self.kind in NUMBERS:
            out = []
            for at in ('f32', 'f64') if self.kind == 'std::Float' else ('i8', 'i64') if 'Signed' in self.kind else ('u8', 'i64'):
                args = ['n']
                for p, m in self.params:
                    kind = letter(p)
                    value = {'nu': f'{at}(n)', 'no': f'{at}(n)', 'ns': f'List<{at}>.from([{at}(n), 3])', 'sp': f'Span<{at}>{{ n: n, .. }}', 'a': 'std::Mutex<Nest>.new(mk_g(n))', 'b': 'std::Mutex<?String>.new(mk_q(n))'}.get(kind, f'mk_{kind}(n)')
                    name = f'{p}_{at}'
                    if m == 'own':
                        args.append(value)
                    else:
                        out.append(f'{"var" if m == "mut" else "let"} {name}: {type_of(p).replace("T", at) if kind in ("nu", "no", "ns", "sp") else type_of(p)} = {value}')
                        args.append(('mut ' if m == 'mut' else '') + name)
                call = f'{name0}({", ".join(args)})'
                out.append(f'if {call}.error != null {{}}' if self.fails else call)
            return [f'test "{name0}" {{', '    for n in 0..<u64(4) {', *('        ' + l for l in out), '    }', '}']
        name = name0
        out, args = [], ['n']
        made = lambda p: 'std::Channel<String>.new(8)' if letter(p) == 'ch' else f'mk_{letter(p)}(n)' if letter(p) in ('tr', 'pk', 'ou', 'us', 'hm', 'st', 'fv', 'gd', 'sh', *ADDRESSED) else 'mk_l(n)' if p[0] == 'x' and p[1] == 's' else 'mk_s(n)' if p[0] == 'x' else \
            f'std::Mutex<{"Nest" if p[0] == "a" else "?String"}>.new(mk_{"g" if p[0] == "a" else "q"}(n))' if p[0] in 'ab' else \
            'try_s(n + 1)' if p[0] == 'v' else 'mk_l(n)' if p[0] == 'j' else 'n' if p[0] == 'n' else f'mk_{"q" if p[0] == "p" else p[0]}(n)'
        for p, m in self.params:
            if p[0] == 'x' and p[:2] == 'xs':
                value = 'mk_l(n)'
            else:
                value = made(p)
            if letter(p) == 'fv':
                args.append('rd_s' if m == 'own' else 'rd_two')
            elif m == 'own' or letter(p) == 'gd':  # a guard in a name of its own is refused: only a `hold` keeps one
                args.append(value)
            elif letter(p) == 'j':
                out += [f'let {p}_all: List<String> = mk_l(n)', f'let {p}: []String = {p}_all']
                args.append(p)
            else:
                out.append(f'{"var" if m == "mut" else "let"} {p}: {type_of(p).replace("T", "String") if letter(p) in ("x", "xs", "p") else type_of(p)} = {value}')
                args.append(('mut ' if m == 'mut' else '') + p)
        if self.cpu:
            args.append('cpu')
        call = f'{name}({", ".join(args)})'
        if self.kind == 'method':
            own, mode = args.pop(1), self.params[0][1]
            call = f'{own.removeprefix("mut ")}{"->" if mode == "mut" else "."}{name}({", ".join(args)})'
        kind = self.shown
        read = f'sink += stir(n) + {Gen.reader(None, kind, "it")}'
        if self.kind == 'iterator':
            out += [f'for it in {call} {{', '    ' + read, '}']
        elif kind and self.fails:
            out += [f'let it: {TYPES[kind]}!Fail = {call}', 'if it.error == null {', '    ' + read, '}']
        elif self.fails:
            out.append(f'if {call}.error != null {{}}')
        elif kind:
            out += [f'let it: {TYPES[kind]} = {call}', read]
        else:
            out.append(call)
        io = ' (sim: testing::World)' if self.cpu else ''
        first = ['    let io: std::Io = sim.io()', '    let cpu: std::Cpu = io.cpu()'] if self.cpu else []
        after = ['    if sink == 1 {', '        panic("sink")', '    }'] if any('sink' in l for l in out) else []
        return [f'test "{name}"{io} {{', *first, *(['    var sink: u64 = 0'] if any('sink' in l for l in out) else []),
                '    for n in 0..<u64(6) {', *('        ' + l for l in out), '    }', *after, '}']


def letter(name):
    return name[:2] if name[:2] in TYPES else name[0]


def type_of(name):
    return TYPES[letter(name)]


@dataclass
class Var:
    name: str
    mode: str      # var, let, read, mut, own, view, wview, item, lock
    roots: frozenset = frozenset()  # the names it lies in

    @property
    def kind(self):
        return letter(self.name)

    @property
    def writable(self):
        return self.mode in ('var', 'mut', 'own', 'wview')

    @property
    def owned(self):
        return self.mode in ('var', 'let', 'own')


def root(place):
    for i, c in enumerate(place):
        if not (c.isalnum() or c == '_'):
            return place[:i]
    return place


def overlaps(a, b):
    return a == b or a.startswith(b) and a[len(b)] in '.[' or b.startswith(a) and b[len(a)] in '.['


@dataclass
class Env:
    vars: list = field(default_factory=list)
    proofs: set = field(default_factory=set)   # (proof, place)
    moved: set = field(default_factory=set)
    held: set = field(default_factory=set)     # names a loop or a group holds
    lost: set = field(default_factory=set)     # proofs that were there
    busy: set = field(default_factory=set)     # names the call being written changes
    loop: int = 0
    group: int = 0
    lock: int = 0

    def inner(self, **changes):
        e = Env(list(self.vars), set(self.proofs), set(self.moved), set(self.held), set(self.lost) | self.proofs, set(self.busy), self.loop, self.group, self.lock)
        for k, v in changes.items():
            setattr(e, k, v)
        return e


class Gen:
    def __init__(self, random, loose=8, only=(), lock_paths=True):
        self.lock_paths = lock_paths
        self.r = random
        self.only = only
        self.loose = loose  # in 100: how often a choice leaves the model
        self.n = 0
        self.fails = self.cpu = False
        self.result = ''
        self.kind = 'fn'

    def chance(self, percent):
        return self.r.below(100) < percent

    def pick(self, items):
        return self.r.pick(items)

    def fresh(self, kind):
        self.n += 1
        while self.n in (8, 16, 32, 64):  # `u8` is a type
            self.n += 1
        return f'{kind}{self.n}'

    # Places

    def index(self, env):
        if self.kind != 'generic' and self.chance(9):
            return self.reckoned(env)
        counters = [v.name for v in env.vars if v.kind == 'i']
        return self.pick(counters) if counters and self.chance(50) else self.pick('0001')

    def reckoned(self, env):
        """An index that reads something: 0 or 1."""
        if (us := [v.name for v in env.vars if v.kind == 'us']) and self.chance(60):
            p = self.pick(us)
            return self.pick([f'{p}[0]', f'{p}[1]', f'{p}[{p}[1]]', f'({p}.get(1) ?? 0)', f'first_at({p})', f'({p}[0] + 1) % 2', f'{p}.len() % 2'])
        if texts := [v.name for v in env.vars if v.kind == 's']:
            return self.pick([f'{(p := self.pick(texts))}.len() % 2', f'usize(rd_s({p}) % 2)'])
        return self.pick(['usize(n % 2)', 'usize(rd_u(n) % 2)'])

    def place(self, kind, env, want='read'):
        """The text of a place of `kind`, or None. `want`: read, mut, own."""
        loose = self.chance(self.loose)
        for attempt in range(14):
            if not env.vars:
                return None
            v = env.vars[-1 - self.r.below(min(len(env.vars), 4))] if self.chance(45) else self.pick(env.vars)
            ways = ROUTES.get((v.kind, kind))
            if not ways or v.kind in 'ab':
                continue
            if v.name in env.busy and not self.chance(3):
                continue
            if want == 'mut' and not v.writable and not (loose and self.chance(30)):
                continue
            if want == 'own' and not v.owned and not (loose and self.chance(30)):
                continue
            if want != 'read' and v.name in env.held and not loose:
                continue
            if want == 'own' and env.loop and not self.chance(20):
                continue
            text, bad = v.name, False
            for step, _, proof in self.pick(ways):
                if want == 'own' and step == '[#]' and not self.chance(5):
                    bad = True
                if proof and (proof, text) not in env.proofs and not (loose and (proof, text) in env.lost):
                    bad = True
                if proof and '[' in text and not self.chance(3):
                    bad = True
                text += step.replace('#', self.index(env)) if step == '[#]' else step
            if bad or not loose and any(overlaps(text, m) for m in env.moved):
                continue
            return text
        return None

    def change(self, place, env, moved=False):
        """What the model forgets when `place` changes or moves."""
        name = root(place)
        env.lost |= env.proofs
        if not self.chance(self.loose):
            env.proofs = {p for p in env.proofs if not overlaps(p[1], place)}
            for v in list(env.vars):
                if name in v.roots:
                    env.vars.remove(v)
            for v in env.vars:
                if v.name == name:  # through a view: what it lies in changed as well
                    for r in v.roots:
                        env.proofs = {p for p in env.proofs if root(p[1]) != r}
        if moved:
            env.moved.add(place)
        else:
            env.moved = {m for m in env.moved if not (m == place or m.startswith(place + '.'))}

    def taken(self, kind, env, want):
        p = self.place(kind, env, want)
        if p is not None:
            self.change(p, env, want == 'own')
        return p

    # Expressions

    def static(self, env=None):
        """Text that is part of the program, or a view of it."""
        text = self.pick(['"lit"', 'WORD', 'NAMES[1]', '"lit"[1..]', 'cut("lit")', 'cut(WORD)', 'look("lit")', 'cut(cut("lit"))'])
        if env and self.chance(25) and (p := self.place('s', env)):
            return self.pick([f'pick("lit", {p}, {self.num(env, 2)})', f'pick({p}, "lit", {self.num(env, 2)})', f'find_in({p}, {self.num(env, 2)}) ?? "k"'])
        return text

    def lent(self, env, deep=0):
        """A text lent through new values: a literal or a call that holds a view of a place, as receiver, argument and item."""
        p = self.lent(env, deep + 1) if deep < 2 and self.chance(30) else self.place('s', env) or 'WORD'
        q = (self.place('s', env) if self.chance(60) else None) or '"lit"'
        p, q = (q, p) if self.chance(20) else (p, q)
        l, n = self.place('l', env), self.num(env, 2)
        if self.chance(22):
            # What a call gives, used at once: its field, its item, a part of it, a view through `->`, the value of a `try`.
            r, m = self.place('r', env), self.taken('m', env, 'mut') if self.chance(40) else None
            pop = self.taken('l', env, 'mut') if self.chance(40) else None
            return self.pick(['mk_r(1).name', 'mk_l(1)[0]', 'mk_d(2).b[1..]', f'passed([{p}.clone(), mk_s(1)])[0]',
                              *([f'look({r}).name', f'look({r}).title().trim()'] if r else []), *([f'look({l})[1]', f'look({l})[..<1][0]'] if l else []),
                              *([f'{m}->at(0).trim()'] if m else []), *([f'({pop}->pop() ?? "none").trim()'] if pop else []), *(['(try try_s(n)).trim()'] * 2 if self.fails else [])])
        two, one = f'Twins{{ a: {p}, b: {q} }}', f'Kind.One{{ s: {p} }}'
        return self.pick([
            f'{two}.head()', f'{two}.tail()', f'{two}.a', f'head_of({n}, {two})', f'look({two}).tail()', f'Deeper{{ two: {two}, c: {q} }}.deep()', f'Deeper{{ two: {two}, c: {q} }}.inner().head()',
            f'deep_of({n}, Deeper{{ two: {two}, c: {q} }})', f'{one}.text()', f'text_of({n}, {one})', f'Kind.Both{{ two: {two}, c: {q} }}.text()', f'first_in([{p}, {q}])', f'[{p}, {q}][{self.pick("01")}]',
            f'first_two([{two}])', f'Maybe{{ q: {p}, c: {q} }}.or_c()', f'or_none({p})', f'look({p}).trim()', f'cut({p})[1..]', f'pick({p}, {q}, {n}).trim()', f'(find_in({p}, {n}) ?? {q}).trim()',
            *([f'Many{{ xs: {l}, c: {p} }}.at(0)', f'Many{{ xs: {l}, c: {p} }}.all()[1]', f'first_in({l}[..<1])'] if l else [])])

    def lent_texts(self, env):
        """The same for the subject of a loop."""
        p, q, l = self.place('s', env) or 'WORD', self.lent(env, 1), self.place('l', env)
        two = f'Twins{{ a: {p}, b: {q} }}'
        return self.pick([f'[{p}, {q}]', f'{two}.each()', f'Deeper{{ two: {two}, c: {p} }}.inner().each()', f'each_of([{p}, {q}])',
                          *([f'Many{{ xs: {l}, c: {q} }}.{end}' for end in ('xs', 'all()', 'all()[0..]', 'each()')] + [f'look({l})'] if l else [])])

    def read(self, kind, env):
        """An argument that is only read: a place, a view or a new value."""
        if kind == 's' and self.kind != 'generic' and self.chance(6):
            return self.lent(env)
        if kind == 's' and self.kind != 'generic' and self.chance(4):
            return f'({text})' if '??' in (text := self.static(env)) else text
        k = self.r.below(100)
        if k < 78 or kind not in 'sq':
            p = self.place(kind, env)
            if p is not None:
                return p
        elif k < 82 and kind == 's':
            p = self.place('l', env)
            if p:
                return f'first({p})'
        elif k < 85 and kind == 's':
            p = self.place('s', env)
            if p:
                return self.pick([f'{p}.trim()', f'look({p})', f'{p}[1..]', f'pick_one({p}, {self.num(env, 2)})', f'{p}[{self.reckoned(env)}..]', f'{p}[..<{p}.len()]', f'{p}[{self.reckoned(env)}..<{p}.len()]'])
        elif k < 88 and kind == 's':
            p = self.place('r', env)
            if p:
                return f'{p}.title()'
        elif k < 90 and kind == 's':
            p = self.place('g', env)
            if p:
                return f'{p}.item({self.index(env)})'
        elif k < 92:
            if self.chance(40) and (h := self.handle(env)):
                return f'{h[0]}.{"at" if kind == "s" else "get"}({h[1]})'
            p = self.place('m', env)
            if p:
                return f'{p}.at(0)' if kind == 's' else f'{p}.get({self.num(env, 2)})'
        elif k < 96 and kind == 's':
            p, q = self.place('q', env), self.place('s', env)
            if p and q:
                return f'({p} ?? {q})'
        return self.value(kind, env)

    def value(self, kind, env, deep=0):
        """A new or moved value."""
        if self.fails and kind in 'sq' and self.chance(4 if env.group else 14):
            return f'try try_{kind}({self.num(env, 2)})'
        k = self.r.below(100)
        if kind in PLAIN:
            p = self.place(kind, env) if k < 45 else None
            return p or (self.pick(LENT[kind]) if k < 80 else self.made(kind, env))
        if kind == 'n':
            return self.num(env)
        if kind == 'nu':
            return self.sum(env)
        if kind == 'no':
            return self.pick(['null', self.sum(env)])
        if kind in ('x', 'p', 'xs'):
            p = self.taken(kind, env, 'own') if k < 40 else None
            if p:
                return f'own {p}'
            p = self.place(kind, env) or self.place('x', env)
            return f'{p}.clone()' if p else 'x0.clone()'
        if k < 26 and kind != 'u':
            p = self.taken(kind, env, 'own')
            if p:
                return f'own {p}'
        elif k < 34:
            p = self.taken(kind, env, 'mut')
            if p:
                return f'mem::replace(mut {p}, {self.beside(p, env, lambda: self.value(kind, env, deep + 1) if deep < 2 else self.made(kind, env))})'
        elif k < 46:
            p = self.place(kind, env)
            if p and kind != 'w':
                return p if kind == 'u' else f'{p}.clone()'
        elif k < 58 and deep < 2:
            v = lambda t: self.value(t, env, deep + 1)
            if kind == 'tr':
                return f'Tree.Node{{ name: {v("s")}, at: {v("u")}, left: {v("tr")}, right: {v("tr")} }}' if self.chance(60) else 'Tree.Leaf'
            if kind == 'pk':
                return f'Pocket<String>{{ item: {v("s")}, spare: {v("q")}, more: {v("l")} }}'
            if kind == 'sg':
                return self.pick([*LENT['sg'], f'Shape.Label{{ text: {v("s")} }}'])
            if kind == 'si':
                return f'Sign{{ at: [{v("s")}, {v("s")}], n: {v("n")} }}'
            if kind in ('u', 'q', 'z', 'y', 'ot'):
                return 'null' if self.chance(45) else v(OF[kind])
            if kind == 'r':
                return f'Named{{ id: {v("n")}, name: {v("s")} }}'
            if kind == 'd':
                return f'Duo{{ a: {v("s")}, b: {v("s")} }}'
            if kind == 'f':
                return f'Deep{{ at: {v("u")}, text: {v("q")}, named: {v("z")} }}'
            if kind == 'e':
                return self.pick([lambda: 'Cell.Empty', lambda: f'Cell.Full{{ n: {v("n")}, text: {v("s")}, opt: {v("q")} }}',
                                  lambda: f'Cell.Pair{{ who: {v("r")}, at: {v("u")} }}'])()
        elif k < 66:
            if kind == 'q':
                p = self.taken('st', env, 'mut') if self.chance(30) else None
                if p:
                    return f'{p}->remove({self.beside(p, env, lambda: self.read("s", env))})'
                p = self.taken('l', env, 'mut')
                if p:
                    return f'{p}->pop()'
                p = self.taken('m', env, 'mut')
                if p:
                    return f'{p}->remove({self.num(env, 2)})'
                p = self.taken('pk', env, 'mut') if self.chance(40) else None
                if p:
                    return f'{p}->turn()'
                p = self.taken('q', env, 'mut')
                if p:
                    return f'swapped(mut {p})'
            if kind == 's' and self.chance(30) and (h := self.handle(env, 'mut')):
                return f'{h[0]}->remove({h[1]})'
            if kind == 's':
                p = self.taken('r', env, 'own')
                if p:
                    return f'(own {p}).into_name()'
                p = self.place('s', env)
                if p:
                    piece = self.pick([p, p, f'{p}[1..]', f'{p}.trim()', f'look({p})', f'{p}.len()', self.num(env, 2)])
                    text = f'"${{{piece}}} and ${{n}}"'
                    return text if '"' not in piece and self.chance(80) else f'"${{{p}}} and ${{n}}".trim().clone()'
            if kind == 'z':
                p = self.taken('k', env, 'mut')
                if p:
                    return f'{p}->pop()'
        elif k < 75 and deep < 2:
            return f'passed({self.value(kind, env, deep + 1)})'
        return self.made(kind, env)

    def handle(self, env, want='read'):
        """A handle map, and a handle for it."""
        if not (p := self.place('hm', env, want)):
            return None
        if want == 'mut':
            self.change(p, env)
        hd = None if self.chance(25) else self.place('hd', env)
        return p, hd or f'handle({p}, {self.pick("01")})'

    def beside(self, place, env, make):
        before = set(env.busy)
        env.busy.add(root(place))
        out = make()
        env.busy = before
        return out

    def made(self, kind, env):
        kind = {'p': 'q'}.get(kind, kind)
        return f'mk_{kind}({self.num(env, 2)})'

    def reader(self, kind, text):
        if kind in RECORDS or kind == 'tr':
            return f'{text}.rd()'
        if kind == 'pk':
            return f'rd_pk(1, {text})'
        if kind == 'fv':
            return f'{text}("a")'
        if kind == 'he':
            return f'rd_s({text}.value)'
        if kind == 'j':
            return f'rd_l({text})'
        if kind in ('jv', 'sv'):
            return f'rd_p({text}.error)'
        return f'rd_{kind}({text})'

    def writer(self, kind, text):
        if kind == 'pk':
            return f'chg_pk(1, mut {text})'
        return f'{text}->chg()' if kind in RECORDS or kind == 'tr' else f'chg_{kind}(mut {text})'

    def num(self, env, deep=0):
        """A `u64`."""
        if self.fails and deep < 2 and self.chance(3 if env.group else 8):
            return f'try try_u({self.num(env, 2)})'
        k = self.r.below(100)
        if deep >= 2 or k < 12:
            p = self.place('n', env) if self.chance(60) else None
            return p or self.pick(['n', 'n', 'n + 1', 't', '1', '2', '3'])
        if k < 50:
            if self.chance(6):
                p, q = self.place('s', env), self.place('s', env)
                if p and q:
                    return f'rd_l([{p}, {q}])'
            if self.chance(8) and (p := self.place('fv', env)) and (q := self.place('s', env)):
                return f'{p}({q})'
            kind = self.pick([*'sssqquzyreedfgwlkcomhj', 'tr', 'pk', 'ou', 'us', 'hm', 'st'])
            p = self.read(kind, env) if kind != 'j' else self.place('j', env)
            if p and not (kind in (*RECORDS, 'tr') and p.startswith('mk_')) and not p.startswith('own ') and not p.startswith('mem::'):
                return self.reader(kind, p)
        elif k < 60:
            kind = self.pick([*'ssqquzyreedfgwlkcomhn', 'tr', 'pk', 'ou', 'us', 'hm', 'st'])
            p = self.taken(kind, env, 'mut')
            if p and kind == 'l' and self.chance(25):
                return f'chg_j(mut {p}[{self.pick(["..<1", "1..", "0..<2"])}])'
            if p and kind == 's' and self.chance(8):
                return f'chg_s(mut slot(mut {p}))'
            if p:
                return self.writer(kind, p)
        elif k < 66:
            kind = self.pick([*'ssqzyredfgwlkcomh', 'tr', 'pk', 'us', 'us', 'hm', 'st', 'gd'])
            p = self.taken(kind, env, 'own')
            if p:
                return f'take(own {p})'
        elif k < 74:
            how, a, b = self.pick([('mix_ss(mut {}, {})', 's', 's'), ('mix_ls(mut {}, {})', 'l', 's'), ('mix_qs(mut {}, {})', 'q', 's')])
            p = self.taken(a, env, 'mut')
            if p:
                return how.format(p, self.beside(p, env, lambda: self.read(b, env)))
        elif k < 78:
            p = self.place('s', env)
            how, b = self.pick([('mix_se({}, mut {})', 'e'), ('mix_sg({}, mut {})', 'g')])
            q = p and self.beside(p, env, lambda: self.taken(b, env, 'mut'))
            if q:
                return how.format(p, q)
        elif k < 82:
            p = self.place('s', env)
            if p:
                return f'mix_sn({p}, {self.num(env, deep + 1)})'
        elif k < 85:
            p = self.taken('s', env, 'own')
            if p:
                return f'give_ss(own {p}, {self.beside(p, env, lambda: self.read("s", env))})'
        elif k < 88:
            return self.callback(env)
        elif k < 92:
            kind = self.pick('sqely')
            p = self.taken(kind, env, 'mut')
            if p:
                return f'put(mut {p}, {self.beside(p, env, lambda: self.value(kind, env, 1))})'
        elif k < 94:
            p = self.taken('e', env, 'mut')
            if p:
                return f'{p}->end()'
        elif k < 96:
            p = self.place('u', env)
            if p:
                return f'({p} ?? {self.num(env, deep + 1)})'
        return f'({self.num(env, deep + 1)} + {self.num(env, deep + 1)})'

    def callback(self, env):
        inner = env.inner(loop=0, group=0)
        inner.vars = [Var(v.name, 'view', v.roots) for v in inner.vars]
        if self.chance(10) and (p := self.place('l', env)) and (q := self.place('fv', env)):
            return f'sum_by({p}, {q})'
        if self.chance(50):
            p = self.place('l', env)
            if p:
                name = self.fresh('s')
                inner.vars.append(Var(name, 'item'))
                fails, self.fails = self.fails, False
                body = self.num(inner, 1)
                self.fails = fails
                return f'sum_by({p}, fn({name}: String) u64 {{ return rd_s({name}) + {body} }})'
        name = self.fresh('n')
        inner.vars.append(Var(name, 'item'))
        fails, self.fails = self.fails, False
        body = self.num(inner, 1)
        self.fails = fails
        return f'run_with({self.num(env, 2)}, fn({name}: u64) u64 {{ return {name} + {body} }})'

    def test(self, env, deep=0):
        """A condition: (text, proofs when true, proofs when false)."""
        k = self.r.below(100)
        if k < 40:
            kind = self.pick('qqquuzzyp' if self.kind == 'generic' else 'qqqquuzzyy')
            p = self.place(kind, env)
            if p and (('some', p) not in env.proofs or self.chance(10)):
                proof = {('some', p)}
                return (f'{p} == null', set(), proof) if self.chance(50) else (f'{p} != null', proof, set())
        elif k < 46:
            p = self.place(self.pick(['v', 'v', 'jv', 'sv']), env) or self.place('v', env)
            if p and (('ok', p) not in env.proofs or self.chance(10)):
                proof = {('ok', p)}
                failed = {('some', p + '.error')}
                return (f'{p}.error == null', proof, failed) if self.chance(50) else (f'{p}.error != null', failed, proof)
        elif k < 70 and deep < 2:
            a, yes, no = self.test(env, deep + 1)
            both = self.chance(50)
            keep = env.proofs
            env.proofs = keep | (yes if both else no)
            b, yes2, no2 = self.test(env, deep + 1)
            env.proofs = env.proofs & keep if not self.chance(self.loose) else keep
            a, b = (f'({x})' if '&&' in x or '||' in x else x for x in (a, b))
            return (f'{a} && {b}', yes | yes2, set()) if both else (f'{a} || {b}', set(), no | no2)
        elif k < 74 and deep < 2:
            a, yes, no = self.test(env, deep + 1)
            return f'!({a})', no, yes
        elif k < 79:
            p = self.place('s', env)
            if p:
                return f'{p} == {self.read("s", env)}', set(), set()
        elif k < 82:
            p = self.place(self.pick('lkco'), env)
            if p:
                return f'{p}.len() > 1', set(), set()
        text = self.num(env, 1)
        if not any(c.isalpha() for c in text):
            text = 'n'
        return (f'flag({text})' if self.chance(50) else f'{text} > {self.pick("1234")}'), set(), set()

    # Statements

    def block(self, env, depth, most=4):
        out = []
        for _ in range(1 + self.r.below(most)):
            s = self.statement(env, depth)
            out += s
            if s and s[-1].kids is None and leaves(s[-1].text) and not self.chance(2):
                break
        return out

    def merge(self, env, before, ends):
        """After a block: only the proofs every way through it keeps; every move."""
        ways = [e.proofs for e, kids in ends if not (kids and kids[-1].kids is None and leaves(kids[-1].text))]
        env.proofs = set.intersection(*ways) if ways else set()
        for e, kids in ends:
            if not (kids and kids[-1].kids is None and leaves(kids[-1].text)):
                env.moved |= e.moved
                gone = {v.name for v in env.vars} - {v.name for v in e.vars}
                env.vars = [v for v in env.vars if v.name not in gone]
        names = {v.name for v in before.vars}
        for e, _ in ends:
            env.lost |= {p for p in e.lost | e.proofs if root(p[1]) in names}
        env.proofs = {p for p in env.proofs if root(p[1]) in names}

    def asked(self, what, env, depth):
        """A statement of the construct `what`."""
        shapes = {'endless': 5, 'for-cond': 20, 'for-let': 38, 'for-range': 48, 'for-each': 70}
        if what in shapes:
            return self.loop(env, depth, shapes[what])
        if what == 'closure':
            return [Node(f't += {self.callback(env)}')]
        if what in ('constant', 'number'):
            return self.number(env, depth)
        if what in ('call', 'iterator', 'method', 'generic'):
            return [Node(f't += {self.num(env)}')]
        if what == 'let':
            return self.statement(env, depth, 15)
        if what == 'view-write':
            return self.view_write(env)
        if what == 'view-beside':
            return self.view_beside(env)
        if what == 'view-paths':
            return self.view_paths(env, depth)
        if what == 'failing-view':
            return self.failing_view(env)
        if what in EXTRA:
            return self.extra(env, depth, what)
        make = {'view': self.view, 'mut-view': self.writable_view, 'assign': self.assign, 'container': self.container, 'exit': self.leave}.get(what)
        if make:
            return make(env)
        if what == 'swap':
            return self.statement(env, depth, 47)
        make = {'if': self.branch, 'match': self.match, 'late-let': self.late, 'lock': self.locked, 'taskgroup': self.group}[what]
        if what == 'taskgroup' and (not self.cpu or env.lock):
            return []
        return make(env, depth)

    def statement(self, env, depth, k=None):
        if k is None and depth < 5:
            if (asked := [w for w in self.only if w != 'lent']) and self.chance(40):
                return self.asked(self.pick(asked), env, depth)
            if self.kind in NUMBERS and self.chance(55):
                return self.number(env, depth)
            if self.kind in ('fn', 'method', 'iterator') and self.chance(9):
                return self.extra(env, depth, self.pick(EXTRA))
            if self.chance(8) and (made := self.locked(env, depth)):
                return made
            if self.kind in ('fn', 'iterator', 'generic') and self.chance(5 if self.kind == 'fn' else 12):
                return self.pick([self.view_write, self.view_beside, lambda e: self.view_paths(e, depth)])(env)
            if self.kind != 'generic' and self.chance(2):
                return self.failing_view(env)
            if self.chance(1):
                return self.pointer_write(env)
            if self.cpu and depth < 4 and not env.group and self.chance(5 if env.lock else 12):
                return self.group(env, depth)
        k = self.r.below(100) if k is None else k
        if depth >= 5 and k >= 52:
            k = self.r.below(52)
        if k < 9:
            return self.view(env)
        if k < 13:
            return self.writable_view(env)
        if k < 19:
            kind = self.pick([*'sssqqqurzyedfgwlkcom', 'tr', 'pk', 'ou'] if self.kind != 'generic' else 'xxpps')
            text = self.value(kind, env)
            name = self.fresh(kind)
            env.vars.append(Var(name, 'var' if self.chance(80) else 'let'))
            if kind in OF and text != 'null' and not text.startswith(('mk_', 'mem', 'try', 'swapped', 'own', 'passed')) and '->' not in text:
                env.proofs.add(('some', name))
            return [Node(f'{"var" if env.vars[-1].mode == "var" else "let"} {name}: {type_of(name)} = {text}')]
        if k < 32:
            return self.assign(env)
        if k < 42:
            return [Node(f't += {self.num(env)}')]
        if k < 46:
            return self.container(env)
        if k < 48:
            kind = self.pick('sqqrely')
            a, b = self.taken(kind, env, 'mut'), self.taken(kind, env, 'mut')
            if a and b and a != b:
                return [Node(f'mem::swap(mut {a}, mut {b})')]
            return []
        if k < 52:
            return self.leave(env)
        if k < 69:
            return self.branch(env, depth)
        if k < 79:
            return self.match(env, depth)
        if k < 93:
            return self.loop(env, depth)
        if k < 96:
            return self.late(env, depth)
        if k < 98:
            return self.locked(env, depth)
        if self.cpu and not env.lock:
            return self.group(env, depth)
        return [Node(f't += {self.num(env)}')]

    def view(self, env):
        kind = self.pick([*'ssssrdfeegqqzyulkcjj', 'tr', 'tr', 'pk', *ADDRESSED]) if self.kind != 'generic' else self.pick('xxps')
        if kind == 'j':
            p = self.place('l', env)
            if not p:
                return []
            text = f'{p}[{self.pick(["1..", "..<1", "..<2"])}]'
        elif kind == 'd' and self.chance(50):
            p, q = self.read('s', env), self.read('s', env)
            text = None if any(x.startswith(('own ', 'mk_', 'mem', '"', 'try', 'passed')) for x in (p, q)) else f'Duo{{ a: {p}, b: {q} }}'
        elif kind in 'zey' and self.chance(20) and (p := self.place('g', env)):
            kind, text = ('z', f'{p}.kid({self.num(env, 2)})') if kind == 'z' else ('e', f'{p}.cell_at({self.index(env)})')
        elif kind == 'q' and self.chance(30) and (p := self.place('l', env)):
            text = f'find({p}, {self.num(env, 2)})'
        elif kind == 's' and self.chance(12):
            text = self.static(env)
        elif kind in 'sq':
            text = self.read(kind, env)
        elif kind == 'sg' and self.chance(30) and (p := self.place('ot', env)):
            text = f'{p} ?? {self.place("sg", env) or self.pick(LENT["sg"])}'
        elif self.chance(8):
            text = (p := self.taken(kind, env, 'mut')) and f'slot(mut {p})'
        else:
            text = self.place(kind, env)
        if not text:
            return []
        name = self.fresh(kind)
        env.vars.append(Var(name, 'view', self.lies_in(text, env)))
        return [Node(f'let {name}: {type_of(name)} = {text}')]

    def lies_in(self, text, env):
        out = set()
        for v in env.vars:
            if re.search(rf'\b{v.name}\b', text):
                out |= {v.name} | v.roots
        return frozenset(out)

    def writable_view(self, env):
        on = None
        kind = self.pick([*'sssrdfeeegqqzylkc', 'tr', 'tr', 'pk', *ADDRESSED]) if self.kind != 'generic' else self.pick('xp')
        k = self.r.below(100)
        if k < 75:
            text = self.taken(kind, env, 'mut')
            text = text and f'mut {text}'
        else:
            how, on, kind = self.pick([('mut {}->at(0)', 'm', 's'), ('mut {}->title()', 'r', 's'), ('mut {}->inside()', 'pk', 's'), ('mut {}->item(0)', 'g', 's'),
                                       ('mut {}->cell_at(0)', 'g', 'e'), ('mut slot(mut {})', kind, kind), ('mut {}->get(0)', 'l', 'q'),
                                       ('mut {}->get(1)', 'm', 'q'), ('mut {}->kid(1)', 'g', 'z'), ('mut {}->at(@)', 'hm', 's'), ('mut {}->get(@)', 'hm', 'q')])
            p = self.taken(on, env, 'mut')
            text = p and how.format(p)
            if text and '@' in text:
                text = text.replace('@', self.place('hd', env) or f'handle({p}, 0)')
        if not text:
            return []
        name = self.fresh(kind)
        env.vars.append(Var(name, 'wview', self.lies_in(text, env)))
        word = '?mut ' + TYPES[OF[kind]] if text.endswith((')->get(0)', '->get(0)', '->get(1)', '->kid(1)')) or on == 'hm' and kind == 'q' else 'mut ' + TYPES[kind]
        return [Node(f'let {name}: {word} = {text}')]

    def assign(self, env):
        if self.kind != 'generic' and self.chance(4) and (g := self.taken('g', env, 'mut')):
            # The call changes what the right side reads, which runs before it.
            kind = self.pick([*PLAIN, 'n', 'u'])
            to, of = (self.pick([p for p, k in PARTS.items() if k == kind]) for _ in range(2))
            return [Node(f'{g}->cleared(){to} = look({g}{of})')]
        kind = self.pick([*'sssqqqquuuzzzyyyeeerdfgnnlkcom', 'tr', 'tr', 'pk', 'ou', 'us', *ADDRESSED] if self.kind != 'generic' else 'xpps')
        for _ in range(3):
            text = self.value(kind, env)
            p = self.place(kind, env, 'mut')
            if p:
                break
        else:
            return []
        self.change(p, env)
        if kind in OF and (text.startswith(tuple('0123456789"')) or text.endswith('}')):
            env.proofs.add(('some', p))
        for case in ('Full', 'Pair', 'Node'):
            if text.startswith(('Cell.' + case, 'Tree.' + case)):
                env.proofs.add((case, p))
        view = any(v.name == p and (v.mode in ('mut', 'wview')) for v in env.vars)
        sign = self.pick(['+=', '=', '+=']) if kind == 'n' else '='
        if self.kind != 'generic' and re.search(r'\[[01]\]', p) and self.chance(15):
            # An index that reads another list, which the value may take away: the index is evaluated first.
            other = self.pick('lk')
            taken = self.chance(50)
            if q := self.taken(other, env, 'own') if taken else self.place(other, env):
                index = self.pick([f'{q}.len() % 2', f'usize(rd_{other}({q}) % 2)', f'usize({q}[0].id % 2)' if other == 'k' else f'{q}[1].len() % 2'])
                p = re.sub(r'\[[01]\]', lambda _: f'[{index}]', p, count=1)
                if taken:
                    text = f'take(own {q})' if kind == 'n' else f'mk_{kind}(take(own {q}))'
        return [Node(f'{p}{".*" if view else ""} {sign} {text}')]

    def container(self, env):
        kind = self.pick('llkcom') if self.kind != 'generic' else 'xs'
        p = self.taken(kind, env, 'mut')
        if not p:
            return []
        if kind == 'l' and self.chance(20) and (q := self.beside(p, env, lambda: self.place('l', env))):
            # A run of items takes copies of another run.
            a = self.pick(['0', self.reckoned(env)])
            run = f'[{a}..<{a} + 1]' if a.isalnum() else '[0..<1]'
            return [Node(f'{p}{run} = {q}{self.pick(["[..<1]", "[1..<2]"])}')]
        if kind == 'm':
            return [Node(self.pick([f'{p}->put({self.num(env, 2)}, {self.value("s", env)})', f'{p}->clear()']))]
        item = STEPS[kind][0][1]
        k = self.r.below(10)
        if k < 7:
            return [Node(f'{p}->push({self.value(item, env)})')]
        if k < 8 and kind == 'l':
            name = self.fresh('s')
            return [Node(f'{p}->keep_where(fn({name}: String) bool {{ return rd_s({name}) > {self.num(env.inner(loop=1), 1)} }})')]
        return [Node(self.pick([f'{p}->clear()', f'{p}->reverse()', f'{p}->swap(0, 1)']))]

    def leave(self, env, soft=False):
        k = self.r.below(100)
        if self.kind == 'iterator' and k < 60:
            return [Node(f'yield {self.item(env)}')]
        if env.loop and k < 60:
            return [Node(self.pick(['break', 'continue']))]
        if k < 97 and not env.group:
            return [self.back(env)]
        return [Node('panic("left")')] if self.chance(30) else []

    def item(self, env):
        return self.value('s', env) if self.result == 's' else self.lying(env)

    def lying(self, env):
        """A place in the parameter the result lies in."""
        kind, name = self.result.rstrip('!').split(' in ')
        inner = env.inner()
        inner.vars = [v for v in env.vars if v.name == name or name in v.roots]
        whole = name + ''.join(step.replace('#', '0') for step, _, _ in lends(name, kind)[0])
        if LENT[kind] and self.chance(35 if kind in ADDRESSED else 12):
            return self.pick(LENT[kind])
        text = self.place(kind, inner) or whole
        if kind == 'sg' and self.chance(15) and (p := self.place('ot', inner)):
            return f'{p} ?? {text}'
        return f'look({text})' if self.chance(15) else text

    def back(self, env):
        r = self.result.rstrip('!')
        if self.kind == 'iterator' or not r:
            if self.fails and self.chance(30):
                return Node(f'return {self.failure(env)}')
            return Node('return')
        if self.fails and self.chance(15):
            return Node(f'return {self.failure(env)}')
        if ' in ' in r:
            return Node(f'return {self.lying(env)}')
        if r == 'n':
            return Node(f'return {self.pick(["t", "t", self.num(env)])}')
        if self.chance(50):
            p = self.place(r, env, 'own')
            if p:
                return Node(f'return {p}')
        text = self.value(r, env)
        return Node(f'return {text.removeprefix("own ")}')

    def failure(self, env):
        return self.pick(['Fail.Bad', lambda: f'Fail.Worse{{ msg: {self.value("s", env)} }}'][:1]) if self.chance(50) else \
            f'Fail.Worse{{ msg: {self.value("s", env)} }}'

    def branch(self, env, depth):
        text, yes, no = self.test(env)
        a, b = env.inner(), env.inner()
        a.proofs |= yes
        b.proofs |= no
        # A guard: a short block that leaves
        if self.chance(35):
            kids = [] if self.chance(60) else self.block(a, depth + 1, 2)
            if not (kids and leaves(kids[-1].text)):
                kids += self.leave(a) or [Node('t += 1')]
            other = None
        else:
            kids = self.block(a, depth + 1)
            other = self.block(b, depth + 1) if self.chance(45) else None
        if not kids:
            kids = [Node('t += 1')]
        if other == []:
            other = None
        self.merge(env, env.inner(), [(a, kids), (b, other or [])])
        return [Node(f'if {text} {{', kids, other)]

    def match(self, env, depth):
        kind = self.pick([*'eeeeeyyyuqns', 'tr', 'tr', 'er', 'er'])
        p = self.place(kind, env)
        if self.kind != 'generic' and kind in 'sn' and self.chance(60):
            p = self.lent(env) if kind == 's' else self.num(env, 1)
        if not p or p.startswith('own ') or p.isdigit():
            return []
        arms = []
        if kind == 'tr':
            order = [(['Tree.Leaf'], set()), (['Tree.Node'], {('Node', p)})]
            if self.chance(30):
                order = [order[1], (['_'], set())]
        elif kind == 'er':
            order = [(['null'], {('ok', p.removesuffix('.error'))}), (['Fail.Bad'], {('some', p)}), (['Fail.Worse'], {('some', p), ('Worse', p)})]
            if self.chance(30):
                order[1:] = [(['_'], {('some', p)})]
            if ('some', p) in env.proofs:
                order = order[1:]
        elif kind in ('e', 'y'):
            maybe = kind == 'y' and ('some', p) not in env.proofs
            order = [(['Cell.Full'], {('Full', p)}), (['Cell.Pair'], {('Pair', p)}), (['Cell.Empty'], set())]
            if self.chance(35):
                order = [order[self.r.below(2)], (['_'], set())]
            elif self.chance(20):
                order = [order[0], (['Cell.Pair', 'Cell.Empty'], set())]
            if maybe:
                order = [(names, proofs | {('some', p)}) for names, proofs in order]
                if self.chance(25) and order[-1][0] == ['_']:
                    order[-1] = (['null', '_'], set())
                else:
                    order.insert(0, (['null'], set()))
        elif kind == 'u' and ('some', p) not in env.proofs:
            order = [(['null'], set()), (['0..=5'], {('some', p)}), (['_'], {('some', p)})]
        elif kind == 'q' and ('some', p) not in env.proofs:
            order = [(['null'], set()), (['"a"'], {('some', p)}), (['_'], {('some', p)})]
        else:
            order = [(['"a"' if kind in 'qs' else '1..=3'], set()), (['_'], set())]
        ends = []
        for names, proofs in order:
            e = env.inner()
            e.proofs |= proofs
            kids = [] if self.chance(8) else self.block(e, depth + 2, 3)
            arms.append(Node(f'{", ".join(names)} => {{', kids, pinned=True))
            ends.append((e, kids))
        self.merge(env, env.inner(), ends)
        return [Node(f'match {p} {{', arms)]

    # Numbers of a type parameter, and constants

    def sum(self, env, deep=0):
        """An expression of type `T`."""
        whole = self.kind != 'std::Float'
        k = self.r.below(100)
        if self.kind == 'std::Number':
            k = k % 60
        if deep > 2 or k < 25:
            return self.place('nu', env) or '1'
        if k < 42:
            return self.pick(['0', '1', '2', '3', '7', '127'] if whole else ['0.5', '1.0', '2.0'])
        if k < 62:
            sign = self.pick(['+', '-', '*', '+', '-'] if self.kind == 'std::Number' else ['+', '-', '*', '/', '%', '+', '-'])
            return f'({self.sum(env, deep + 1)} {sign} {self.sum(env, deep + 1)})'
        if k < 78:
            top = self.pick(['T.MAX', 'T.MIN', 'T.MAX'] if whole else ['T.MAX', 'T.EPSILON', 'T.INF'])
            return self.pick([top, f'({top} {self.pick("+-/" if whole else "*/")} {self.pick("123")}{"" if whole else ".0"})'])
        if k < 84:
            p = self.place('no', env)
            return f'({p} ?? {self.sum(env, deep + 1)})' if p else 'T.MAX'
        if k < 91:
            return f'T({self.pick(["n", "SMALL", "LIMIT", "3", "LAST", "2 + 1"])})'
        if k < 95 and 'Signed' in self.kind:
            return f'(-{self.sum(env, deep + 1)})'
        if k < 98 and whole:
            return f'({self.sum(env, deep + 1)} {self.pick(["&", "|", "^", "<<", ">>", "+%", "*%"])} {self.sum(env, deep + 1)})'
        return self.pick(['T(4)', 'T.MAX'])

    def constant(self, env):
        """A `u64` with constants in it."""
        return self.pick(['SMALL', 'LAST', '(SMALL + 1)', '(LAST - SMALL)', '(u64(LIMIT) * 2)', '(2 + 3 * 4)', 'u64(u8.MAX)', '(u64.MAX - LAST) / 1000',
                          'u64(u8.MAX - 1)', '(n + SMALL * 2)', '(n % (LAST - 1))', '(1 + 2 + n)', 'u64(i8.MAX - 1)', '(SMALL - LAST)', '(n - 0)'])

    def number(self, env, depth):
        if self.kind not in NUMBERS:
            k = self.r.below(10)
            if k < 5:
                return [Node(f't += {self.constant(env)}')]
            if k < 7:
                name = self.fresh('n')
                env.vars.append(Var(name, 'var'))
                return [Node(f'var {name}: u64 = {self.constant(env)}')]
            if k < 9:
                return [Node(f'if {self.pick(["n", "t"])} {self.pick(["==", "<", ">", "!="])} {self.constant(env)} {{', self.block(env.inner(), depth + 1, 2) or [Node('t += 1')])]
            return [Node(f't = t % {self.constant(env)}')]
        k = self.r.below(100)
        if k < 22:
            kind = self.pick(['nu', 'nu', 'no'] + ['ns'] + ['sp'] * ('Integer' in self.kind))
            name = self.fresh(kind)
            text = {'nu': self.sum(env), 'no': self.pick(['null', self.sum(env)]), 'ns': f'List<T>.from([{self.sum(env)}, {self.sum(env)}])',
                    'sp': self.pick(['Span<T>{ n: n, .. }', f'Span<T>{{ lo: {self.sum(env)}, n: SMALL, .. }}', f'Span<T>{{ mid: {self.sum(env)}, n: 1, .. }}'])}[kind]
            env.vars.append(Var(name, 'var' if self.chance(70) else 'let'))
            if kind == 'no' and text != 'null':
                env.proofs.add(('some', name))
            return [Node(f'{"var" if env.vars[-1].mode == "var" else "let"} {name}: {type_of(name)} = {text}')]
        if k < 50:
            kind = self.pick(['nu', 'nu', 'nu', 'no'])
            p = self.place(kind, env, 'mut')
            if not p:
                return []
            self.change(p, env)
            view = '.*' if any(v.name == p and v.mode in ('mut', 'wview') for v in env.vars) else ''
            if kind == 'no':
                text = self.pick(['null', self.sum(env)])
                if text != 'null':
                    env.proofs.add(('some', p))
                return [Node(f'{p}{view} = {text}')]
            return [Node(f'{p}{view} {self.pick(["=", "+=", "-=", "*="])} {self.sum(env)}')]
        if k < 75:
            test, yes, no = f'{self.sum(env)} {self.pick(["==", "!=", "<", ">", "<=", ">="])} {self.sum(env)}', set(), set()
            if self.chance(35) and (p := self.place('no', env)):
                test, yes = f'{p} != null', {('some', p)}
                if self.chance(50):
                    test += f' && {self.sum(env)} > {p}'
            a, b = env.inner(), env.inner()
            a.proofs |= yes
            kids = self.block(a, depth + 1, 3) or [Node('t += 1')]
            other = self.block(b, depth + 1, 2) if self.chance(35) else None
            self.merge(env, env.inner(), [(a, kids), (b, other or [])])
            return [Node(f'if {test} {{', kids, other or None)]
        if k < 85 and 'Integer' in self.kind and (p := self.place('nu', env)):
            arms = [Node('0 => {', self.block(env.inner(), depth + 2, 2), pinned=True),
                    Node(self.pick(['1..=5 => {', '1, 2 => {', '1..=T.MAX => {']), self.block(env.inner(), depth + 2, 2), pinned=True),
                    Node('_ => {', self.block(env.inner(), depth + 2, 2), pinned=True)]
            return [Node(f'match {p} {{', arms)]
        if k < 94:
            name = self.fresh('nu')
            e = env.inner(loop=env.loop + 1)
            e.vars.append(Var(name, 'item'))
            where = self.place('ns', env)
            if 'Integer' not in self.kind and not where:
                return []
            if 'Integer' in self.kind and (not where or self.chance(50)):
                where = f'{self.pick(["0", "T(0)", "T.MAX - 2"])}..{self.pick("<=")}{self.pick(["T(3)", "T.MAX", "T(SMALL)"])}'
            return [Node(f'for {name} in {where} {{', self.block(e, depth + 1, 3) or [Node('t += 1')])]
        p = self.place('ns', env, 'mut')
        return [Node(f'{p}->push({self.sum(env)})')] if p else []

    def loop(self, env, depth, k=None):
        e = env.inner(loop=env.loop + 1)
        k = self.r.below(100) if k is None else k
        first, last, after, name = [], [], set(), None
        if k < 14:
            text = 'for {'
            first = self.fuel()
            last = [Node(f'if {self.test(e)[0]} {{', [Node(self.pick(['break', 'break', 'break']))])] if self.chance(80) else []
        elif k < 34:
            cond, yes, after = self.test(env)
            e.proofs |= yes
            text = f'for {cond} {{'
            first = self.fuel()
        elif k < 41:
            q = self.value('q', env)
            if q == 'null' or not any(w in q for w in ('pop()', 'remove(', 'mk_q', 'replace(', 'swapped', 'try_q', 'clone')):
                return []
            name = self.fresh('s')
            e.vars.append(Var(name, 'let'))
            text = f'for let {name} = {q} {{'
            first = self.fuel()
        elif k < 56:
            name = self.fresh('i')
            p = self.place(self.pick('lkco'), env)
            high = f'{p}.len()' if p and self.chance(60) else self.pick([*'123', self.reckoned(env)])
            low = self.reckoned(env) if self.chance(12) else '0'
            high, low = (f'({b})' if ' ' in b and not (b[0] == '(' and b[-1] == ')' and b.count('(') == 1) else b for b in (high, low))
            e.vars.append(Var(name, 'item'))
            text = f'for {name} in {"(" if (back := self.chance(12)) else ""}{low}..<{high}{").reversed()" if back else ""} {{'
        else:
            write = self.chance(45)
            m, arrow = ('mut ', '->') if write else ('', '.')
            how, on, item = self.pick([('{}', 'l', 's'), ('{}', 'l', 's'), ('{}', 'k', 'r'), ('{}', 'c', 'e'), ('{}', 'c', 'e'), ('{}', 'o', 'q'),
                                       ('{}', 'o', 'q'), ('{}', 'h', 's'), ('{}', 'ou', 'u'), ('{}' + arrow + 'texts()', 'g', 's'), ('{}' + arrow + 'all_cells()', 'g', 'e'),
                                       ('{}' + arrow + 'values()', 'm', 's'), ('{}' + arrow + 'values()', 'hm', 's'), ('{}.entries()', 'hm', 'he'),
                                       ('{}.items()', 'st', 's'), ('{}.reversed()', 'l', 's'), ('{}.reversed()', 'c', 'e'),
                                       ('made', '', 's'), ('joined({}, ', 'l', 's'), ('{}.chunks(2)', 'l', 'j'), ('lent', '', 's'), ('lent', '', 's'), ('bytes', '', '')]) \
                if self.kind != 'generic' else ('{}', 'xs', 'x')
            if how == 'made':
                text, write = f'made({self.num(env, 1)})', False
            elif how in ('lent', 'bytes'):
                text, write = self.lent_texts(env) if how == 'lent' else f'{self.lent(env)}{self.pick(["", "[..<1]"])}.bytes()', False
                e.held |= self.lies_in(text, env) if self.chance(60) else set()
            else:
                p = self.place(on, env, 'mut' if write and not how.startswith('joined') else 'read')
                if not p:
                    return []
                if how.startswith('joined'):
                    text, write = f'joined({p}, {self.read("s", env)})', False
                else:
                    text = m + how.format(p)
                    if write:
                        self.change(p, env)
                        e = env.inner(loop=env.loop + 1)
                e.held |= {root(p)}
            if item in ('j', 'he') or 'items()' in text:
                write = False
                text = text.removeprefix('mut ')
            counter, name = '', '_'
            if item:
                name = self.fresh(item)
                e.vars.append(Var(name, 'wview' if write else 'item', self.lies_in(text, env)))
                if self.chance(15) and 'reversed' not in text and 'chunks' not in text:
                    counter = self.fresh('i')
                    e.vars.append(Var(counter, 'item'))
                    counter += ', '
            text = f'for {counter}{name} in {text} {{'
        kids = first + self.block(e, depth + 1) + last
        self.merge(env, env.inner(), [(env.inner(), []), (e, kids)])
        env.proofs |= after
        return [Node(text, kids)]

    def fuel(self):
        return [Node('fuel = step(fuel)', pinned=True)]

    def late(self, env, depth, lent=False):
        """A `let` with its value given later, once on each way."""
        lent = lent or ' in ' in self.result and self.chance(40)  # what the function may give
        kind = self.result.split(' in ')[0] if lent else self.pick([*'sssrqez', *ADDRESSED])
        name = self.fresh(kind)
        own = not lent and self.chance(50)
        new = [self.chance(50)]

        def give(e):
            # One path gives a view, the next a value that owns nothing.
            new.append(not new[-1] if lent else self.chance(35))
            text = self.value(kind, e) if own else self.pick(LENT[kind]) if new[-1] and LENT[kind] else self.lying(e) if lent else self.static(e) if kind == 's' and self.chance(20) else self.place(kind, e)
            return Node(f'{name} = {text or self.made(kind, e)}')
        out = [Node(f'let {name}: {TYPES[kind]}')]
        made = self.branch(env, depth) if self.chance(60) else self.match(env, depth)
        for n in made:
            for kids in [n.kids, n.other] if n.text.startswith('if') else [a.kids for a in n.kids]:
                if kids is None:
                    n.other = kids = []
                if not (kids and kids[-1].kids is None and leaves(kids[-1].text)):
                    kids.insert(self.pick([0, len(kids)]), give(env))
        env.vars.append(Var(name, 'let' if own else 'view', frozenset(v.name for v in env.vars) if lent or not own and self.chance(50) else frozenset()))
        return out + made

    def locked(self, env, depth):
        locks = [v.name for v in env.vars if v.kind in 'ab' and v.name not in env.held]
        if not locks:
            return []
        name = self.pick(locks)
        write = self.chance(65)
        e = env.inner(lock=1)
        kind = 'g' if name[0] == 'a' else 'q'
        # inside, the mutex's name is its data
        e.vars = [v for v in e.vars if v.name != name]
        inside = Lock(name, 'wview' if write else 'view')
        inside.as_kind = kind
        e.vars.append(inside)
        e.held.add(name)
        kids = self.block(e, depth + 1)
        self.merge(env, env.inner(), [(e, kids)])
        env.vars.append(next(v for v in [Var(name, 'read')])) if name not in {v.name for v in env.vars} else None
        env.proofs = {p for p in env.proofs if root(p[1]) != name}
        return [Node(f'lock {"mut " if write else ""}{name} {{', kids or [Node('t += 1')])]

    def group(self, env, depth):
        first = []
        if self.chance(25):
            # Text of the program, or that or a place, that tasks of several passes read.
            name = self.fresh('s')
            if self.chance(60):
                text = self.static(env)
                first.append(Node(f'let {name}: String = {text}'))
            else:
                text = self.place('s', env) or 'WORD'
                arms = [[Node(f'{name} = {one}')] for one in (self.static(), text)]
                first += [Node(f'let {name}: String'), Node('if flag(n) {', *(arms if self.chance(50) else arms[::-1]))]
            env.vars.append(Var(name, 'view', self.lies_in(text, env)))
        e = env.inner(group=1)
        kids = []
        if first and self.chance(70):
            i = self.fresh('i')
            head = self.pick([f'for {i} in 0..<{self.pick("23")} {{', 'for _ in 0..<2 {', f'for {self.fresh("s")} in made({self.num(e, 2)} % 3 + 1) {{'])
            kids.append(Node(head, [Node(self.pick([f't += spawn rd_s({name})', f'spawn watch({name})', f't += spawn rd_s(cut({name}))']))]))
            e.held |= {name} | next(v.roots for v in env.vars if v.name == name)
        for _ in range(1 + self.r.below(4)):
            k = self.r.below(100)
            if k < 45:
                kids += self.spawn(e)
            elif k < 58:
                p = self.place('l', e, 'mut')
                if p and self.chance(50):
                    # A loop in a loop: a change of the list anywhere in the outer one meets the tasks of the pass before.
                    name, change = self.fresh('s'), lambda: [Node(self.pick([f'{p} = {self.made("l", e)}', f'{p}->clear()', f'{p}->push({self.made("s", e)})', f'redo(mut {p}[0])']))] * self.chance(25)
                    source, start = self.pick([(p, 'watch({})'), (p, 'watch({})'), (f'{p}.chunks(1)', 'watch_all({})')])
                    tasks = Node(f'for {name} in {source} {{', [Node('spawn ' + start.format(name))])
                    outer = self.pick(['for _ in 0..<2 {', f'for flag({self.num(e, 2)}) {{'])
                    kids.append(Node(outer, change() + [tasks] + change()))
                    e.held.add(root(p))
                elif p:
                    name = self.fresh('s')
                    e.held.add(root(p))
                    kids.append(Node(f'for {name} in mut {p} {{', [Node(f'spawn chg_s(mut {name})' if self.chance(20) else f'spawn redo(mut {name})')]))
            elif k < 72:
                name, inside = self.fresh('i'), e.inner(loop=1)
                inside.vars.append(Var(name, 'item'))
                body = self.spawn(inside, shared=70) + (self.statement(inside, 4) if self.chance(40) else [])
                e.held |= inside.held
                if body:
                    kids.append(Node(f'for {name} in 0..<{self.pick("23")} {{', body))
            elif k < 80:
                kids += self.stream(e, depth)
            elif k < 90 and (p := self.place('s', e, 'mut')):
                # Started in a block that ends before the group: the place stays borrowed after it.
                writes = self.chance(40)
                started = [Node(f'spawn redo(mut {p})' if writes else self.pick([f't += spawn rd_s({p})', f'spawn watch({p})']))]
                for _ in range(self.pick([1, 1, 2])):
                    started = WITHIN[self.pick([w for w in (ONCE if writes else WITHIN) if 'lock' not in w])](started)
                kids += started
                e.held.add(root(p))
                if self.chance(30):
                    kids.append(Node(self.pick([f'{p} = {self.made("s", e)}', f'redo(mut {p})', f't += rd_s({p})'])))
            else:
                kids += self.statement(e, 4)
        self.merge(env, env.inner(), [(e, kids)])
        return first + [Node('taskgroup (cpu) {', kids or [Node('t += spawn rd_u(n)')])]

    def stream(self, env, depth):
        """Tasks that send into a channel, and what receives from it."""
        p = self.place('ch', env, 'own')
        if not p:
            return []
        out = [Node(f'spawn feed({p}.sender.clone(), {self.num(env, 2)}, cpu)')] if self.chance(40) else []
        out.append(Node(f'spawn feed(own {p}.sender, {self.num(env, 2)}, cpu)'))
        if self.chance(70):
            name, e = self.fresh('s'), env.inner(loop=1)
            e.vars.append(Var(name, 'let'))
            out.append(Node(f'for let {name} = {p}.receiver.receive(cpu) {{', self.block(e, depth + 2, 2) or [Node(f't += rd_s({name})')]))
        else:
            out.append(Node(f't += spawn drain({p}.receiver, cpu)'))
        env.vars = [v for v in env.vars if v.name != p]
        return out

    def view_beside(self, env):
        """One part of a struct read through a view in the call that grows another part (or, seldom, the same one)."""
        kind = self.pick('gd')
        owner, out = self.place(kind, env, 'mut') if self.chance(50) else None, []
        if not owner:
            owner = self.fresh(kind)
            env.vars.append(Var(owner, 'var'))
            out.append(Node(f'var {owner}: {TYPES[kind]} = {self.made(kind, env)}'))
        self.change(owner, env)
        through = owner
        for _ in range(self.pick([0, 1, 1, 1, 1, 2])):
            name = self.fresh(kind)
            out.append(Node(f'let {name}: mut {TYPES[kind]} = mut {through}'))
            through = name
        parts = [('.a', 's'), ('.b', 's')] if kind == 'd' else [('.duo.a', 's'), ('.duo.b', 's'), ('.items', 'l'), ('.items[0]', 's'), ('.kids[0].name', 's'), ('.kids[1].name', 's')]
        near = lambda a, b: a.startswith(b) or b.startswith(a) or '[' in a and a[:5] == b[:5]
        (read, rk), (grown, gk) = self.pick(parts), self.pick(parts)
        while near(read, grown) and not self.chance(12):
            grown, gk = self.pick(parts)
        view = self.fresh(rk)
        base = self.pick([through, through, through, owner])
        out.append(Node(f'let {view}: {TYPES[rk]} = {base}{read}'))
        place = f'mut {through}{grown}'
        if self.chance(25):
            name = self.fresh(gk)
            out.append(Node(f'let {name}: mut {TYPES[gk]} = {place}'))
            place = f'mut {name}'
        first = self.chance(50)
        text = view if rk == 's' else f'{view}[0]' if self.chance(50) else None
        if text is None:
            call = f'join_{gk}_all({view}, {place})' if first else f'grow_{gk}_all({place}, {view})'
        else:
            call = (f'join_{gk}({text}, {place})' if first else f'grow_{gk}({place}, {text})')
        out.append(Node(call))
        if self.chance(35):
            out.append(Node(f't += {self.reader(rk, view)}'))
        return out + [Node(f't += {owner}.rd()')]

    def failing_view(self, env):
        """A view or an error in a name, and an anonymous function beside it: its body starts with a copy of every name around it."""
        kind, out = self.pick(['jv', 'jv', 'sv']), []
        lender = 'l' if kind == 'jv' else 's'
        source = self.place(lender, env)
        if not source:
            source = self.fresh(lender)
            env.vars.append(Var(source, 'var'))
            out.append(Node(f'var {source}: {TYPES[lender]} = {self.made(lender, env)}'))
        text = f'{"tried" if kind == "jv" else "tried_s"}({source}, {self.num(env, 2)})'
        name = self.fresh(kind)
        env.vars.append(Var(name, 'view', self.lies_in(text, env)))
        out.append(Node(f'let {name}: {TYPES[kind]} = {text}'))
        read = lambda: Node(f't += {self.reader(kind[0], name)}')
        k = self.r.below(100)
        if k < 40:
            out.append(Node(f'if {name}.error == null {{', [read()]))
        elif k < 80 and (way := self.leave(env)):
            out.append(Node(f'if {name}.error != null {{', way))
            env.proofs.add(('ok', name))
            out += [read()] * self.chance(50)
        return out + [Node(f't += {self.callback(env)}')]

    def pointer_write(self, env):
        """A write through a raw pointer whose value reads a temporary."""
        name = self.fresh('n')
        env.vars.append(Var(name, 'var'))
        made = f'mk_s({self.num(env, 2)})'
        held = self.place('s', env)
        value = self.pick([f'{made}.trim().len()', f'passed({made}).trim().len()', f'mk_l(n)[0].trim().len()', f'"${{{made}.trim()}}!".trim().len()',
                           *([f'{made}.trim().len() + {held}.len()'] if held else [])])
        return [Node(f'var {name}: u64 = 0'), Node(f'ptr::write(ptr::of(mut {name}), u64({value}))'), Node(f't += {name}')]

    def view_paths(self, env, depth):
        """A view with another source on each path, taken through names of its owner, and a change of a place beside it or before its use.
        `late` chooses its places among all there are, and the model then forgets the view when its owner changes: by chance alone the two
        met in one of some 100,000 functions."""
        kind = self.pick('gd')
        owner, out = self.place(kind, env, 'mut') if self.chance(50) else None, []
        if not owner:
            owner = self.fresh(kind)
            env.vars.append(Var(owner, 'var'))
            out.append(Node(f'var {owner}: {TYPES[kind]} = {self.made(kind, env)}'))
        self.change(owner, env)
        parts = ['.a', '.b'] if kind == 'd' else ['.duo.a', '.duo.b', '.items[0]', '.kids[0].name']
        bases = [owner]
        for _ in range(self.pick([0, 1, 1, 1, 2])):
            name, write = self.fresh(kind), self.chance(80)
            write = write and (len(bases) == 1 or bases[-1][0] == kind)
            mark = 'mut ' * write
            out.append(Node(f'let {name}: {mark}{TYPES[kind]} = {mark}{bases[-1]}'))
            bases.append(name)
            if not write:
                break
            if self.chance(70):  # a writable name that is never written through becomes a plain one
                out.append(Node(f't += {name}->chg()'))
        view = self.fresh(self.pick('ssd'))
        use = view if view[0] == 's' else f'{view}.a'

        def give(e):
            place = self.static() if self.chance(12) else self.pick(bases[-2:] + bases[-1:] * 3) + self.pick(parts)
            return Node(f'{view} = ' + (place if view[0] == 's' else f'Duo{{ a: {place}, b: {self.pick(['"b"', place])} }}'))
        out.append(Node(f'let {view}: {type_of(view)}'))
        k = self.r.below(100)
        extra = lambda: self.block(env.inner(), 5, 1) if self.chance(15) else []
        if k < 55:
            test = self.pick(['flag(n)', 'n > 2', 'flag(2)'])
            other = [give(env)] if self.chance(80) else [Node('if n > 1 {', [give(env)], [give(env)])]
            out.append(Node(f'if {test} {{', extra() + [give(env)], other))
        elif k < 85:
            out.append(Node(f'match {self.made("e", env)} {{', [Node('Cell.Full => {', [give(env)], pinned=True), Node('Cell.Pair, Cell.Empty => {', [give(env)], pinned=True)]))
        else:
            out.append(Node('if n > 4 {', self.leave(env) or [Node('panic("much")')], [give(env)]))
            if not leaves(out[-1].kids[-1].text):
                out[-1].kids.append(give(env))
        by = self.pick(bases[:1] * 2 + bases)
        place = by + self.pick(parts)
        out += self.pick([lambda: [Node(f'grow_s(mut {place}, {use})')], lambda: [Node(f'join_s({use}, mut {place})')], lambda: [Node(f'{place}->append({use})')],
                          lambda: [Node(f'redo(mut {place})')], lambda: [Node(f'{place} = {self.value("s", env)}')], lambda: [Node(f'{place}->append("z")')],
                          lambda: [Node(f't += take(own {owner}{parts[0]})')], lambda: [Node(f't += {by}->chg()')]])()
        if self.chance(60):
            out.append(Node(f't += rd_s({use})'))
        if self.chance(25):
            out = [Node(f'for _ in 0..<{self.pick("23")} {{', out)]
        return out

    def view_write(self, env):
        """Writes through a view in the pass of an iterator, its owner read before, beside and after them."""
        g = self.place('g', env, 'mut') if self.chance(50) else None
        out = []
        if not g:
            g = self.fresh('g')
            env.vars.append(Var(g, 'var'))
            out.append(Node(f'var {g}: Nest = mk_g({self.num(env, 2)})'))
        self.change(g, env)
        parts = [('.count', 'n'), ('.count', 'n'), ('.at', 'u'), ('.items', 'l'), ('.cells', 'c'), ('.kids', 'k'), ('.duo.a', 's'), ('.duo.b', 's'), ('.cell', 'e'), ('.deep', 'f')]
        path, kind = self.pick(parts)
        beside = [p for p in parts if p[0] != path]
        look = lambda: Node(f't += {self.reader(k, g + p)}' if (k := (one := self.pick(beside))[1]) != 'n' and (p := one[0]) else f't += {g}{one[0]}')
        view, item = self.fresh(kind if kind != 'n' else 'i'), self.fresh('s')
        view = view if kind != 'n' else 'c' + view[1:]
        writes = {'n': [f'{view}.* += rd_s({item}) % 7', f'{view}.* = {view} % 50 + 3'], 'u': [f'{view}.* = rd_s({item}) % 9', f'{view}.* = null'],
                  'l': [f'{view}->push({item}.clone())', f'{view}[0] = {item}.clone()'], 's': [f'{view}->append("z")', f'{view}.* = {item}.clone()']}
        write = lambda: Node(self.pick(writes.get(kind, []) + [f't += {self.writer(kind, view)}' if kind != 'n' else f't += chg_n(mut {view})']))
        after = Node(f't += {self.reader(kind, g + path) if kind != "n" else g + path}')
        whole = Node(f't += {g}.rd()')
        source = self.pick([f'made({self.num(env, 2)} % 4 + 1)', f'{g}.map.values()', f'joined([look("a"), "b"], "c")'])
        k = self.r.below(100)
        if k < 25:
            # The view is the item of a loop outside the iterator's.
            outer, inner = self.fresh('s'), self.fresh('s')
            path, head = self.pick([('.items', f'mut {g}.items'), ('.map', f'mut {g}.map->values()')])
            beside = [p for p in parts if p[0] != path]
            source = self.pick([f'made({self.num(env, 2)} % 4 + 1)'] + [f'{g}.map.values()'] * (path != '.map'))
            pass_ = [Node(f'{outer}->append("z")') if self.chance(50) else Node(f'{outer}.* = {inner}.clone()'), Node(f't += rd_s({inner})')]
            body = [Node(f't += rd_s({outer})')] * self.r.below(2) + [Node(f'for {inner} in {source} {{', [look()] * self.r.below(2) + pass_ + [look()])]
            return out + [whole.copy()] * self.r.below(2) + [Node(f'for {outer} in {head} {{', body + [Node(f't += rd_s({outer})')]), whole.copy()]
        read = Node(f't += {self.reader(kind, view) if kind != "n" else view}')
        body = [look() for _ in range(self.r.below(2))] + [write()] + [read.copy() for _ in range(self.r.below(2))] + [look() for _ in range(self.r.below(2))]
        body.insert(self.r.below(len(body) + 1), Node(f't += rd_s({item})'))
        if self.chance(25):
            body = [Node(f'for _ in made({self.num(env, 2)} % 3 + 1) {{', body)]
        first = [self.pick([after, whole]).copy()] if self.chance(65) else []
        word = 'mut ' + TYPES[kind]
        return out + first + [Node(f'let {view}: {word} = mut {g}{path}'), Node(f'for {item} in {source} {{', body), after.copy()] + ([whole.copy()] if self.chance(60) else [])

    def extra(self, env, depth, what):
        k = self.r.below(100)
        if what == 'hold':
            e = env.inner()
            own = self.taken('gd', env, 'own') if self.chance(50) else None
            kids = self.block(e, depth + 1)
            self.merge(env, env.inner(), [(e, kids)])
            return [Node(f'hold {"own " + own if own else f"mk_gd({self.num(env, 2)})"} {{', kids or [Node('t += 1')])]
        kind = {'handle-map': 'hm', 'set': 'st', 'channel': 'ch', 'fn-value': 'fv'}[what]
        if not any(v.kind == kind for v in env.vars):
            if what == 'channel' and not self.cpu:
                return []
            name = self.fresh(kind)
            env.vars.append(Var(name, 'let' if kind in ('ch', 'fv') else 'var'))
            value = 'std::Channel<String>.new(8)' if kind == 'ch' else self.pick(['rd_s', 'rd_two', f'mk_fv({self.num(env, 2)})']) if kind == 'fv' else f'mk_{kind}({self.num(env, 2)})'
            return [Node(f'{"let" if kind in ("ch", "fv") else "var"} {name}: {TYPES[kind]} = {value}')]
        if kind == 'hm':
            if k < 35:
                h = self.handle(env)
                name = self.fresh('hd')
                env.vars.append(Var(name, 'let'))
                return [Node(f'let {name}: {TYPES["hd"]} = handle({h[0]}, {self.pick("01")})')] if h else []
            if not (h := self.handle(env, 'mut')):
                return []
            if k < 50:
                return [Node(f'{h[0]}->add({self.beside(h[0], env, lambda: self.value("s", env))})')]
            if k < 65:
                return [Node(f'mut_s(mut {h[0]}->at({h[1]}), {self.beside(h[0], env, lambda: self.read("s", env))})')]
            if k < 85:
                return [Node(f't += {self.pick(["take", "rd_s"])}({h[0]}->remove({h[1]}))')]
            name = self.fresh('he')
            return [Node(f'{h[0]}->keep_where(fn({name}: std::HandleEntry<String>) bool {{ return rd_s({name}.value) > {self.num(env.inner(loop=1), 1)} }})')]
        if kind == 'st':
            if k < 30 and (p := self.place('st', env)):
                return [Node(f'if {p}.contains({self.read("s", env)}) {{', self.block(env.inner(), depth + 1, 2) or [Node('t += 1')])]
            if not (p := self.taken('st', env, 'mut')):
                return []
            if k < 60:
                return [Node(f'{p}->add({self.beside(p, env, lambda: self.value("s", env))})')]
            if k < 80:
                return [Node(f't += rd_q({p}->remove({self.beside(p, env, lambda: self.read("s", env))}))')]
            name = self.fresh('s')
            return [Node(f'{p}->keep_where(fn({name}: String) bool {{ return rd_s({name}) > {self.num(env.inner(loop=1), 1)} }})')]
        if kind == 'fv':
            p = self.place('fv', env)
            if k < 40 and p:
                name = self.fresh('fv')
                env.vars.append(Var(name, 'let'))
                return [Node(f'let {name}: {TYPES["fv"]} = {self.pick(["keep_fn({})", "{}"]).format(p)}')]
            q = self.read('s', env)
            return [Node(f't += {p}({q})')] if p and not q.startswith(('own ', 'mem')) else []
        if not self.cpu or not (p := self.place('ch', env)):
            return []
        if k < 50:
            return [Node(f'if {p}.sender.send({self.value("s", env)}, cpu).error != null {{', self.leave(env) or [Node('t += 1')])]
        if k < 70:
            return [Node(f'(own {p}.sender).close()')]
        return [Node(f't += drain({p}.receiver, cpu)')]

    def spawn(self, env, shared=25):
        k = self.r.below(100)
        if self.chance(shared) and (locks := [v.name for v in env.vars if v.kind in 'ab' and not isinstance(v, Lock)]):
            name = self.pick(locks)
            if name[0] == 'a':
                return [Node(f'spawn work({name}, {self.num(env, 2)})')]
            p = self.taken('s', env, 'own') if self.chance(30) else None
            return [Node(f'spawn work_b({name}, {"own " + p if p else self.made("s", env)})')]
        if k < 40:
            kind = self.pick('sqzelkrg')
            p = self.place(kind, env)
            if p:
                env.held |= {root(p)}
                sink = self.place('n', env, 'mut') if self.chance(30) else 't'
                if kind == 's' and self.chance(50):
                    return [Node(f'spawn watch({p})')]
                return [Node(f'{sink or "t"} += spawn {self.reader(kind, p)}')]
        elif k < 60:
            kind = self.pick('sqelr')
            p = self.taken(kind, env, 'mut')
            if p:
                env.held |= {root(p)}
                return [Node(f'spawn {self.writer(kind, p)}')]
        elif k < 80:
            kind = self.pick('sqzlye')
            p = self.taken(kind, env, 'mut')
            if p:
                env.held |= {root(p)}
                return [Node(f'{p} = spawn mk_{kind}({self.num(env, 2)})')]
        elif k < 90:
            p = self.taken('s', env, 'own')
            if p:
                return [Node(f'spawn take(own {p})')]
        elif self.fails:
            p = self.taken('s', env, 'mut')
            if p:
                env.held |= {root(p)}
                return [Node(f'{p} = try spawn try_s({self.num(env, 2)})')]
        return []

    # Functions

    def function(self):
        k = self.r.below(100)
        self.kind = 'fn' if k < 64 else 'method' if k < 73 else 'iterator' if k < 82 else 'generic' if k < 92 else self.pick(NUMBERS)
        asked = [w for w in self.only if w in ('number', 'iterator', 'method', 'generic')]
        if asked and self.chance(60):
            self.kind = self.pick(NUMBERS) if (w := self.pick(asked)) == 'number' else w
        self.n = 0
        self.cpu = self.kind == 'fn' and self.chance(75 if {'taskgroup', 'channel'} & set(self.only) else 32)
        env = Env()
        params = []
        for _ in range(1 + self.r.below(4)):
            kind = self.pick([*'ssqqquzzyyeeerdfggwllkcomhajb', 'tr', 'pk', 'ou', 'us', 'hm', 'st', 'fv', 'gd', *ADDRESSED] if self.kind != 'generic' else 'xxxspqe')
            mode = 'read' if kind in 'abj' else self.pick(['read', 'own']) if kind in ('fv', 'gd') else self.pick(['read', 'mut', 'mut', 'own'])
            params.append((self.fresh(kind), mode))
        if self.kind == 'method':
            params[0] = (self.fresh(self.pick('rdfeegg')), params[0][1])
            if params[0][1] == 'own':
                params[0] = (params[0][0], 'mut')
        if self.kind == 'iterator':
            params = [(p, 'read') for p, _ in params if letter(p) != 'gd'] or [(self.fresh('l'), 'read')]
        if self.kind in NUMBERS:
            params = params[:1] + [(self.fresh('nu'), self.pick(['read', 'mut', 'own'])), (self.fresh(self.pick(['nu', 'no', 'ns'])), self.pick(['read', 'mut']))]
        if self.kind == 'fn' and self.chance(70 if 'lock' in self.only else 45 if self.cpu else 10):
            params.append((self.fresh(self.pick('ab')), 'read'))
        if self.cpu and self.chance(35):
            params.append((self.fresh('ch'), 'own'))
        if self.kind == 'generic':
            params += [('x0', 'read'), (self.fresh('xs'), 'mut')]
        env.vars += [Var(p, m) for p, m in params]
        k = self.r.below(100)
        lend = [f'{kind} in {p}' for p, m in params if m != 'own' and letter(p) not in 'abj' for kind in LENT if lends(p, kind)] if self.kind != 'generic' else [f's in {p}' for p, m in params if m != 'own' and letter(p) == 's']
        if self.chance(60):
            lend = [x for x in lend for _ in range(3 if x.startswith(('sg', 'ot')) else 1) if x.split(' ')[0] in ADDRESSED] or lend
        if 'lent' in self.only and lend and self.kind not in NUMBERS and self.chance(80):
            self.result = self.pick(lend)
        elif self.kind == 'iterator':
            self.result = self.pick(lend) if lend and self.chance(50) else 's'
        elif k < 45:
            self.result = 'n'
        elif k < 65 and lend:
            self.result = self.pick(lend)
        elif k < 92:
            self.result = self.pick('ssqqzyerl') if self.kind != 'generic' else self.pick('xps')
        else:
            self.result = ''
        if self.kind in NUMBERS:
            self.result = self.pick(['nu', 'nu', 'nu', 'no', 'n'])
        self.fails = self.kind != 'iterator' and self.chance(30)
        if self.fails:
            self.result += '!'
        body = [Node('var t: u64 = 0', pinned=True), Node('var fuel: u64 = 0', pinned=True)]
        env.vars.append(Var('t0', 'none'))
        env.vars.pop()
        for _ in range(self.r.below(4)):
            kind = self.pick([*'sqqquuzyyeeefglkcomhvvv', 'tr', 'tr', 'pk', 'ou', 'us', 'us']) if self.kind != 'generic' else self.pick('sqpp')
            name = self.fresh(kind)
            text = 'x0.clone()' if kind == 'p' else f'try_s({self.pick(["n", "n + 1"])})' if kind == 'v' else f'mk_{kind}({self.pick(["n", "n + 1", "2"])})'
            body.append(Node(f'var {name}: {type_of(name)} = {text}'))
            env.vars.append(Var(name, 'var'))
        for _ in range(2 + self.r.below(7)):
            body += self.statement(env, 1)
        given = None
        if ' in ' in self.result and self.chance(90 if 'lent' in self.only else 45):
            body += self.late(env, 2, True)
            given = env.vars[-1].name
        if self.kind == 'iterator':
            body.append(Node(f'yield {given or self.item(env)}'))
        elif self.result:
            end = Node('return') if self.result == '!' else Node(f'return {given}') if given else self.back(env)
            end.pinned = True
            body.append(end)
        f = Func(params, self.result, body, self.kind, self.cpu)
        return shared(f, self.r) if self.lock_paths and self.chance(45) else f


def shared(func, r):
    """`func` with a mutex it takes in a field or an item of a struct, if it has one: nothing else about it changes."""
    f = func.copy()
    own = next((p for p, _ in f.params if letter(p) in 'ab'), None)
    if not own:
        return f
    return moved_lock(f, own, r.pick(['.state', '.state', '.more[0]']) if own[0] == 'a' else '.spare', r.below(3) == 0)


def moved_lock(func, own, path, method=False):
    f, name = func.copy(), 'sh' + own[1:]
    place = name + path
    for kids, _ in blocks(f):
        for n in kids:
            n.text = re.sub(rf'\b{own}\b', place, n.text)
    f.params = [(name, m) if p == own else (p, m) for p, m in f.params]
    if f.kind == 'fn' and method:
        f.kind = 'method'
        f.params.sort(key=lambda p: p[0] != name)
    return f


class Lock(Var):
    """A mutex's name inside its `lock` block: the data."""

    @property
    def kind(self):
        return self.as_kind


def leaves(text):
    return text.startswith(('return', 'break', 'continue', 'panic('))


# What keeps a function mostly valid

NAME = r'\b(?!(?:u8|u16|u32|u64|i8|i16|i32|i64|f32|f64)\b)[a-z]{1,2}\d+\b'


def ends(kids):
    """No way leads past these statements."""
    return any(stops(n) for n in kids)


def breaks(kids):
    """A `break` in it leaves the loop around it."""
    for n in kids:
        if n.kids is None:
            if n.text == 'break':
                return True
        elif not n.text.startswith('for ') and (breaks(n.kids) or n.other and breaks(n.other)):
            return True
    return False


def stops(node):
    if node.kids is None:
        return leaves(node.text)
    if node.text.startswith('if '):
        return bool(node.other) and ends(node.kids) and ends(node.other)
    if node.text.startswith('match '):
        return all(ends(a.kids) for a in node.kids)
    if node.text.startswith('for '):
        return node.text == 'for {' and not breaks(node.kids)
    return ends(node.kids)


def tidy(func):
    """Without statements that name what isn't declared there, and without code nothing reaches."""

    def walk(kids, known):
        known, out = set(known), []
        for n in kids:
            given = re.match(rf'(?:let|var) (?:own )?({NAME})', n.text)
            loop = re.match(rf'for (?:let |mut )?(?:({NAME}), )?({NAME})\b(?= in | = )', n.text)
            own = set(re.findall(rf'({NAME}): ', n.text)) if 'fn(' in n.text else set()
            new = {x for x in (given and given.groups() or ()) + (loop and loop.groups() or ()) if x}
            own |= new
            value = (re.split(r' = | in ', n.text, maxsplit=1) + [''])[1]  # a late `let` has none
            if set(re.findall(NAME, n.text)) - known - own or new & (known | set(re.findall(NAME, value))):
                if n.kids is not None and not n.text.startswith('match '):
                    out += walk(n.kids, known)
                elif n.pinned:
                    out.append(n)
                continue
            if n.text.startswith('match '):
                for arm in n.kids:
                    arm.kids = walk(arm.kids, known)
            elif n.kids is not None:
                n.kids = walk(n.kids, known | own) or [Node('t += 1')]
                if n.other is not None:
                    n.other = walk(n.other, known) or None
                if n.text == 'for {' and not breaks(n.kids):
                    n.kids.insert(1 if n.kids[0].pinned else 0, Node('if t > 3 {', [Node('break')]))
            if given:
                known.add(given[1])
            out.append(n)
        for i, n in enumerate(out[:-1]):
            if stops(n):
                rest = out[i + 1:]
                if rest[-1].pinned:
                    out[i] = Node('if n > 3 {', [n])
                else:
                    return out[:i + 1]
        return out
    func.body = walk(func.body, {p for p, _ in func.params})
    text = '\n'.join(l for n in func.body for l, _ in lines_of(n))
    if re.search(r'\bfuel\b', text) and 'var fuel' not in text:
        func.body.insert(0, Node('var fuel: u64 = 0', pinned=True))
    return func


# Changes of a valid program

def own_name(name):
    """Whether a program written by hand (known_answers.py) has a type of its own for it, such as `cs5`, a sender: its first letter says
    nothing. `tx4` is an optional."""
    return name[1].isalpha() and name[:2] not in TYPES


def read_of(name):
    """A statement that reads it, or None."""
    kind = letter(name)
    if own_name(name):
        return Node(f't += rd_p({name})') if name.startswith('tx') else None
    if kind in ('n', 'i'):
        return Node(f't += u64({name})')
    if kind in ('a', 'b'):
        return Node(f'lock {name} {{', [Node(f't += {name}.rd()' if kind == 'a' else f't += rd_q({name})')])
    if kind in ('p', 'no', 'er'):
        return Node(f't += rd_p({name})')
    if kind == 'nu':
        return Node(f'if {name} == {name} + {name} {{', [Node('t += 1')])
    if kind in ('v', 'jv', 'sv'):
        return Node(f't += rd_p({name}.error)')
    if kind in ('xs', 'ns'):
        return Node(f't += u64({name}.len())')
    if kind == 'sp':
        return Node(f't += {name}.n')
    if kind in ('fa', 'hd', 'gd', 'ch', 'sh'):
        return None
    return Node('t += ' + Gen.reader(None, kind, name))


def write_of(name):
    kind = letter(name)
    if own_name(name) or kind in ('p', 'x', 'xs', 'v', 'j', 'i', 'a', 'b', 'nu', 'no', 'ns', 'sp', 'fa', 'er', 'hd', 'he', 'gd', 'ch', 'fv', 'tr', 'sh'):
        return Node(f'{name}->clear()') if kind in ('xs', 'ns') else Node(f'{name}->chg()') if kind == 'tr' else None
    return Node('t += ' + Gen.writer(None, kind, name))


def used(func, r):
    """`func` with every name in it read and every `var` and `mut` changed: a checker may stop at an unused name, and what stands
    behind it is then not judged. The added statement stands after the others of the block, so it ends no borrow early."""
    f = func.copy()
    said = lambda kids: '\n'.join(l for l, _ in sum((lines_of(n) for n in kids), []))
    reads = lambda name, text: re.search(rf'\b{name}\b(?! = )', text)
    writes = lambda name, text: re.search(rf'\bmut {name}\b|\b{name}\b(?:[.\[][^\s(]*)?(?:->| [-+*/%|&^]?= )', text)

    grouped = set()

    def group_of(kids, inside):
        for n in kids:
            now = inside or n.text.startswith('taskgroup')
            for some in (n.kids, n.other):
                if some is not None:
                    if now:
                        grouped.add(id(some))
                    group_of(some, now)
    group_of(f.body, False)

    def apart(new, kids):
        """In a `taskgroup`, without `t`: a task's result may be on its way into it."""
        if id(kids) in grouped:
            for n in [new, *(new.kids or [])]:
                if n.text.startswith('t += ') and n is not new:
                    n.text = 'panic("much")'
                elif n.text.startswith('t += '):
                    n.text, n.kids = f'if {n.text[5:]} > 90 {{', [Node('panic("much")')]

    def add(kids, at, new):
        """After `at`, near the end of the block; at once if the end uses names itself."""
        if new is None:
            return
        last = len(kids)
        apart(new, kids)
        if kids and (leaves(kids[-1].text) or kids[-1].text.startswith('yield ')) and kids[-1].kids is None:
            last -= 1
            if re.search(NAME, kids[-1].text) and new.text.startswith('t += ') and ('mut ' in new.text or '->' in new.text):
                last = at
        kids.insert(max(at, last), new)

    def meet(name, kids, at, writable):
        """`name` is there from kids[at] on."""
        text = said(kids[at:])
        write = write_of(name) if writable and not writes(name, text) else None
        if write and re.search(rf'\bown {name}\b', text):
            add(kids, at, None)
            apart(write, kids)
            kids.insert(at, write)  # it may be gone later
            write = None
        if not reads(name, text):
            # A late `let` has its value only from where it is given it.
            given = [(k, i) for k in ([kids] + [k for k, _ in blocks(Func([], '', kids[at:])) if k is not kids]) for i, n in enumerate(k) if n.kids is None and n.text.startswith(f'{name} = ')]
            where, spot = given[0] if given else (kids, at - 1)
            add(where, spot + 1, read_of(name))
        add(kids, at, write)

    def walk(kids):
        for n in reversed(kids[:]):  # a later name first: it may lie in an earlier one
            for arm in n.kids if n.text.startswith('match ') else [n]:
                if arm.kids is None:
                    continue
                walk(arm.kids)
                if arm is not n or n.text.startswith('for '):
                    head = arm.text if arm is not n else n.text.split(' in ')[0].split(' = ')[0]
                    for name in dict.fromkeys(re.findall(NAME, head)) if arm is not n or ' in ' in n.text or n.text.startswith('for let ') else ():
                        meet(name, arm.kids, 0, False)
            if n.other is not None:
                walk(n.other)
            given = re.match(rf'(let|var) (?:own )?({NAME})(: mut )?', n.text)
            if given:
                at = next(i for i, k in enumerate(kids) if k is n) + 1
                if ' = ' not in n.text and letter(given[2]) in MADE and not re.search(rf'\b{given[2]} = ', said(kids[at:])):
                    n.text += f' = mk_{letter(given[2])}(n)'
                meet(given[2], kids, at, given[1] == 'var' or bool(given[3]))
                if not writes(given[2], said(kids)):
                    n.text = n.text.replace('var ', 'let ', 1).replace(': mut ', ': ', 1).replace('= mut ', '= ', 1)
    walk(f.body)
    params = []
    start = next((i for i, n in enumerate(f.body) if not n.pinned), len(f.body))
    for i, (name, mode) in enumerate(f.params):
        text = said(f.body)
        if not re.search(rf'\b{name}\b', text) and read_of(name) is None and not (f.kind == 'method' and i == 0) and name not in f.result:
            continue
        if mode == 'own' and letter(name) in ('n', 'u', 'i', 'nu', 'no', 'fv') and not re.search(rf'\bown {name}\b', text) and not writes(name, text):
            mode = 'read'
        if mode == 'own' and not re.search(rf'\bown {name}\b|= {name}$|\breturn {name}$', text, re.M) and not (f.kind == 'method' and i == 0):
            add(f.body, start, Node(f't += take(own {name})'))
        meet(name, f.body, start, mode == 'mut')
        if mode == 'mut' and not writes(name, said(f.body)) and not (f.kind == 'method' and i == 0):
            mode = 'read'
        params.append((name, mode))
    f.params = params
    text = said(f.body)
    if not re.search(r'\bn\b', text):
        add(f.body, start, Node('t += n'))
    f.cpu = bool(re.search(r'\bcpu\b', text))
    if not re.search(r'\bfuel\b', text.replace('var fuel', '')):
        f.body = [n for n in f.body if n.text != 'var fuel: u64 = 0']
    elif 'var fuel' not in text:
        f.body.insert(0, Node('var fuel: u64 = 0', pinned=True))
    text = said(f.body)
    for name in ('t', 'fuel'):
        if re.search(rf'(?m)^ *(var|let) {name}\b', text) and not re.search(rf'(?<!")\b{name}\b(?!")(?! \+?= |: )', text):
            add(f.body, start, Node(f'if {name} > 90 {{', [Node('panic("much")')]))
    return f


def lines_of(node):
    out = []
    node.lines(1, out)
    return out


def blocks(func):
    """Every list of statements in it, with the loop depth."""
    out, todo = [], [(func.body, 0)]
    while todo:
        kids, loop = todo.pop()
        out.append((kids, loop))
        for n in kids:
            inside = loop + n.text.startswith('for ')
            if n.kids is not None:
                todo.append((n.kids, inside)) if not n.text.startswith('match') else todo.extend((a.kids, inside) for a in n.kids)
            if n.other is not None:
                todo.append((n.other, inside))
    return out


def names_in(func):
    text = '\n'.join(l for l, _ in func.lines('f'))
    return sorted(set(n for n in re.findall(NAME, text) if len(n.rstrip('0123456789')) == 1 or n[:2] in TYPES))


CHANGES = ('swap', 'move', 'copy', 'wrap', 'exit', 'drop', 'word', 'rename', 'end', 'cross', 'unwrap', 'fresh', 'test')


def change(func, other, r, only=()):
    """One step away from `func`; `other` gives the statement for a cross."""
    f = func.copy()
    how = r.pick(CHANGES)
    places = [(k, l) for k, l in blocks(f)]
    kids, loop = r.pick(places)
    free = [i for i, n in enumerate(kids) if not n.pinned]
    end = len(kids) - (1 if kids and kids[-1].pinned and kids is f.body else 0)
    start = 2 if kids is f.body else 0
    at = start + r.below(max(1, end - start + 1)) if end >= start else end
    names = names_in(f)
    of = lambda letters: [n for n in names if letter(n) in letters]
    if how in ('swap', 'move', 'copy', 'wrap', 'drop', 'unwrap') and not free:
        how = 'end'
    if how == 'swap':
        i = r.pick(free)
        j = i + 1 if i + 1 < end else i - 1
        if start <= j < len(kids):
            kids[i], kids[j] = kids[j], kids[i]
    elif how in ('move', 'copy'):
        node = kids.pop(r.pick(free)) if how == 'move' else kids[r.pick(free)].copy()
        mine = {id(k) for k, _ in blocks(Func([], '', [node]))}
        to, _ = r.pick([p for p in blocks(f) if id(p[0]) not in mine])
        low, high = (2, len(to) - 1) if to is f.body else (0, len(to))
        to.insert(low + r.below(max(1, high - low + 1)), node)
    elif how == 'drop':
        del kids[r.pick(free)]
    elif how == 'unwrap':
        i = r.pick(free)
        if kids[i].kids is not None and not kids[i].text.startswith('match'):
            kids[i:i + 1] = kids[i].kids
        else:
            del kids[i]
    elif how == 'wrap':
        i = r.pick(free)
        j = min(end, i + 1 + r.below(3))
        run = [n for n in kids[i:j]]
        opts = of('quzyp')
        heads = ['if flag(n) {', 'if n > 2 {', 'for i99 in 0..<2 {', 'for i98 in 0..<1 {', 'for {']
        if opts:
            o = r.pick(opts)
            heads += [f'if {o} == null {{', f'if {o} != null {{', f'for {o} != null {{', f'for {o} == null {{']
        head = r.pick(heads)
        if head == 'for {' or head.startswith('for ') and 'null' in head:
            run = [Node('fuel = step(fuel)', pinned=True)] + run
            if head == 'for {':
                run.append(Node('break'))
        kids[i:j] = [Node(head, run)]
    elif how == 'exit':
        kids.insert(at, Node(r.pick(['break', 'continue'] * bool(loop) + ['return ' + t for t in ('t', 'null')][:1 if f.result.startswith('n') else 0] + ['panic("x")'])))
        if r.below(2):
            node = kids[at]
            kids[at] = Node(r.pick(['if flag(n) {', 'if n > 3 {'] + [f'if {o} == null {{' for o in of('quzyp')]), [node])
    elif how == 'end':
        lines = []
        for n in of('quzy'):
            lines += [f'{n} = null', f't += chg_{n[0]}(mut {n})', f'mem::swap(mut {n}, mut {r.pick(of(n[0]))})', f'{n} = mk_{n[0]}(n)']
        for n in of(['tr']):
            lines += [f'{n} = Tree.Leaf', f't += {n}->chg()', f't += take(own {n})', f'{n} = mk_tr(n)']
        for n in of(['pk']):
            lines += [f't += chg_pk(1, mut {n})', f'{n}.spare = null', f't += rd_pk(1, {n})']
        for n in of(ADDRESSED):
            lines += ['t += ' + Gen.writer(None, letter(n), n), f'{n} = mk_{letter(n)}(n)', f'{n} = {r.pick(LENT[letter(n)])}'] if LENT[letter(n)] else []
        for n in of('e'):
            lines += [f'{n} = Cell.Empty', f't += {n}->end()', f'{n} = mk_e(n)']
        for n in of('sl'):
            lines += [f't += chg_{n[0]}(mut {n})', f't += take(own {n})', f'{n} = mk_{n[0]}(n)', f't += rd_{n[0]}({n})']
        for n in of('gfrd'):
            lines += [f't += {n}->chg()', f't += take(own {n})', f'{n} = mk_{n[0]}(n)', f't += {n}.rd()']
        for n in of('g'):
            lines += [f'{n}.at = null', f'{n}.deep.text = null', f'{n}.cell = Cell.Empty', f't += {n}.duo.a.len()'][:3]
        if lines:
            kids.insert(at, Node(r.pick(lines)))
    elif how == 'cross':
        given, _ = r.pick(blocks(other))
        given = [n for n in given if not n.pinned]
        if given:
            kids.insert(at, r.pick(given).copy())
    elif how == 'fresh':
        g = Gen(r, only=only)
        g.n = 50
        g.fails, g.kind, g.result, g.cpu = f.fails, f.kind, f.result, f.cpu
        modes = dict(f.params)
        e = Env([Var(n, {'read': 'read', 'mut': 'mut', 'own': 'own'}[modes[n]] if n in modes else 'var') for n in names if letter(n) != 'i'], loop=int(loop > 0))
        kids[at:at] = g.statement(e, 3)
    else:
        nodes = [n for k, _ in blocks(f) for n in k if not n.pinned]
        if nodes:
            n = r.pick(nodes)
            text = n.text
            if how == 'word':
                spots = [m for m in re.finditer(r'\bown |\bmut |\.clone\(\)|\.trim\(\)|\.\*', text)]
                if spots:
                    m = r.pick(spots)
                    n.text = text[:m.start()] + text[m.end():]
                else:
                    # Not where it is declared, and a mark only where one can stand: a syntax error hides the rest.
                    spots = [m for m in re.finditer(NAME + r'(?!: | in |, \w+ in )', text)]
                    if spots:
                        m = r.pick(spots)
                        if r.below(2) and re.search(r'(?:\(|, |\[| = | in |^match )$', text[:m.start()]):
                            n.text = text[:m.start()] + r.pick(['own ', 'mut ']) + text[m.start():]
                        elif letter(m[0]) != 'p' and not text[m.end():].startswith(' = ') and (not text[m.end():].startswith('->') and not text[:m.start()].endswith('mut ') or r.below(5) == 0):
                            n.text = text[:m.end()] + '.clone()' + text[m.end():]
            elif how == 'rename':
                spots = [m for m in re.finditer(NAME, text)]
                if spots:
                    m = r.pick(spots)
                    n.text = text[:m.start()] + r.pick(of([letter(m[0])]) or [m[0]]) + text[m.end():]
            elif how == 'test':
                table = {'==': '!=', '!=': '==', '&&': '||', '||': '&&'}
                spots = [m for m in re.finditer(r'==|!=|&&|\|\|', text)]
                if spots:
                    m = r.pick(spots)
                    n.text = text[:m.start()] + table[m[0]] + text[m.end():]
    return f, how

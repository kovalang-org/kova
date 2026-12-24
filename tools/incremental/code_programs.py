"""Programs for reuse.py that run and print what they work out, and edits aimed at what only code sees.

A check asks whether the messages are the same. Code also has in it how large a type is and where its fields lie, what is
compiled for it unseen (`==`, `hash`, `clone`, a cleanup, text), what is inlined, and on which line a panic is. So the types
here are held by others in every way, and each use of a value stands in a file that names neither the type nor what is
edited: `state` describes the program, a change to it is an edit, and `files` writes it."""
from copy import deepcopy
import re

PLAIN = ('u8', 'u16', 'u32', 'u64', 'i64', 'bool', '?u32', '?u8', '?u64', 'low::Core', '?low::Core')
OWNERS = ('String', 'List<u32>', '?String', 'List<low::Core>')
FLOATS = ('f64', 'f32')
WIRED = ('u16', 'u32', 'u64', 'i64', 'bool', '?u32', '?u64')
INNER = ('leaf::Alpha', '?leaf::Alpha', 'List<leaf::Alpha>', 'indirect leaf::Alpha')


def is_owner(kind):
    return 'String' in kind or 'List' in kind or 'indirect' in kind


def value(state, kind, k):
    """An expression of the type, which `k`, the name of a `u32`, may decide."""
    optional = kind.startswith('?')
    kind = kind.removeprefix('?').removeprefix('indirect ')
    made = {'u8': f'u8({k} % 200)', 'u16': f'u16({k} % 5000)', 'u32': k, 'u64': f'u64({k}) * 7', 'i64': f'i64({k}) - 3', 'bool': f'{k} % 2 == 0', 'f64': f'f64({k}) / 4.0', 'f32': f'f32({k}) / 2.0',
            'low::Core': f'low::core({k})', 'String': f'"s${{{k}}}"', 'List<u32>': f'List<u32>.from([{k}, {k} + 1])', 'List<low::Core>': f'List<low::Core>.from([low::core({k})])',
            'Alpha': f'alpha({k})', 'List<Alpha>': f'List<Alpha>.from([alpha({k}), alpha({k} + 1)])', 'Echo': f'echo({k})', 'Crate<Alpha>': f'crate(alpha({k}), {k})', 'Lengths': f'[PAD_LENGTH]u32.filled({k})'}[kind.replace('leaf::', '')]
    return made if not optional or state['given'] % 2 else 'null'


def constant(kind, n):
    return {'bool': 'true' if n % 2 else 'false', 'f64': f'{n}.5', 'f32': f'{n}.5', 'String': f'"d{n}"', 'low::Core': f'low::Core{{ c: {n}, .. }}'}.get(
        kind, f'{kind}.new()' if kind.startswith('List') else str(n) if not kind.startswith('?') or n % 2 and 'Core' not in kind and 'String' not in kind else 'null')


# ── How a value is held: the declaration of `HoldN`, what makes it, what stands around a use, and the value in it. `T` is the
# type, `M(x)` makes one. `#` is the name of the holder at the use, so that two can stand side by side.
WAYS = {
    'a field': ('pub struct HoldN {\n    pub pre: u8,\n    pub it: T,\n    pub post: u16,\n}\n', 'return HoldN{ pre: 1, it: M(k), post: 2 }', '{}', '#.it'),
    'a field of a field': ('pub struct MiddleN {\n    pub it: T,\n    pub post: u8,\n}\n\npub struct HoldN {\n    pub mid: MiddleN,\n    pub post: u8,\n}\n', 'return HoldN{ mid: MiddleN{ it: M(k), post: 3 }, post: 4 }', '{}', '#.mid.it'),
    'indirect': ('pub struct HoldN {\n    pub it: indirect T,\n    pub post: u8,\n}\n', 'return HoldN{ it: M(k), post: 3 }', '{}', '#.it'),
    'an optional': ('pub struct HoldN {\n    pub it: ?T,\n    pub post: u8,\n}\n', 'return HoldN{ it: M(k), post: 3 }', 'if #.it != null {{\n{}\n}}', '#.it'),
    'a list': ('pub struct HoldN {\n    pub all: List<T>,\n}\n', 'var all = List<T>.new()\n    all->push(M(k))\n    all->push(M(k + 1))\n    return HoldN{ all: own all }', '{}', '#.all[1]'),
    'a loop': ('pub struct HoldN {\n    pub all: List<T>,\n}\n', 'var all = List<T>.new()\n    all->push(M(k))\n    all->push(M(k + 1))\n    return HoldN{ all: own all }', 'for x# in #.all {{\n{}\n}}', 'x#'),
    'a list of optionals': ('pub struct HoldN {\n    pub all: List<?T>,\n}\n', 'var all = List<?T>.new()\n    all->push(M(k))\n    all->push(null)\n    return HoldN{ all: own all }', 'for x# in #.all {{\n    if x# != null {{\n{}\n    }}\n}}', 'x#'),
    'an array': ('pub struct HoldN {\n    pub all: [2]T,\n    pub post: u8,\n}\n', 'return HoldN{ all: [M(k), M(k + 1)], post: 1 }', '{}', '#.all[1]'),
    'a map': ('pub struct HoldN {\n    pub all: Map<String, T>,\n}\n', 'var all = Map<String, T>.new()\n    all->put("a", M(k))\n    all->put("b", M(k + 1))\n    return HoldN{ all: own all }', '{}', '#.all.at("a")'),
    'a key': ('pub struct HoldN {\n    pub all: Map<T, u32>,\n}\n', 'var all = Map<T, u32>.new()\n    all->put(M(k), 1)\n    all->put(M(k + 1), 2)\n    return HoldN{ all: own all }', 'for x# in #.all.entries() {{\n{}\n}}', 'x#.key'),
    'a payload': ('pub enum HoldN {\n    Empty,\n    Full {\n        it: T,\n        post: u8,\n    },\n}\n', 'if k == 77 {\n        return HoldN.Empty\n    }\n    return HoldN.Full{ it: M(k), post: 1 }', 'match # {{\n    mid::HoldN.Empty => {{}}\n    mid::HoldN.Full => {{\n{}\n    }}\n}}', '#.it'),
    'an instance': ('pub struct HoldN {\n    pub box: leaf::Crate<T>,\n    pub post: u8,\n}\n', 'return HoldN{ box: leaf::crate(M(k), k), post: 1 }', '{}', '#.box.it'),
    'an instance of its own': ('pub struct PairN<A, B> {\n    pub left: A,\n    pub right: B,\n}\n\npub struct HoldN {\n    pub pair: PairN<T, u8>,\n}\n', 'return HoldN{ pair: PairN<T, u8>{ left: M(k), right: 9 } }', '{}', '#.pair.left'),
    'a lock': ('pub struct HoldN {\n    pub cell: std::Mutex<T>,\n}\n', 'return HoldN{ cell: std::Mutex<T>.new(M(k)) }', 'lock #.cell {{\n{}\n}}', '#.cell'),
    'a handle': ('pub struct HoldN {\n    pub all: std::HandleMap<T>,\n    pub at: std::Handle<T>,\n}\n', 'var all = std::HandleMap<T>.new()\n    let at: std::Handle<T> = all->add(M(k))\n    return HoldN{ all: own all, at: at }', '{}', '#.all.at(#.at)'),
    'a result': ('pub struct HoldN {\n    pub n: u32,\n}\n\npub fn (h: HoldN).give() T {\n    return M(h.n)\n}\n', 'return HoldN{ n: k }', '{}', '#.give()'),
    'a function in a field': ('pub struct HoldN {\n    pub make: fn(u32) T,\n}\n', 'return HoldN{ make: M }', '{}', 'gen::made(#.make, 6)'),
    'an iterator': ('pub struct HoldN {\n    pub n: u32,\n}\n\npub iterator (h: HoldN).each() T {\n    yield M(h.n)\n    yield M(h.n + 1)\n}\n', 'return HoldN{ n: k }', 'for x# in #.each() {{\n{}\n}}', 'x#'),
    'an alias': ('pub type OtherN = T\n\npub struct HoldN {\n    pub it: OtherN,\n    pub post: bool,\n}\n', 'return HoldN{ it: M(k), post: true }', '{}', '#.it'),
}
WRITABLE = ('a field', 'a field of a field', 'indirect', 'a list', 'an array', 'an instance', 'an instance of its own')
KEEPS_TWO = ('a lock', 'a handle', 'a function in a field')  # which have no `==`
UNHASHED = ('a map', 'a key', 'an instance', 'a list', 'a loop', 'a list of optionals')
NEW = ('a result', 'a function in a field')  # whose value is a new one, so nothing clones it

# What is done with a value `E`, and another one `F`. `C` is a copy of the first.
USES = {
    'shows': 'out->append("${E}")', 'shows a literal': 'out->append("${E:?}")', 'compares': 'out->append("${E == F} ${E == E}")', 'orders': 'out->append("${E < F} ${F < E}")',
    'hashes': 'out->append("${E.hash() == F.hash()} ${E.hash() == E.hash()}")', 'calls': 'out->append("${E.size()}")', 'reads': 'out->append("${E.n}")', 'copies': 'out->append("${gen::shown(C)}")', 'adds': 'out->append("${(E + F).n}")', 'adds, and shows': 'out->append("${E + F + F}")',
    'twins': 'out->append("${gen::twin(E)}")', 'compares by a constraint': 'out->append("${gen::same(E, F)}")', 'orders by a constraint': 'out->append("${gen::least(E, F)}")', 'hashes by a constraint': 'out->append("${gen::weigh(E, F)}")', 'packs': 'out->append("${gen::pack(C)}")',
    'sorts': 'var all = gen::two(C, D)\nall->sort()\nout->append("${all}")', 'keys': 'out->append("${gen::keyed(C, D)}")', 'closes over': 'let ran = gen::run(fn(x: u32) u64 {\n    return u64(E.n) + gen::one(E.hash() == F.hash()) + u64(x)\n})\nout->append("${ran}")', 'closes over both': 'let ran = gen::run(fn(x: u32) u64 {\n    return u64(E.size()) + u64((E + F).n) + u64(x)\n})\nout->append("${ran}")',
    'is a job': 'out->append(face::ask(E, 3))', 'is a job, by another': 'out->append(face::first(E, F))', 'is a task\'s': 'let a: bool\nlet b: bool\ntaskgroup (cpu) {\n    a = spawn gen::weigh(E, F)\n    b = spawn gen::weigh(F, E)\n}\nout->append("${a} ${b}")',
    'is a task\'s, given': 'let a: usize\ntaskgroup (cpu) {\n    a = spawn gen::sized(C)\n}\nout->append("${a}")', 'waits in a channel': 'out->append(gen::sent(C, cpu))', 'lists': 'out->append("${gen::count([E, F])}")', 'is put away': 'let kept = gen::shelf(C, D)\nout->append("${kept.n} ${kept.second.n} ${kept}")',
    'may be none': 'out->append("${gen::perhaps(C, true)} ${gen::perhaps(D, false)}")', 'fails or not': 'let r = gen::tried(C, 2)\nif r.error == null {\n    out->append("${r.n}")\n}',
}
HELD = {'compares the holders': 'out->append("${p == q} ${p == p}")', 'shows the holder': 'out->append("${p}")', 'copies the holder': 'out->append("${p.clone()}")', 'hashes the holder': 'out->append("${p.hash() == q.hash()} ${p.hash() == p.hash()}")', 'lists the holder': 'out->append("${gen::pack(p.clone())}")', 'keeps the holder': 'let kept = gen::shelf(p.clone(), q.clone())\nout->append("${kept}")'}
WRITES = {'writes': 'E.n = 40', 'adds to': 'E.n += 2', 'grows': 'E->grow(3)', 'replaces': 'E = D', 'swaps': 'mem::swap(mut E, mut F)', 'takes the old': 'out->append("${mem::replace(mut E, D)}")'}

GEN = {
    'one': ('pub fn one(is: bool) u64 {\n', ('    if is {\n        return 1\n    }\n    return 0\n', '    if is {\n        return 3\n    }\n    return 2\n')),
    'made': ('pub fn made<T>(f: fn(u32) T, n: u32) T {\n', ('    return f(n)\n', '    return f(n + 1)\n')),
    'shown': ('pub fn shown<T>(x: own T) String {\n', ('    return "${x}"\n', '    return "<${x}>"\n', '    return "${x:?}"\n')),
    'twin': ('pub fn twin<T: std::Clone>(x: T) List<T> {\n', ('    var out = List<T>.new()\n    out->push(x.clone())\n    return out\n', '    var out = List<T>.new()\n    out->push(x.clone())\n    out->push(x.clone())\n    return out\n')),
    'same': ('pub fn same<T: std::Equality>(a: T, b: T) bool {\n', ('    return a == b\n', '    return !(a != b)\n', '    return a != b\n')),
    'least': ('pub fn least<T: std::Order & std::Clone>(a: T, b: T) T {\n', ('    if b < a {\n        return b.clone()\n    }\n    return a.clone()\n', '    if a < b {\n        return b.clone()\n    }\n    return a.clone()\n')),
    'weigh': ('pub fn weigh<T: std::Hash>(a: T, b: T) bool {\n', ('    return a.hash() == b.hash()\n', '    return a.hash() != b.hash()\n')),
    'pack': ('pub fn pack<T>(x: own T) String {\n', ('    var all = List<T>.new()\n    all->push(own x)\n    return "${all} ${all.len()}"\n', '    let kept: ?T = own x\n    return "${kept}"\n', '    return shown(Shelf<T, u8>{ first: own x, n: 1, second: 7 })\n')),
    'two': ('pub fn two<T>(a: own T, b: own T) List<T> {\n', ('    var all = List<T>.new()\n    all->push(own a)\n    all->push(own b)\n    return all\n', '    var all = List<T>.new()\n    all->push(own b)\n    all->push(own a)\n    return all\n')),
    'keyed': ('pub fn keyed<T: std::Hash & std::Equality>(a: own T, b: own T) usize {\n', ('    var all = Set<T>.new()\n    all->add(own a)\n    all->add(own b)\n    return all.len()\n', '    var all = Map<T, u8>.new()\n    all->put(own a, 1)\n    all->put(own b, 2)\n    return all.len() + 10\n')),
    'run': ('pub fn run(f: fn(u32) u64) u64 {\n', ('    return f(5)\n', '    return f(6) + f(7)\n')),
    'sized': ('pub fn sized<T>(x: own T) usize {\n', ('    return pack(own x).len()\n', '    return shown(own x).len()\n')),
    'count': ('pub fn count<T: std::Hash>(xs: []T) u64 {\n', ('    var n: u64 = 0\n    for x in xs {\n        n += one(x.hash() == xs[0].hash())\n    }\n    return n\n', '    return one(xs[xs.len() - 1].hash() == xs[0].hash()) + 5\n')),
    'perhaps': ('pub fn perhaps<T>(x: own T, is: bool) ?T {\n', ('    if is {\n        return x\n    }\n    return null\n', '    if !is {\n        return x\n    }\n    return null\n')),
    'tried': ('pub fn tried<T>(x: own T, n: u32) T!Refused {\n', ('    if n == 3 {\n        return Refused.No\n    }\n    return x\n', '    if n == 9 {\n        return Refused.Never{ why: n }\n    }\n    return x\n')),
    'sent': ('pub fn sent<T>(x: own T, cpu: std::Cpu) String {\n', ('    let ch = std::Channel<T>.new(1)\n    let gone: !std::ChannelError = ch.sender.send(own x, cpu)\n    if gone.error != null {\n        return "gone"\n    }\n    (own ch.sender).close()\n    let back: ?T = ch.receiver.receive(cpu)\n    return "${back}"\n',)),
}
TRAPS = ('none', 'an index', 'an operator', 'a generic body', 'a closure', 'an iterator', 'a method')


def new_state(rng):
    owner = rng.random() < 0.6
    state = {
        'owner': owner, 'given': 1, 'base': 1, 'extra': rng.randint(1, 3), 'step': 3, 'trap': 0,
        'core': [['c', 'u32', 5], ['tail', 'u8', 4]] + [[f'c{i}', rng.choice(PLAIN[:6]), i] for i in range(rng.randint(0, 2))],
        'Alpha': type_state(rng, [[f'a{i}', rng.choice(PLAIN + OWNERS * owner), i] for i in range(rng.randint(1, 4))]),
        'Beta': type_state(rng, [[f'b{i}', rng.choice(PLAIN + INNER[:2] + (OWNERS + INNER + ('Echo', '?Echo', 'Crate<Alpha>')) * owner), i] for i in range(rng.randint(1, 4))]),
        'Echo': type_state(rng, [['One', 'u32'], ['Two', 'String' if owner else 'u8'], ['None', None]]),
        'Crate': [['x0', 'u32']], 'crate order': 0,
        'gen': dict.fromkeys(GEN, 0), 'refused': 0,
        'job': [['work', 0], ['name', 0]], 'job base': 1,
        'plus': 0, 'inner plus': 0, 'size': 0, 'grow': 0,
        'lines': {}, 'above': {}, 'spares': [], 'wrong': None, 'version': 1, 'edited': {},
        'dep': rng.random() < 0.35, 'c': rng.random() < 0.4, 'limit': 7, 'c fields': 2, 'c body': 0, 'c more': 0, 'c name': rng.choice(('bump', 'in', 'match', 'test')), 'c field': rng.choice(('y', 'in', 'match', 'test')), 'c loose': rng.randint(0, 1), 'callback': 0,
        'uses': [], 'wire': [['id', 'u32', 'id'], ['name', 'String', 'name']], 'wire written': 0, 'signed': 0, 'sink': 0, 'number': 0, 'moved': {}, 'renamed': {}, 'inside': {}, 'mark': 0,
        'library': rng.random() < 0.2, 'exports': 0, 'lone': [], 'jobs': [], 'hand': None, 'setting': 0, 'threads': True, 'spawns': 0, 'signature': 0, 'names': [], 'tagged': [['Card', 'String'], ['Cash', None]], 'page': [['items', 'List<T>']], 'reads': [], 'touches': [], 'start': 4, 'inner': [['n', 'u32', 'low::STEP', 'pub '], ['secret', 'u32', 'START', ''], ['note', '?String', 'null', '']],
    }
    if state['owner']:
        state['Beta']['fields'].insert(0, ['label', 'String', 1])
        state['Alpha']['fields'].insert(rng.randint(0, 1), ['text', 'String', 1])
        state['core'] = state['core'][:3]
        state['Beta']['cleanup'] = rng.choice((None, None, 5))
    at = 0
    for _ in range(rng.randint(3, 5)):
        type_ = rng.choice(('Alpha', 'Beta', 'Beta', 'Echo'))
        way = rng.choice(list(WAYS))
        names = rng.sample([u for u in USES if usable(state, type_, way, u)], 6)
        held = [h for h in HELD if can_hold(way, h)]
        names += rng.sample(held, min(2, len(held)))
        if way in WRITABLE and type_ != 'Echo':
            names += rng.sample(list(WRITES), 2)
        state['uses'].append((at, type_, way, names))
        at += 1
    return state


def type_state(rng, fields):
    return {'fields': fields, 'eq': 0, 'hash': 0, 'order': 0, 'format': rng.choice((None, 0)), 'cleanup': None, 'clone': None, 'pad': rng.random() < 0.5}


def usable(state, type_, way, name):
    text = USES[name]
    if state['owner'] and re.search(r'\b[EF] \+ ', text):
        return False
    if type_ == 'Echo' and re.search(r'\bn\b|\+', text.replace('kept.n', '')):
        return False
    if name in ('is a task\'s', 'is a task\'s, given', 'waits in a channel', 'closes over', 'closes over both') and way in ('a lock', *NEW):
        return False
    return not (way in NEW and name in ('lists', 'is a task\'s'))


def can_hold(way, name):
    if way in ('a lock', 'a handle', 'a function in a field'):
        return False
    return not ((way in UNHASHED or 'its own' in way) and 'hash' in name)


# ── The text ──────────────────────────────────────────────────────────────────────────────────

def block(head, *lines):
    return head + ' {\n' + ''.join(f'    {line}\n' for line in lines) + '}\n'


def imports(text, own=''):
    known = {'std': 'std', 'json': 'std::json', 'serde': 'std::serde', 'math': 'std::math', 'hex': 'std::hex', 'ptr': 'std::ptr', 'mem': 'std::mem', 'low': 'app::low', 'leaf': 'app::leaf', 'mid': 'app::mid', 'gen': 'app::gen', 'face': 'app::face', 'uses': 'app::uses', 'far': 'app::far', 'wire': 'app::wire', 'whole': 'app::whole', 'capi': 'app::capi', 'raw': 'app::raw', 'native': 'app::native', 'trap': 'app::trap'}
    code = re.sub(r'//.*', '', text)
    found = [known[m] for m in known if m != own and re.search(rf'(?<![\w:]){m}::', code)]
    if re.search(r'(?<![\w:])c::', code):
        found.append('c')
    return ''.join(f'import {m}\n' for m in found) + ('\n' if found else '')


def fields_of(state, name):
    t = state[name]
    out = [[f, kind.replace('leaf::', '') if kind else kind, n] for f, kind, n in (t['fields'] if name != 'Echo' else [])]
    if name == 'Beta' and t['pad'] and (state['owner'] or t['format'] is None):  # the compiler shows no plain one with an array by its own function yet
        out.append(['pad', 'Lengths', 0])
    return out


def spelled(kind):
    return '[PAD_LENGTH]u32' if kind == 'Lengths' else kind


def leaf_struct(state, name):
    t = state[name]
    fields = [['n', 'u32', 1], *fields_of(state, name)]
    maker = name.lower()
    names = ['std::Equality', 'std::Hash', 'std::Order', *(['std::Format'] if t['format'] is not None else []), *(['std::Cleanup', 'std::Clone'] if t['cleanup'] is not None else []), 'face::Job', *(['face::Lone'] if name in state['lone'] else [])]
    defaults = name == 'Alpha'
    out = [f'pub struct {name} implements {", ".join(names)} {{\n' + ''.join(f'    pub {f}: {spelled(kind)}{" = " + constant(kind, n) if defaults else ""},\n' for f, kind, n in fields) + '}\n',
           block(f'pub fn {maker}(k: u32) {name}', f'return {name}{{ ' + ', '.join(f'{f}: {value(state, kind, "k")}' for f, kind, _ in fields) + ' }')]
    out += hooks(state, name, [(f, kind) for f, kind, _ in fields])
    plus = ('a.n + b.n', 'a.n * 2 + b.n', 'a.sum(b)', '(a.n * b.n) % 97')[state['plus']]
    if not state['owner']:
        out += [block(f'pub fn (a: {name}) + (b: {name}) {name}', f'var it = {maker}(3)', f'it.n = {plus}', 'return it'), block(f'fn (a: {name}).sum(b: {name}) u32', 'return a.weight() + b.weight()')]
    out += [block(f'fn (a: {name}).weight() u32', f'return a.n + {state["inner plus"]}'), block(f'pub fn (i: {name}).size() u32', f'return i.weight() + {state["size"]}'), block(f'pub fn (i: mut {name})->grow(by: u32)', f'i.n += by + {state["grow"]}')]
    return '\n'.join(out)


def hooks(state, name, fields):
    t, out = state[name], []
    is_enum = name == 'Echo'
    main = 'i.rank()' if is_enum else 'i.n'
    of = lambda who: main.replace('i', who, 1)  # noqa: E731
    eq = t['eq'] or int(has_list(state, name))
    if eq:
        out.append(block(f'pub fn (a: {name}) == (b: {name}) bool', f'return {of("a")} % {eq + 1} == {of("b")} % {eq + 1}'))
        out.append(block(f'pub fn (i: {name}).hash() u64', f'return (u64({main}) % {eq + 1}).hash() / {t["hash"] + 2}'))
    out.append(block(f'pub fn (a: {name}) < (b: {name}) bool', 'return ' + (f'{of("a")} < {of("b")}', f'{of("a")} > {of("b")}', f'{of("a")} % 3 < {of("b")} % 3')[t['order']]))
    if t['format'] is not None:
        out.append(block(f'pub fn (i: {name}).format(out: mut String)', f'out->append("{name[0]}{t["format"]}(${{{main}}})")'))
    if t['cleanup'] is not None and not is_enum:
        out.append(block(f'pub fn (i: mut {name})->cleanup()', f'i.n = {t["cleanup"]}'))
    if t['cleanup'] is not None and not is_enum:  # only then is a clone by hand allowed
        copies = [f'{f}: ' + (f'i.{f}' if not owned(state, kind) else f'i.{f}.clone()') + (f' + {t["clone"] or 0}' if f == 'n' else '') for f, kind in fields]
        out.append(block(f'pub fn (i: {name}).clone() {name}', f'return {name}{{ {", ".join(copies)} }}'))
    if name in state['lone']:
        out.append(block(f'pub fn (i: {name}).lone() u32', f'return {main} + {len(fields)}'))
    out += jobs_of(state, name, main)
    return out


def jobs_of(state, name, main):
    out = []
    for method, version in state['job']:
        result = {'work': f'"{name}.{version} ${{{main}}} ${{k}}"', 'name': f'"{name.lower()}{version}"'}.get(method, f'"{method} ${{{main} + k}} {version}"')
        out.append(block(f'pub fn (i: {name}).{method}(k: u32) String', f'return {result}') if '${' in result and 'i' in result and 'k' in result and method != 'name' else block(f'pub fn (_: {name}).{method}(_: u32) String', f'return {result}'))
    return out


def owned(state, kind):
    if is_owner(kind) or kind in ('Beta',):
        return True
    if 'Alpha' in kind:
        return type_owned(state, 'Alpha')
    if 'Echo' in kind:
        return type_owned(state, 'Echo')
    return False


def has_list(state, name):
    """Whether something in the type has no hash that the compiler writes."""
    kinds = [kind or '' for _, kind, *_ in state[name]['fields']]
    return any('List' in kind for kind in kinds)


def type_owned(state, name):
    t = state[name]
    if t['cleanup'] is not None:
        return True
    if name == 'Echo':
        return any(kind and (is_owner(kind) or 'Alpha' in kind and type_owned(state, 'Alpha')) for _, kind in t['fields'])
    return any(owned(state, kind) for _, kind, _ in fields_of(state, name))


def leaf_enum(state):
    t = state['Echo']
    names = ['std::Equality', 'std::Hash', 'std::Order', *(['std::Format'] if t['format'] is not None else []), 'face::Job', *(['face::Lone'] if 'Echo' in state['lone'] else [])]
    rows = ''.join(f'    {v},\n' if kind is None else f'    {v} {{\n        it: {kind.replace("leaf::", "")},\n    }},\n' for v, kind in t['fields'])
    count = len(t['fields'])
    made = [line for i, (v, kind) in enumerate(t['fields'][:-1]) for line in (f'if k % {count} == {i} {{', f'    return Echo.{v}' + ('' if kind is None else f'{{ it: {value(state, kind, "k")} }}'), '}')]
    last, kind = t['fields'][-1]
    ranks = [f'    Echo.{v} => return {i + state["size"]}' for i, (v, _) in enumerate(t['fields'])]
    return '\n'.join([f'pub enum Echo implements {", ".join(names)} {{\n{rows}}}\n', block('pub fn echo(k: u32) Echo', *made, f'return Echo.{last}' + ('' if kind is None else f'{{ it: {value(state, kind, "k")} }}')),
                      block('pub fn (i: Echo).rank() u32', 'match i {', *ranks, '}'), block('pub fn (i: Echo).size() u32', 'return i.rank() + 1'), *hooks(state, 'Echo', ())])


def texts(state):
    s = state
    core = s['core']
    out = {'low/low.kova': '\n'.join([f'pub const BASE_LENGTH: usize = {s["base"]}\n', f'pub const LENGTH: usize = BASE_LENGTH + {s["extra"]}\n', f'pub const STEP: u32 = {s["step"]}\n', f'pub const TRAP: u32 = {s["trap"]}\n',
                                      'pub struct Core implements std::Equality, std::Hash {\n' + ''.join(f'    pub {f}: {kind} = {constant(kind, n)},\n' for f, kind, n in core) + '}\n',
                                      block('pub fn core(k: u32) Core', 'return Core{ ' + ', '.join(f'{f}: {value(s, kind, "k")}' for f, kind, _ in core) + ' }'),
                                      block('pub fn (a: Core) + (b: Core) Core', 'var it = b', f'it.c = a.c + b.c + {s["inner plus"]}', 'return it')])}
    out['leaf/pad.kova'] = 'pub const PAD_LENGTH: usize = low::LENGTH\n'
    out['leaf/alpha.kova'], out['leaf/beta.kova'], out['leaf/echo.kova'] = leaf_struct(s, 'Alpha'), leaf_struct(s, 'Beta'), leaf_enum(s)
    more = s['Crate']
    rows = ['    pub it: T,\n', *(f'    pub {f}: {kind},\n' for f, kind in more)]
    given = ['it: own it', *(f'{f}: {value(s, kind, "k")}' for f, kind in more)]
    if s['crate order']:
        rows, given = rows[1:] + rows[:1], given[1:] + given[:1]
    out['leaf/crate.kova'] = 'pub struct Crate<T> implements std::Equality if T: std::Equality, std::Hash if T: std::Hash {\n' + ''.join(rows) + '}\n\n' + block('pub fn crate<T>(it: own T, k: u32) Crate<T>', f'return Crate<T>{{ {", ".join(given)} }}')
    for name, (head, bodies) in GEN.items():
        out[f'gen/{name}.kova'] = head + bodies[s['gen'][name]] + '}\n'
    shelf = [['first', 'A'], ['n', 'u32'], ['second', 'B']]
    out['gen/shelf.kova'] = 'pub struct Shelf<A, B> {\n' + ''.join(f'    pub {f}: {kind},\n' for f, kind in shelf) + '}\n\n' + block('pub fn shelf<A, B>(a: own A, b: own B) Shelf<A, B>', 'return Shelf<A, B>{ first: own a, n: 3, second: own b }')
    out['gen/refused.kova'] = 'pub enum Refused implements std::Error {\n    No,\n    Never {\n        why: u32,\n    },\n' + ''.join(f'    More{i} {{\n        why: u64,\n    }},\n' for i in range(s['refused'])) + '}\n'
    cut = s['job base']
    line = '    fn (x: Self).{}(k: u32) String\n'
    first, rest = s['job'][:cut], s['job'][cut:]
    out['face/face.kova'] = 'pub interface Base {\n' + ''.join(line.format(m) for m, _ in first) + '}\n\npub interface Job extends Base {\n' + ''.join(line.format(m) for m, _ in rest) + '}\n\n' \
        + block('pub fn ask(j: Job, k: u32) String', 'return "' + ' '.join(f'${{j.{m}(k)}}' for m, _ in s['job']) + '"')
    out['face/lone.kova'] = 'pub interface Lone {\n    fn (x: Self).lone() u32\n}\n\n' + block('pub fn by_lone(x: Lone) String', 'return "${x.lone()}"') + '\n' + block('pub fn all_lone<T: Lone>(xs: []T) u32', 'return xs[0].lone() * 2')
    for i in s['jobs']:
        out[f'far/{"az"[i % 2]}_job_{i}.kova'] = f'struct Job{i} implements face::Job {{\n    n: u32,\n}}\n\n' + block(f'fn job_{i}(k: u32) Job{i}', f'return Job{i}{{ n: k + {i} }}') + '\n' + '\n'.join(line.replace('pub fn', 'fn') for line in jobs_of(s, f'Job{i}', 'i.n'))
    asked = [f'out->append("${{face::by_lone(leaf::{t.lower()}(k))}} ${{face::all_lone([leaf::{t.lower()}(k)])}} ")' for t in s['lone']] + [f'out->append(face::ask(job_{i}(k), k))' for i in s['jobs']]
    out['far/lonely.kova'] = block('fn lonely(k: u32) String', 'var out = "${k}"', *asked, 'return out')
    # Neither is edited when the interface has another function.
    work = 'work'
    out['face/first.kova'] = block('pub fn first(a: Job, b: Job) String', f'return "${{a.{work}(1)}} ${{b.name(2)}} ${{one_of(a)}}"') + '\n' + block('fn one_of(a: Job) String', f'return a.{work}(4)')
    for at, type_, way, names in s['uses']:
        decl, make, wrap, read = WAYS[way]
        wide = f'leaf::{type_}'
        extra = '' if way in KEEPS_TWO else ' implements std::Equality' + ('' if way in UNHASHED or 'PairN' in decl else ', std::Hash')
        text = decl.replace('PairN<A, B> {', 'PairN<A, B> implements std::Equality if A: std::Equality && B: std::Equality {')
        text = re.sub(r'(pub (?:struct|enum) (?:HoldN|MiddleN))', lambda m: m[1] + extra, text)
        text += '\n' + block(f'pub fn hold_{at}(k: u32) HoldN', make)
        text = re.sub(r'\bT\b(?!:)', wide, text) if 'PairN' not in decl else re.sub(r'\bT\b', wide, text)
        text = re.sub(r'\bM\b', f'leaf::{type_.lower()}', text).replace('HoldN', f'Hold{at}').replace('MiddleN', f'Middle{at}').replace('OtherN', f'Other{at}').replace('PairN', f'Pair{at}')
        out[f'mid/hold_{at}.kova'] = text
        for i, name in enumerate(names):
            out[f'uses/use_{at}_{i}.kova'] = use(s, at, i, type_, way, name)
    out['mid/defaults.kova'] = 'pub struct Defaults {\n    pub pre: u8 = 1,\n    pub it: leaf::Alpha = leaf::Alpha{ .. },\n    pub step: u32 = low::STEP,\n}\n\npub const COUNTS: [2]low::Core = [low::Core{ .. }, low::Core{ c: 9, .. }]\n\npub const LONG: usize = low::LENGTH * 2\n\npub struct Long {\n    pub all: [LONG]u8,\n    pub post: u32,\n}\n\n' + block('pub fn long(k: u8) Long', 'return Long{ all: [LONG]u8.filled(k), post: 8 }')
    out['uses/defaults.kova'] = block('pub fn defaults() String', 'return "${mid::Defaults{ .. }} ${mid::Defaults{ pre: 2, .. }.step} ${mid::COUNTS[1]} ${mid::COUNTS[0].hash() == mid::COUNTS[1].hash()}"') + '\n' + block('pub fn lengths(a: mid::Long) String', 'return "${a.post} ${a.all.len()} ${a}"')
    out |= spares(s) | trapped(s) | pointed(s)
    out |= others(s)
    if s['c']:
        out |= native(s)
    # Parameters that are changed are places.
    lines = []
    for at, _, _, names in s['uses']:
        for i in range(len(names)):
            text = out[f'uses/use_{at}_{i}.kova']
            cpu = ', cpu' if 'cpu' in text else ''
            if 'p: mut ' in text:
                lines += [f'var p_{at}_{i} = mid::hold_{at}(3)', f'var q_{at}_{i} = mid::hold_{at}(4)', f'out->append(uses::use_{at}_{i}(mut p_{at}_{i}, mut q_{at}_{i}{cpu}))']
            else:
                lines.append(f'out->append(uses::use_{at}_{i}(mid::hold_{at}(3), mid::hold_{at}(4){cpu}))')
            lines.append('out->append("\\n")')
    out['main.kova'] = block('fn main(io: std::Io) !std::IoError', 'let cpu: std::Cpu = io.cpu()', 'var out = ""', *lines, 'out->append(uses::defaults())', 'out->append(uses::lengths(mid::long(1)))', 'out->append(far::pick(2))', 'out->append(uses::wired(wire::order(1), wire::order(5)))', 'out->append(uses::signed(low::tagged("t")))', 'out->append(raw::all(4, cpu))', 'out->append(uses::paged(wire::paid(2), wire::paid(9)))', 'out->append(far::reads())', *([] if s['library'] else ['out->append("${try uses::sunk("abc", io)}")']),
                             *(['out->append(native::all())'] if s['c'] else []), 'try stdout::print("${out}\\n", io)', 'let xs = List<u32>.from([1, 2])', 'try stdout::print("${trap::end(xs)}\\n", io)')
    # The tests lead to all that the program does, and one of them panics where it does.
    ends = '\n' + block('test "ends"', 'let xs = List<u32>.from([1, 2])', 'if trap::end(xs) == 99 {', '    panic("no such end")', '}')
    if s['library']:
        out['whole/whole.test.kova'] = block('test "everything" (io: std::Io)', 'let cpu: std::Cpu = io.cpu()', 'if everything(cpu) == "" {', '    panic("nothing")', '}') + ends
    else:
        out['main.test.kova'] = block('test "everything" (io: std::Io)', *(line.strip() for line in out['main.kova'].split('\n')[1:] if line.startswith('    let cpu') or line.startswith('    var ') or line.startswith('    out->')), 'if out == "" {', '    panic("nothing")', '}') + ends
    if s['library']:
        main = out.pop('main.kova').replace('fn main(io: std::Io) !std::IoError', 'pub fn everything(cpu: std::Cpu) String').replace('    let cpu: std::Cpu = io.cpu()\n', '')
        out['whole/whole.kova'] = main[:main.index('    try stdout')] + '    return out\n}\n'
        out['cmd/one/main.kova'] = block('fn main(io: std::Io) !std::IoError', 'let cpu: std::Cpu = io.cpu()', 'try stdout::print("${whole::everything(cpu)}\\n", io)')
        out['cmd/two/main.kova'] = block('fn main(io: std::Io) !std::IoError', 'try stdout::print("${leaf::beta(4)} ${gen::pack(leaf::echo(1))} ${twice(leaf::alpha(2))} ${uses::paged(wire::paid(9), wire::paid(1))}\\n", io)') + '\n' + block('fn twice(x: leaf::Alpha) u32', 'return x.size() * 2')
        out['capi/capi.kova'] = ('export const APP_STEP: u32 = low::STEP\n\nexport struct Pair {\n    left: u32,\n' + '    more: u8,\n' * (s['exports'] % 2) + '    right: u64,\n}\n\nexport fn app_pair(k: u32) Pair {\n    return Pair{ left: k, ' + 'more: 1, ' * (s['exports'] % 2)
                                 + 'right: u64(k) }\n}\n\nexport fn app_all(io: std::Io) u64 {\n    let cpu: std::Cpu = io.cpu()\n    return u64(whole::everything(cpu).len())\n}\n\nexport fn app_made(k: u32) leaf::Beta {\n    return leaf::beta(k)\n}\n\nexport fn app_size(it: leaf::Beta) u32 {\n    return it.size()\n}\n\n'
                                 'export fn app_gone(_: own leaf::Beta) {}\n' + ''.join(f'\nexport fn app_more_{i}(xs: []u32) u32 {{\n    return trap::end(List<u32>.from(xs)) + {i}\n}}\n' for i in range(s['exports'] // 2)))
    return out


def use(state, at, i, type_, way, name):
    wrap, read = WAYS[way][2:]
    body = USES.get(name) or HELD.get(name) or WRITES[name]
    writes = name in WRITES
    by = lambda text, who: text.replace('#', who)  # noqa: E731
    e, f = by(read, 'p'), by(read, 'q')
    if writes:
        e, f = (re.sub(r'\.at\(', '->at(', x) for x in (e, f))
    copied = lambda x: x if way in NEW or way == 'an iterator' and not state['owner'] else x + '.clone()' if state['owner'] else x  # noqa: E731
    names = {'E': e, 'F': f, 'C': copied(e), 'D': copied(f)}
    body = re.sub(r'\b[EFCD]\b', lambda m: names[m[0]], body)
    if name in HELD and (way in ('a result', 'an iterator') or not state['owner'] and way not in ('indirect', 'a list', 'a loop', 'a list of optionals', 'a map', 'a key')):
        body = re.sub(r'\b([pq])\.clone\(\)', r'\1', body)
    if name not in HELD:
        # Only what the body has of the second is wrapped.
        if re.search(r'\bx?q\b', body):
            body = by(wrap, 'q').format(body) if wrap != '{}' else body
        body = by(wrap, 'p').format(body) if wrap != '{}' else body
        body = body.replace('HoldN', f'Hold{at}')
    if writes:
        body += f'\nout->append("${{p}}")'
    mode = 'mut ' if writes else ''
    second = 'q' if re.search(r'\bq\b', body) else '_'
    cpu = ', cpu: std::Cpu' if re.search(r'\bcpu\b', body) else ''
    head = f'pub fn use_{at}_{i}(p: {mode}mid::Hold{at}, {second}: {mode}mid::Hold{at}{cpu}) String'
    return head + ' {\n    var out = ""\n' + ''.join(f'    {line}\n' for line in body.split('\n')) + '    return out\n}\n'


def others(state):
    """What is read and written as JSON, functions whose heads change under their callers, a stream."""
    s, out = state, {}
    rows = s['wire']
    wired = 'serde::Serialize, serde::Deserialize'
    literal = {'u32': 'k', 'u16': 'u16(k)', 'u64': 'u64(k)', 'i64': 'i64(k)', 'bool': 'k > 2', 'String': '"n${k}"', '?u32': 'k', '?String': 'null', 'List<u32>': 'List<u32>.from([k, 2])', 'Unit': 'Unit.Metre', 'Stamp': 'stamp(k)', 'List<Stamp>': 'List<Stamp>.from([stamp(k), stamp(1)])'}
    out['wire/order.kova'] = f'pub struct Order implements {wired} {{\n' + ''.join(f'    pub {f}: {kind}{" = null" if kind[0] == "?" else ""} #key("{key}"),\n' for f, kind, key in rows) + '}\n\n' \
        + block('pub fn order(k: u32) Order', 'return Order{ ' + ', '.join(f'{f}: {literal[kind]}' for f, kind, _ in rows) + ' }') + '\n' + f'pub enum Unit implements {wired} {{\n    Metre #value("m"),\n' + ''.join(f'    More{i} #value("x{i}"),\n' for i in range(s['wire written'] % 3)) + '    Foot #value("ft"),\n}\n'
    hand = s['hand']
    keys = [' #key("n")', ' #key("at")'] if hand is None else ['', '']
    out['wire/stamp.kova'] = f'pub struct Stamp implements {wired} {{\n    pub n: u32{keys[0]},\n    pub at: u32{keys[1]},\n}}\n\n' + block('pub fn stamp(k: u32) Stamp', 'return Stamp{ n: k, at: 3 }') + ('' if hand is None else '\n' + block(
        'pub fn (v: Stamp).serialize(s: mut serde::Serializer) !serde::SerializeError', f'try (v.n + {hand}).serialize(mut s)') + '\n' + block('pub fn Stamp.deserialize(d: mut serde::Deserializer) Stamp!serde::DeserializeError', 'let n: u32 = try u32.deserialize(mut d)', f'return Stamp{{ n: n, at: {hand} }}'))
    out['uses/wire.kova'] = 'pub struct Orders implements serde::Serialize, serde::Deserialize {\n    stamp: wire::Stamp #key("stamp"),\n    all: List<wire::Order> #key("all"),\n    unit: wire::Unit = wire::Unit.Foot #key("unit"),\n}\n\n' + block(
        'pub fn wired(a: own wire::Order, b: own wire::Order) String', 'var all = List<wire::Order>.new()', 'all->push(own a)', 'all->push(own b)', 'let text: String!serde::SerializeError = json::serialize(Orders{ stamp: wire::stamp(6), all: all, .. })', 'if text.error != null {', '    return "not written"', '}',
        'let back: Orders!serde::DocumentError = json::deserialize<Orders>(text.clone())', 'if back.error != null {', '    return "not read"', '}', 'return "${text} ${back}"')
    out |= walked(s)
    n = s['signed']
    a, b, c, d = (('u32', 'u64', 'u8', 'i64')[n % 4], ('u32', '?u32')[n // 4 % 2], ('String', 'String in h')[n // 8 % 2], ('u32', 'u64')[n // 16 % 2])
    kind = ('u32', 'u64', 'u8', 'i32', 'f64')[s['number']]
    out['low/signed.kova'] = '\n'.join((f'pub type Number = {kind}\n', block('pub fn number() Number', f'return {7 if kind != "f64" else 7.5}'), 'pub struct Tagged {\n    pub tag: String,\n    pub by: Number,\n}\n', block('pub fn tagged(tag: own String) Tagged', 'return Tagged{ tag: own tag, by: number() }'),
                                      block(f'pub fn wide(x: {a}) {d}', f'return {d}(x) + 1'), block(f'pub fn maybe(x: {b}) u32', 'return x' + (' ?? 3' if '?' in b else ' + 1')), block(f'pub fn (h: Tagged).name() {c}', 'return h.tag' + ('.clone()' if ' in ' not in c else ''))))
    out['uses/signed.kova'] = block('pub fn signed(h: low::Tagged) String', 'return "${low::wide(5)} ${low::maybe(6)} ${h.name()} ${h.by} ${h} ${[low::number(), h.by]}"')
    fields = [['n', 'usize'], ['last', 'u8'], *([['pad', 'u64']] if s['sink'] % 2 else [])]
    if s['sink'] % 3 == 1:
        fields.reverse()
    values = {'n': '0', 'last': '0', 'pad': '9'}
    out['low/sink.kova'] = 'pub struct Sink implements std::Writer {\n' + ''.join(f'    pub {f}: {k},\n' for f, k in fields) + '}\n\n' + block('pub fn Sink.new() Sink', 'return Sink{ ' + ', '.join(f'{f}: {values[f]}' for f, _ in fields) + ' }') + '\n' + block(
        'pub fn (s: mut Sink)->write(bytes: []u8, _: std::Io) !std::IoError', f's.n += bytes.len() + {s["sink"]}', 'if bytes.len() != 0 {', '    s.last = bytes[0]', '}')
    out['uses/sink.kova'] = block('pub fn sunk(text: String, io: std::Io) usize!std::IoError', 'var into = low::Sink.new()', 'try pour(mut into, text, io)', 'return into.n + usize(into.last)') + '\n' + block('fn pour(to: mut std::Writer, text: String, io: std::Io) !std::IoError', 'try to->write(text, io)', 'try to->write("!", io)')
    return out


# What `reads` leads to: a type and a text of it.
READS = (('wire::Page<wire::Unit>', '{\\"items\\":[\\"ft\\"]}'), ('wire::Page<wire::Paid>', '{\\"items\\":[{\\"type\\":\\"cash\\"}]}'), ('List<wire::Paid>', '[{\\"type\\":\\"cash\\"}]'), ('wire::Held', '{\\"paid\\":null,\\"all\\":[]}'),
         ('wire::Page<List<wire::Unit>>', '{\\"items\\":[[\\"m\\"],[]]}'), ('?wire::Unit', 'null'), ('wire::Page<wire::Held>', '{\\"items\\":[{\\"paid\\":{\\"type\\":\\"cash\\"},\\"all\\":[{\\"items\\":[]}]}]}'), ('wire::Page<u32>', '{\\"items\\":[1]}'),
         ('wire::Inner', '{}'), ('wire::Outer', '{\\"all\\":[{}]}'), ('List<wire::Outer>', '[{\\"inner\\":{},\\"all\\":[]}]'), ('wire::Page<wire::Outer>', '{\\"items\\":[{\\"all\\":[{},{}]}]}'))
# What `touches` leads to of a type that has the same fields, by the type that holds it.
TOUCHES = ('${wire::outer(2)}', '${wire::outer(2) == wire::outer(3)}', '${wire::weighed(1)}', '${wire::outer(3).clone()}', '${wire::cased(4)}', '${wire::cased(4) == wire::cased(4)}', '${[wire::outer(1), wire::outer(2)]}', '${gen::shown(wire::outer(5))}', '${gen::pack(wire::cased(1))}', '${wire::dropped(3)}')
# By type, defaults of a field.
DEFAULTS = {'u32': ('START', 'low::STEP', '7', '8', 'START + 1'), 'u8': ('3', '4', 'SMALL'), '?u32': ('null', '5', 'START'), 'String': ('"a"', '"b"', 'WORD'), '?String': ('null', '"c"', 'WORD'), 'List<u32>': ('List<u32>.new()',), 'Unit': ('Unit.Foot', 'Unit.Metre'), 'bool': ('true', 'false'), 'f64': ('1.5', '2.5')}


def walked(state):
    """Types whose `serialize` and `deserialize` are the compiler's, in a list, an optional, a generic and an enum told by a key,
    and who reads them: a program, another one, or only a test. Their locals take other names where a function has theirs."""
    s, wired = state, 'serde::Serialize, serde::Deserialize'
    each = {'String': '"x${k}"', 'u32': 'k', '?u32': 'k', 'Unit': 'Unit.Foot', 'List<Unit>': 'List<Unit>.from([Unit.Foot])'}
    more = {'List<T>': 'List<T>.from([own x])', 'u32': '4', '?u32': 'null', '?Unit': 'null', 'List<Unit>': 'List<Unit>.new()'}
    paid = ''.join(f'    {v} #value("{v.lower()}"),\n' if kind is None else f'    {v} #value("{v.lower()}") {{\n        it: {kind} #key("it"),\n    }},\n' for v, kind in s['tagged'])
    v, kind = s['tagged'][0]
    hashed = all(kind not in ('f64', 'List<u32>') for _, kind, *_ in s['inner'])
    out = {'wire/paid.kova': f'#key("type")\npub enum Paid implements {wired} {{\n{paid}}}\n\n' + block('pub fn paid(k: u32) Paid', 'if k == 9 {', '    return Paid.Cash', '}', f'return Paid.{v}' + ('' if kind is None else f'{{ it: {each[kind]} }}')),
           'wire/page.kova': 'pub struct Page<T> implements\n    serde::Serialize if T: serde::Serialize,\n    serde::Deserialize if T: serde::Deserialize,\n{\n' + ''.join(f'    pub {f}: {kind}{"" if kind == "List<T>" else " = " + more[kind]} #key("{f}"),\n' for f, kind in s['page']) + '}\n\n'
           + block('pub fn page<T>(x: own T) Page<T>', 'return Page<T>{ ' + ', '.join(f'{f}: {more[kind]}' for f, kind in s['page']) + ' }'),
           'wire/held.kova': f'pub struct Held implements {wired} {{\n    pub paid: ?Paid #key("paid"),\n    pub all: List<Page<Unit>> #key("all"),\n}}\n',
           'wire/start.kova': f'const START: u32 = {s["start"]}\n\nconst SMALL: u8 = {s["start"] % 9}\n\nconst WORD: String = "w{s["start"]}"\n',
           'wire/inner.kova': f'pub struct Inner implements {wired}, std::Equality{", std::Hash" if hashed else ""} {{\n' + ''.join(f'    {pub}{f}: {kind} = {default} #key("{f}"),\n' for f, kind, default, pub in s['inner']) + '}\n',
           'wire/outer.kova': f'pub struct Outer implements {wired}, std::Equality {{\n    inner: Inner = Inner{{ .. }} #key("inner"),\n    pub all: List<Inner> #key("all"),\n}}\n\n' + block('pub fn outer(k: u32) Outer', 'var all = List<Inner>.new()', 'for _ in 0..<k % 3 {', '    all->push(Inner{ .. })', '}', 'return Outer{ all: own all, .. }')
           + '\npub enum Cased implements std::Equality {\n    None,\n    Some {\n        it: Outer,\n        spare: ?Inner,\n    },\n}\n\n' + block('pub fn cased(k: u32) Cased', 'if k == 0 {', '    return Cased.None', '}', 'return Cased.Some{ it: outer(k), spare: Inner{ .. } }')
           + '\n' + block('pub fn weighed(k: u32) bool', 'let x: Outer = outer(k)', 'let y: Outer = outer(k + 1)', 'return ' + ('x.inner.hash() == y.inner.hash()' if hashed else 'x.all.len() == y.all.len()')) + '\n' + block('pub fn dropped(k: u32) usize', 'var all = List<Cased>.new()', 'all->push(cased(k))', 'all->push(Cased.None)', 'all = List<Cased>.new()', 'return all.len()'),
           'wire/names.kova': '\n'.join(block(f'pub fn {name}() u32', f'return {i}') for i, name in enumerate(s['names'])) or 'pub const NONE: u32 = 0\n',
           'gen/again.kova': block('pub fn again<T: serde::Serialize & serde::Deserialize>(text: String) String', 'let read: T!serde::DocumentError = json::deserialize<T>(text.clone())', 'if read.error != null {', '    return "not read"', '}', 'let back: String!serde::SerializeError = json::serialize(read)', 'if back.error != null {', '    return "not written"', '}', 'return back.clone()'),
           'uses/pages.kova': block('pub fn paged(a: own wire::Paid, b: own wire::Paid) String', 'let text: String!serde::SerializeError = json::serialize(List<?wire::Page<wire::Paid>>.from([wire::page(own a), null]))', 'let one: String!serde::SerializeError = json::serialize(b)', 'if text.error != null || one.error != null {', '    return "not written"', '}', 'return "${text} ${one}"')}
    reads = [f'out->append(gen::again<{READS[i][0]}>("{READS[i][1]}"))' for i in s['reads'] if i < 100] + [f'out->append("{TOUCHES[i]}")' for i in s['touches']]
    out['far/reads.kova'] = block('pub fn reads() String', 'var out = "."', *reads, 'return out')
    # What only the tests read.
    only = [f'out->append(gen::again<{READS[i - 100][0]}>("{READS[i - 100][1]}"))' for i in s['reads'] if i >= 100]
    out['far/reads.test.kova'] = block('test "reads"', 'var out = reads()', *only, 'if out.contains("not ") {', '    panic("not read or not written")', '}')
    return out


def spares(state):
    """Functions that nothing leads to until an edit of `pick` does, each with instances of its own."""
    out = {}
    for i in range(10):
        at, _, way, _ = state['uses'][i % len(state['uses'])]
        body = {0: f'return "${{gen::shown(mid::hold_{at}(k))}}"', 1: 'return "${gen::pack(leaf::beta(k))}"', 2: 'return "${gen::shown(gen::two(low::core(k), low::core(2)))}"', 3: 'return "${gen::pack(gen::pack(leaf::echo(k)))}"',
                4: 'return face::first(leaf::echo(k), leaf::alpha(2))', 5: 'return "${gen::keyed(leaf::beta(k), leaf::beta(1))} ${mid::long(3)}"', 6: 'return "${math::pow(f64(k), 1.5):.3} ${math::sin(0.5):.3}"', 7: 'return hex::encode("${k}")',
                8: 'return "${gen::made(leaf::beta, k)} ${gen::twin(leaf::alpha(k))}"', 9: 'let text: String!serde::SerializeError = json::serialize(List<u32>.from([k]))\n    if text.error != null {\n        return "no"\n    }\n    return text.clone()'}[i]
        out[f'far/spare_{i}.kova'] = block(f'fn spare_{i}(k: u32) String', body)
    out['far/pick.kova'] = block('pub fn pick(k: u32) String', 'var out = "${k}"', *(f'out->append(spare_{i}(k))' for i in state['spares']), 'out->append(lonely(k))', 'return out')
    out['far/pick.test.kova'] = 'test "pick" {\n    if pick(3).len() == 0 {\n        panic("nothing")\n    }\n}\n'
    return out


def trapped(state):
    body = ['var n: u32 = 0', 'match low::TRAP {', '    1 => n = xs[5]', '    2 => n = (low::core(u32.MAX) + low::core(2)).c', '    3 => n = u32(gen::count(List<low::Core>.new()) % 7)', '    4 => n = u32(gen::run(fn(x: u32) u64 {', '        return u64(xs[usize(x)])', '    }))',
            '    5 => {', '        for x in halves(xs, u32(xs.len()) - 2) {', '            n += x', '        }', '    }', '    6 => {', '        var it = leaf::alpha(u32.MAX)', '        it->grow(3)', '        n = it.n', '    }', '    _ => {}', '}', 'return n']
    return {'trap/trap.kova': block('pub fn end(xs: List<u32>) u32', *body) + '\niterator halves(xs: List<u32>, by: u32) u32 {\n    for x in xs {\n        yield x / by\n    }\n}\n'}


def pointed(state):
    """A type with a raw pointer, which may cross threads only as long as it says so, and a function that C could call, whose
    signature is of an alias."""
    number = ('u32', 'u64', 'i32', 'u8', 'f64')[state['signature']]
    spawned = ('spawn total(own xs)', 'spawn plus(xs[0].n, 2)')[state['spawns']]
    return {'raw/held.kova': f'pub struct Held{" implements std::AnyThread" if state["threads"] else ""} {{\n    at: ?Ptr<u8>,\n    pub n: u32,\n}}\n\n' + block('pub fn held(k: u32) Held', 'return Held{ at: null, n: k }'),
            'raw/number.kova': f'type Number = {number}\n', 'raw/bounce.kova': block('export fn bounce(x: Number) Number', 'return x + 1'),
            'raw/relay.kova': block('#c(thread_bound)\nfn relay(f: export fn(Number) Number, x: Number) Number', 'return ptr::call(f, x)'),
            'raw/total.kova': block('fn total(xs: own List<Held>) u32', 'return xs[0].n * 2') + '\n' + block('fn plus(a: u32, b: u32) u32', 'return a + b'),
            'raw/all.kova': block('pub fn all(k: u32, cpu: std::Cpu) String', 'let xs = List<Held>.from([held(k)])', 'let n: u32', 'taskgroup (cpu) {', f'    n = {spawned}', '}', 'return "${n} ${relay(bounce, 5)}"')}


def split(params):
    """The parameters, by the commas outside of brackets."""
    out, depth = [''], 0
    for c in params:
        depth += (c in '<[') - (c in '>]')
        if c == ',' and depth == 0:
            out.append('')
        else:
            out[-1] += c
    return [one.strip() for one in out if one.strip()]


def place_imports(text, lines):
    """The text with more imports."""
    if not lines:
        return text
    last = list(re.finditer(r'^import .*\n', text, re.M))
    at = last[-1].end() if last else 0
    return text[:at] + ''.join(line + '\n' for line in lines) + ('' if last else '\n') + text[at:]


def native(state):
    more = ''.join(f'\nexport fn more_{i}(x: i32) i32 {{\n    return x + {i}\n}}\n' for i in range(state['c more']))
    text = f'export fn step(x: i32) i32 {{\n    return x + {state["callback"] + 1}\n}}\n{more}\n' + '\n'.join((
        'pub struct Wrapped {\n    pub at: c::struct_point,\n    pub post: u8,\n}\n', block('pub fn wrapped() Wrapped', 'var at: c::struct_point = c::struct_point.zero()', f'at.{state["c field"]} = i32(c::LIMIT)', 'return Wrapped{ at: at, post: 7 }'),
        block(f'#c({("never_blocks", "blocks", "thread_bound")[state["mark"]]})\nfn bumped(x: i32) i32', f'return c::{state["c name"]}(x)'), block('#c(thread_bound)\nfn stepped() i32', 'return c::apply(step, 4)')))
    used = block('pub fn all() String', 'let w = wrapped()', 'return "${bumped(2)} ${stepped()} ${w.post} ${held(1, w)}"') + '\n' + block('fn held(n: i32, w: Wrapped) i32', f'return n + w.at.{state["c field"]} + i32(w.post)')
    name = state['c name']
    # Nobody calls these, and the file has C for them alone. The tests are of two kinds in one file.
    loose = '\n'.join([block('pub fn quiet() u32', 'return 3')] + [block(f'#c(never_blocks)\npub fn loose_{i}() i32', f'return c::{name}({i})') for i in range(state['c loose'])])
    tests = '\n'.join((block('#c(never_blocks)\ntest "of C"', f'if c::{name}(1) == -1 {{', '    panic("no such number")', '}'),
                       block('test "beside C"', 'if quiet() == 4 {', '    panic("no such number")', '}')))
    return {'native/native.kova': text, 'native/all.kova': used, 'native/loose.kova': loose, 'native/native.test.kova': tests}


def header(state):
    fields = ''.join(f' int32_t {f};' for f in ['z', 'x', 'w'][:state['c fields'] - 1]) + f' int32_t {state["c field"]};'
    return (f'#include <stdint.h>\n#define LIMIT {state["limit"]}\nstruct point {{{fields} }};\nstatic inline int32_t {state["c name"]}(int32_t x) {{ return x + {state["c body"]} + (int32_t)sizeof(struct point); }}\n'
            'static inline int32_t apply(int32_t (*f)(int32_t), int32_t x) { return f(x); }\n')


MODULES = ('leaf', 'gen', 'mid', 'uses', 'far', 'low')
COMMENT = re.compile(r'^(pub )?(fn|iterator|struct|enum|const|interface)\b', re.M)


def files(state):
    """The program: its package in `app`, with `low` in one of its own beside it where the state says so."""
    out = {'app/kova.toml': f'name = "app"\nversion = "0.{state["version"]}.0"\n' + ('public = ["capi", "whole", "leaf", "gen", "uses", "wire"]\n' if state['library'] else 'public = ["low"]\n' if state['setting'] == 1 and not state['dep'] else '') + ('\n[deps]\nlow = { path = "../low" }\n' if state['dep'] else '')
           + ('', '', '\n[c]\nlibs = ["m"]\n', '\n[release]\nchecks = false\n')[state['setting']]}
    for path, text in texts(state).items():
        own = path.partition('/')[0] if '/' in path else ''
        text = re.sub(rf'(?<![\w:]){own}::', '', text) if own else text
        for k, times in sorted(state['above'].get(path, {}).items()):
            starts = [m.start() for m in COMMENT.finditer(text)]
            if starts:
                at = starts[k % len(starts)]
                text = text[:at] + f'// It is {times}.\n' * times + text[at:]
        if state['wrong'] == path:
            text += '\nfn wrong() u32 {\n    return "no number"\n}\n'
        if path in state['edited']:
            text += f'\npub fn edited_{state["edited"][path]}() u32 {{\n    return {state["edited"][path]}\n}}\n'
        for k in state['inside'].get(path, ()):
            heads = list(re.finditer(r'^(pub )?(fn|iterator) (?:\([^()]*\)\S* ?)?[\w.<>:& ]*\((?=\w)[^()\n]*\)(?=[^\n]*\{$)', text, re.M))
            if heads:
                m = heads[k % len(heads)]
                head, _, params = m[0].rpartition('(')
                text = text[:m.start()] + head + '(\n    // One of them.\n' + ''.join(f'    {one},\n' for one in split(params[:-1])) + ')' + text[m.end():]
        text = '// A line.\n' * state['lines'].get(path, 0) + ('\n' if state['lines'].get(path) else '') + imports(text, own).replace('import std\n', 'import std\n' + ('import std::stdout\n' if 'stdout::' in text else '')) + text
        if state['dep']:
            if own == 'low':
                out['low/src/' + path.partition('/')[2]] = text
                continue
            text = text.replace('import app::low\n', 'import low\n')
        out[('app/' if path.startswith('cmd/') else 'app/src/') + state['renamed'].get(path, path)] = text
    if state['dep']:
        out['low/kova.toml'] = 'name = "low"\nversion = "0.1.0"\n'
    for path, (to, what) in state['moved'].items():
        one, other = f'app/src/{state["renamed"].get(path, path)}', f'app/src/{state["renamed"].get(to, to)}'
        if one in out and other in out:
            found = re.search(r'\n(//.*\n)*pub (struct|enum) [^\n]*\n(?:.*\n)*?\}\n', out[one]) if what == 'type' else None
            at = found.start() if found else out[one].rfind('\npub fn ')
            if at > 0:
                end = found.end() if found else len(out[one])
                out[one], block_ = out[one][:at] + out[one][end:], out[one][at:end]
                lines = imports(re.sub(r'(?<![\w:])' + path.partition('/')[0] + '::', '', block_), path.partition('/')[0]).split('\n')
                if state['dep']:
                    lines = [line.replace('import app::low', 'import low') for line in lines]
                needed = [line for line in lines if line and line + '\n' not in out[other]]
                out[other] = place_imports(out[other], needed) + block_
                left = [line for line in re.findall(r'^import .*$', out[one], re.M) if not re.search(rf'(?<![\w:]){line.split("::")[-1].split()[-1]}::', re.sub(r'^import .*$|//.*', '', out[one], flags=re.M))]
                for line in left:
                    out[one] = out[one].replace(line + '\n', '', 1)
    if state['c']:
        out['app/c.h'] = header(state)
    return out


# ── The edits ─────────────────────────────────────────────────────────────────────────────────

def change(rng, before):
    """What a random change of the state is, and the state after it."""
    while True:
        s = deepcopy(before)
        what = rng.choices(list(CHANGES), [w for _, w in CHANGES.values()])[0]
        how = CHANGES[what][0](rng, s)
        if how is not None and s != before:
            return f'{what}: {how}', s


def change_fields(rng, s):
    name = rng.choice(('Alpha', 'Beta', 'Alpha', 'core'))
    fields = s['core'] if name == 'core' else s[name]['fields']
    kinds = PLAIN[:6] if name == 'core' else PLAIN + (OWNERS * s['owner']) + ((INNER + ('Echo', '?Echo', 'Crate<Alpha>')) if name == 'Beta' and s['owner'] else ())
    how = rng.choice(('add', 'add', 'drop', 'retype', 'retype', 'move', 'rename', 'default'))
    fixed = {'text', 'label', 'c', 'tail'}
    free = [f for f in fields if f[0] not in fixed]
    new = next(f'z{i}' for i in range(99) if all(f[0] != f'z{i}' for f in fields))
    if how == 'add':
        fields.insert(rng.randint(0, len(fields)), [new, rng.choice(kinds), rng.randint(0, 9)])
    elif how == 'drop' and free:
        fields.remove(rng.choice(free))
    elif how == 'retype' and free:
        rng.choice(free)[1] = rng.choice(kinds)
    elif how == 'rename' and free:
        rng.choice(free)[0] = new
    elif how == 'move' and len(fields) > 1:
        i, j = rng.sample(range(len(fields)), 2)
        fields[i], fields[j] = fields[j], fields[i]
    elif how == 'default' and fields:
        rng.choice(fields)[2] += rng.randint(1, 3)
    return f'{name} {how}'


def change_variants(rng, s):
    rows = s['Echo']['fields']
    how = rng.choice(('add', 'add', 'drop', 'move', 'retype'))
    kinds = (None, 'u8', 'u32', '?u32', 'bool', 'leaf::Alpha') + (('String', 'List<u32>', 'indirect leaf::Alpha', '?String') if s['owner'] else ())
    if how == 'add':
        rows.insert(rng.randint(0, len(rows)), [next(f'V{i}ar' for i in range(99) if all(r[0] != f'V{i}ar' for r in rows)), rng.choice(kinds)])
    elif how == 'drop' and len(rows) > 2:
        row = rng.choice([r for r in rows if r[0] != 'Two'])
        rows.remove(row)
    elif how == 'move':
        i, j = rng.sample(range(len(rows)), 2)
        rows[i], rows[j] = rows[j], rows[i]
    elif how == 'retype':
        rng.choice([r for r in rows if r[0] != 'Two'])[1] = rng.choice(kinds)
    return how


def change_hook(rng, s):
    name = rng.choice(('Alpha', 'Beta', 'Echo'))
    t = s[name]
    hook = rng.choice(('eq', 'eq', 'hash', 'order', 'format', 'format', 'cleanup', 'cleanup', 'clone', 'clone'))
    if hook == 'eq':
        t['eq'] = (t['eq'] + rng.randint(1, 3)) % 4
    elif hook == 'hash':
        t['eq'] = t['eq'] or 1
        t['hash'] += 1
    elif hook == 'order':
        t['order'] = (t['order'] + rng.randint(1, 2)) % 3
    elif name == 'Echo' and hook != 'format' or hook != 'format' and not s['owner'] or name == 'Alpha' and hook == 'cleanup':
        return None
    else:
        t[hook] = None if t[hook] is not None and rng.random() < 0.5 else (t[hook] or 0) + 1
    return f'{name} {hook}'


def change_job(rng, s):
    rows = s['job']
    how = rng.choice(('add', 'add', 'drop', 'move', 'body', 'body', 'base'))
    if how == 'add':
        rows.insert(rng.randint(0, len(rows)), [next(f'more_{i}' for i in range(99) if all(r[0] != f'more_{i}' for r in rows)), 0])
    elif how == 'drop':
        spare = [r for r in rows if r[0] not in ('work', 'name')]
        if not spare:
            return None
        rows.remove(rng.choice(spare))
        s['job base'] = min(s['job base'], len(rows) - 1)
    elif how == 'move':
        i, j = rng.sample(range(len(rows)), 2)
        rows[i], rows[j] = rows[j], rows[i]
    elif how == 'body':
        rng.choice(rows)[1] += 1
    else:
        s['job base'] = rng.randint(1, len(rows) - 1)
    return how


def change_inner(rng, rows):
    """A default, or a field that has one."""
    do = rng.choice(('default', 'default', 'add', 'drop', 'move', 'retype', 'pub'))
    row = rng.choice(rows)
    if do == 'default':
        row[2] = rng.choice(DEFAULTS[row[1]])
    elif do == 'add':
        kind = rng.choice(list(DEFAULTS))
        rows.insert(rng.randint(0, len(rows)), [next(f'i{i}' for i in range(99) if all(r[0] != f'i{i}' for r in rows)), kind, rng.choice(DEFAULTS[kind]), rng.choice(('', 'pub '))])
    elif do == 'drop' and len(rows) > 1:
        rows.remove(row)
    elif do == 'retype':
        row[1] = rng.choice(list(DEFAULTS))
        row[2] = rng.choice(DEFAULTS[row[1]])
    elif do == 'pub':
        row[3] = '' if row[3] else 'pub '
    else:
        rng.shuffle(rows)
    return f'inner {do}'


def change_walked(rng, s):
    how = rng.choice(('names', 'names', 'tagged', 'page', 'page', 'reads', 'reads', 'reads', 'touches', 'touches', 'touches', 'start', 'inner', 'inner', 'inner'))
    if how == 'start':
        s[how] += rng.randint(1, 5)
        return how
    if how == 'touches':
        one = rng.randrange(len(TOUCHES))
        s[how].remove(one) if one in s[how] else s[how].insert(rng.randint(0, len(s[how])), one)
        return f'touches {one}'
    if how == 'inner':
        return change_inner(rng, s[how])
    if how in ('names', 'reads'):
        one = rng.choice(('d', 'keys', 'seen', 'index', 'value', 'slot_0', 's', 'key')) if how == 'names' else rng.randrange(len(READS)) + rng.choice((0, 100))
        s[how].remove(one) if one in s[how] else s[how].insert(rng.randint(0, len(s[how])), one)
        return f'{how} {one}'
    rows = s[how]
    fixed = ('Cash', 'items')
    kinds = ('String', 'u32', '?u32', 'Unit', 'List<Unit>', None) if how == 'tagged' else ('u32', '?u32', '?Unit', 'List<Unit>')
    free = [row for row in rows if row[0] not in fixed]
    do = rng.choice(('add', 'drop', 'move', 'retype'))
    if do == 'add':
        rows.insert(rng.randint(0, len(rows)), [next(n for n in (f'{"V" if how == "tagged" else "p"}{i}' for i in range(99)) if all(r[0] != n for r in rows)), rng.choice(kinds)])
    elif do == 'drop' and free:
        rows.remove(rng.choice(free))
    elif do == 'move' and len(rows) > 1:
        rng.shuffle(rows)
    elif free:
        rng.choice(free)[1] = rng.choice(kinds)
    return f'{how} {do}'


def change_pointed(rng, s):
    key, of = rng.choice((('signature', 5), ('signature', 5), ('spawns', 2), ('threads', 2)))
    s[key] = (not s[key]) if key == 'threads' else (s[key] + rng.randint(1, of - 1)) % of
    return key


def change_generic(rng, s):
    name = rng.choice([*GEN, 'Refused', 'Crate', 'Crate'])
    if name == 'Refused':
        s['refused'] = (s['refused'] + 1) % 3
    elif name == 'Crate':
        if rng.random() < 0.3:
            s['crate order'] ^= 1
        elif len(s['Crate']) > 1 and rng.random() < 0.5:
            s['Crate'].pop(rng.randrange(len(s['Crate'])))
        else:
            s['Crate'].insert(rng.randint(0, len(s['Crate'])), [next(f'x{i}' for i in range(99) if all(r[0] != f'x{i}' for r in s['Crate'])), rng.choice(PLAIN[:8])])
    else:
        s['gen'][name] = (s['gen'][name] + 1) % len(GEN[name][1])
    return name


def change_lines(rng, s):
    path = rng.choice(sorted(texts(s)))
    if rng.random() < 0.4:
        s['lines'][path] = (s['lines'].get(path, 0) + 1) % 4
        return f'at the top of {path}'
    rows = s['above'].setdefault(path, {})
    k = rng.randint(0, 5)
    rows[k] = (rows.get(k, 0) + 1) % 3
    return f'in {path}'


def bump(key, by=1, of=None):
    def run(rng, s):
        s[key] = (s[key] + rng.randint(1, by)) % of if of else s[key] + rng.randint(1, by)
        return ''
    return run


def change_inlined(rng, s):
    key, of = rng.choice((('plus', 4), ('inner plus', 9), ('size', 9), ('grow', 9)))
    s[key] = (s[key] + 1) % of
    return key


def change_spares(rng, s):
    i = rng.randrange(10)
    if i in s['spares']:
        s['spares'].remove(i)
    else:
        s['spares'].insert(rng.randint(0, len(s['spares'])), i)
    return str(i)


def change_c(rng, s):
    if not s['c']:
        return None
    key, of = rng.choice((('limit', 99), ('c fields', None), ('c body', 99), ('c more', 3), ('c loose', 3), ('callback', 99), ('mark', 3)))
    s[key] = rng.randint(1, 4) if of is None else (s[key] + 1) % of
    return key


def change_function(rng, s):
    path = rng.choice(sorted(p for p in texts(s) if p != 'main.kova'))
    s['edited'][path] = s['edited'].get(path, 0) + 1
    return path


def change_implementers(rng, s):
    """The first or the last of an interface's, or one before or after the others."""
    key, one = rng.choice((('lone', rng.choice(('Alpha', 'Beta', 'Echo'))), ('jobs', rng.randrange(4))))
    s[key].remove(one) if one in s[key] else s[key].insert(rng.randint(0, len(s[key])), one)
    return f'{one} is {"" if one in s[key] else "not "}one of {key}'


def change_wire(rng, s):
    if rng.random() < 0.3:
        s['hand'] = None if s['hand'] is not None and rng.random() < 0.5 else (s['hand'] or 0) + 1
        return 'written by hand'
    rows = s['wire']
    how = rng.choice(('add', 'drop', 'key', 'retype', 'move', 'variant'))
    kinds = ('u32', 'u16', 'u64', 'i64', 'bool', 'String', '?u32', '?String', 'List<u32>', 'Unit', 'Stamp', 'List<Stamp>')
    if how == 'add':
        rows.insert(rng.randint(0, len(rows)), [next(f'w{i}' for i in range(99) if all(r[0] != f'w{i}' for r in rows)), rng.choice(kinds), f'k{rng.randint(0, 999999)}'])
    elif how == 'drop' and len(rows) > 1:
        rows.remove(rng.choice([row for row in rows if row[0] != 'name']))
    elif how == 'key':
        rng.choice(rows)[2] = f'key{rng.randint(0, 999999)}'
    elif how == 'retype' and len(rows) > 1:
        rng.choice([row for row in rows if row[0] != 'name'])[1] = rng.choice(kinds)
    elif how == 'move':
        rng.shuffle(rows)
    else:
        s['wire written'] += 1
    return how


def change_places(rng, s):
    """A function goes to another file of its module, a file gets another name, a head goes over several lines."""
    how = rng.choice(('move', 'move', 'rename', 'head', 'head'))
    paths = sorted(p for p in texts(s) if p.partition('/')[0] in MODULES)
    if how == 'head':
        path = rng.choice(paths)
        s['inside'][path] = [*s['inside'].get(path, []), rng.randint(0, 5)][-2:]
        return f'a head in {path}'
    if how == 'rename':
        path = rng.choice(paths)
        if path in s['renamed']:
            del s['renamed'][path]
        else:
            s['renamed'][path] = path.replace('/', rng.choice(('/a_', '/z_')))
        return f'{path} has another name'
    path = rng.choice([p for p in paths if p.partition('/')[0] in ('leaf', 'gen', 'mid', 'low')])
    if path in s['moved']:
        del s['moved'][path]
        return f'{path} has its function back'
    s['moved'][path] = (rng.choice([p for p in paths if p != path and p.partition('/')[0] == path.partition('/')[0]]), rng.choice(('function', 'type')))
    return f'a {s["moved"][path][1]} of {path} is in {s["moved"][path][0]}'


CHANGES = {
    'fields': (change_fields, 10), 'variants': (change_variants, 5), 'a hook': (change_hook, 8), 'the interface': (change_job, 4), 'a generic': (change_generic, 6), 'lines': (change_lines, 6),
    'what is inlined': (change_inlined, 5), 'what is reached': (change_spares, 5), 'a length': (bump('extra', 2, 6), 2), 'a length behind it': (bump('base', 2, 5), 2), 'a constant': (bump('step', 3), 2), 'where it panics': (bump('trap', 6, 7), 3),
    'what is given': (bump('given', 1, 2), 1), 'C': (change_c, 4), 'the manifest': (bump('version'), 1), 'a setting': (bump('setting', 3, 4), 1), 'a pointer': (change_pointed, 4), 'what is walked': (change_walked, 14), 'implementers': (change_implementers, 5), 'JSON': (change_wire, 4), 'a head': (bump('signed', 31, 32), 3), 'a number': (bump('number', 4, 5), 2), 'a stream': (bump('sink'), 2), 'places': (change_places, 7), 'exports': (lambda rng, s: bump('exports')(rng, s) if s['library'] else None, 3),
    'another function': (change_function, 2),
}


def broken(rng, state):
    """The state with an error in one file."""
    return state | {'wrong': rng.choice(sorted(p for p in texts(state) if '/' in p))}

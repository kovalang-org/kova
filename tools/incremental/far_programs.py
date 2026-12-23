"""Programs for the lanes of a check by the index: the edit is two steps away from who must hear of it.

`use.kova` names what `mid.kova` declares, and that names what is edited in `decl.kova`. So nothing in
`use.kova` has the name of what changed."""
from index_programs import trap

MID = 'src/mid.kova'
KIND = 'enum Kind {\n    Empty,\n    Full {\n        item: Item,\n    },\n}\n\nstruct Holder {\n    n: u32,\n    kind: Kind = Kind.Empty,\n}\n'
ITEM = 'struct Item {\n    n: u32,\n}\n'
LIST = 'struct Item {\n    n: List<u32>,\n}\n'
HOLD = 'struct Holder {\n    item: Item,\n}\n'
TO_LIST = ('it gets a list', [('    n: u32,\n', '    n: List<u32>,\n')])
TO_PLAIN = ('its list becomes a number', [('    n: List<u32>,\n', '    n: u32,\n')])

# What uses a name of `std` is there before the edit, so that the edit adds no import.
WITH_POINTER = 'import std::ptr\n\n' + ITEM + '\nfn read(p: Ptr<u8>) u8 {\n    return ptr::read(p)\n}\n'
TO_POINTER = ('it gets a pointer', [('    n: u32,\n', '    n: u32,\n    raw: Ptr<u8>,\n')])
WITH_LOCK = 'import std\n\n' + ITEM + '\nfn give(m: own std::Mutex<u32>) std::Mutex<u32> {\n    return m\n}\n'
TO_LOCK = ('it gets a lock', [('    n: u32,\n', '    n: std::Mutex<u32>,\n')])
OTHER = 'struct Other {\n    n: u32,\n}\n'


def far(name, use, mid, decl, *tries, more=None):
    return trap(name, use, decl, *tries, more={MID: mid} | (more or {}))


def constants():
    """A constant holds plain data alone."""
    spot = 'const SPOT: Holder = Holder{ n: 1, .. }\n'
    yield far('constant', spot, KIND, ITEM, (*TO_LIST, 'constant-type'))
    yield far('constant, a clock', spot, KIND, 'import std\n\n' + ITEM + '\nfn at(t: std::Instant) std::Instant {\n    return t\n}\n', ('it gets a point in time', [('    n: u32,\n', '    n: std::Instant,\n')], 'constant-type'))
    yield far('constant, a clock for an enum', 'const TOP: Holder = Holder.Empty\n', 'enum Holder {\n    Empty,\n    Full {\n        item: Item,\n    },\n}\n',
              'import std\n\nenum Tag {\n    One,\n    Two,\n}\n\nstruct Item {\n    n: Tag,\n}\n\nfn at(t: std::Instant) std::Instant {\n    return t\n}\n',
              ('it gets a point in time', [('    n: Tag,\n', '    n: std::Instant,\n')], 'constant-type'))
    yield far('constant, an array of it', 'const SPOTS: [2]Holder = [Holder{ n: 1, .. }, Holder{ n: 2, .. }]\n', KIND, ITEM, (*TO_LIST, 'constant-type'))
    yield far('constant used by a body', spot + '\nfn go() u32 {\n    return SPOT.n\n}\n', KIND, ITEM, (*TO_LIST, 'constant-type'))


def owned():
    """`own` is for what isn't plain data."""
    yield far('own parameter', 'fn go(n: u32, h: own Holder) ?Holder {\n    if n == 0 {\n        return null\n    }\n    return h\n}\n', HOLD, LIST, (*TO_PLAIN, 'own-plain'))
    yield far('own items', 'fn go(all: mut List<Holder>, h: own []Holder) {\n    all->append(own h)\n}\n', HOLD, LIST, (*TO_PLAIN, 'own-plain'))
    yield far('own in an interface', 'interface Sink {\n    fn (s: Self).put(h: own Holder) u32\n}\n', HOLD, LIST, (*TO_PLAIN, 'own-plain'))
    yield far("own in a field's function type", 'struct Job {\n    run: fn(own Holder) u32,\n}\n', HOLD, LIST, (*TO_PLAIN, 'own-plain'))
    yield far('own in an alias', 'type Run = fn(own Holder) u32\n', HOLD, LIST, (*TO_PLAIN, 'own-plain'))
    yield far("own in a parameter's function type", 'fn go(f: fn(own Holder) u32, h: own Holder) u32 {\n    return f(own h)\n}\n', HOLD, LIST, (*TO_PLAIN, 'own-plain'))


def threads():
    """What may go to another thread."""
    task = 'import std\n\ninterface Task extends std::AnyThread {\n    fn (t: Self).step() u32\n}\n\n'
    yield far('implements what extends AnyThread', task + 'struct Work implements Task {\n    h: Holder,\n}\n\nfn (_: Work).step() u32 {\n    return 1\n}\n', HOLD, WITH_POINTER, (*TO_POINTER, 'thread-bound'))
    yield far('names AnyThread', 'import std\nimport std::ptr\n\nstruct Mine implements std::AnyThread {\n    raw: Ptr<u8>,\n    h: Holder,\n}\n\nfn (m: Mine).first() u8 {\n    return ptr::read(m.raw)\n}\n', HOLD, WITH_POINTER, (*TO_POINTER, 'any-thread-field'))


def bounds():
    """A type that must meet an interface."""
    box = 'import std\n\nstruct Box1<T: {}> {{\n    item: T,\n}}\n\nstruct Outer {{\n    b: Box1<Holder>,\n}}\n'
    yield far('bound AnyThread in a field', box.format('std::AnyThread'), HOLD, WITH_POINTER, (*TO_POINTER, 'unmet-constraint'))
    yield far('bound Clone in a field', box.format('std::Clone'), HOLD, WITH_POINTER, (*TO_POINTER, 'unmet-constraint'))
    yield far('bound Clone in a field, a lock', box.format('std::Clone'), HOLD, WITH_LOCK, (*TO_LOCK, 'unmet-constraint'))
    yield far('bound Clone in a result', 'import std\n\nstruct Box1<T: std::Clone> {\n    item: T,\n}\n\nfn go(b: own Box1<Holder>) Box1<Holder> {\n    return b\n}\n', HOLD, WITH_LOCK.replace('n: u32,', 'n: List<u32>,'), ('it gets a lock', [('    n: List<u32>,\n', '    n: std::Mutex<u32>,\n')], 'unmet-constraint'))


def defaults():
    """Values written outside of any body."""
    dflt = 'struct Holder {\n    item: Item = Item{ .. },\n}\n'
    dit = 'struct Item {\n    n: u32 = 1,\n}\n'
    yield far('default of a default', 'struct Top {\n    h: Holder = Holder{ .. },\n}\n\nfn go() Top {\n    return Top{ .. }\n}\n', dflt, dit, ('no default any more', [(' = 1', '')], 'missing-field'), ('its default is a list', [('n: u32 = 1', 'n: List<u32> = List<u32>.new()')], ()))
    yield far('constant of defaults', 'const TOP: Holder = Holder{ .. }\n', dflt, dit, ('no default any more', [(' = 1', '')], 'missing-field'))
    gone = ('no default any more', [(' = 1', '')], 'missing-field')
    more = ('one more field', [('    n: u32 = 1,\n', '    n: u32 = 1,\n    m: u32,\n')], 'missing-field')
    yield far('literal of defaults in a constant', 'const TOP: Item = Item{ .. }\n', OTHER, dit, more, gone)
    yield far("variant in a field's default", 'struct Top {\n    k: Kind = Kind.Red,\n}\n', OTHER, 'enum Kind {\n    Blue,\n    Red,\n}\n', ('it goes', [('    Red,\n', '    Rad,\n')], 'unknown-variant'))
    yield far('variant in a constant', 'const TOP: Kind = Kind.Red\n', OTHER, 'enum Kind {\n    Blue,\n    Red,\n}\n', ('it goes', [('    Red,\n', '    Rad,\n')], 'unknown-variant'))
    yield far('constant in a default', 'struct Top {\n    k: u8 = MOST,\n}\n', OTHER, 'const MOST: u8 = 3\n', ('other type', [('u8 = 3', 'u32 = 300')], 'type-mismatch'))


def senders():
    """A receiver, and who holds a sender to it."""
    item = 'import std\n\nstruct Item {\n    out: std::Sender<u8>,\n}\n\nfn make_item() Item {\n    let ch = std::Channel<u8>.new(1)\n    return Item{ out: ch.sender.clone() }\n}\n'
    mid = 'struct Holder {\n    n: u32,\n    item: Item,\n}\n\nfn make_holder() Holder {\n    return Holder{ n: 0, item: make_item() }\n}\n\nfn (h: mut Holder)->touch(x: u32) {\n    h.n += x\n}\n'
    body = 'import std\n\nfn go(cpu: std::Cpu) u32 {\n    let ch = std::Channel<u32>.new(1)\n    (own ch.sender).close()\n    var h = make_holder()\n    var n: u32 = 0\n    for let x = ch.receiver.receive(cpu) {\n        n += x\n        h->touch(x)\n    }\n    return n\n}\n'
    yield far('which sender', body, mid, item, ('it sends another type', [('Sender<u8>', 'Sender<u32>'), ('Channel<u8>', 'Channel<u32>')], 'receive-holds-sender'))


def c_types():
    """A type of C in a field."""
    for what, was in (('plain', '    n: u32,\n    m: u32,\n'), ('with a list', '    n: List<u32>,\n    m: u32,\n')):
        it = 'import c\n\nstruct Item {\n' + was + '}\n\nfn size_of_it() usize {\n    let n: c::size_t = 1\n    return usize(n)\n}\n'
        cto = ('a C type', [('    m: u32,\n', '    m: c::size_t,\n')])
        head = {'src/c.h': '#include <stddef.h>\n', 'c.h': '#include <stddef.h>\n'}
        if what != 'plain':  # which copies without `clone`
            yield far(f'cloned, {what}', 'fn (h: Holder).twin() Holder {\n    return h.clone()\n}\n', HOLD, it, (*cto, 'no-clone'), more=head)
        yield far(f'cloned items, {what}', 'fn twin(all: []Holder) List<Holder> {\n    return all.clone()\n}\n', HOLD, it, (*cto, 'unmet-constraint'), more=head)
        if what == 'plain':
            yield far('copied out, plain', 'struct Two {\n    a: Holder,\n}\n\nfn (t: Two).first() Holder {\n    return t.a\n}\n', HOLD, it, (*cto, 'move-field'), more=head)


def parameters():
    """Types with parameters."""
    low = 'struct Low<T> {\n    a: T,\n    n: u32,\n}\n'
    hol = 'struct Holder<T> {\n    low: Low<T>,\n}\n'
    g = ('its number becomes a list', [('    n: u32,\n', '    n: List<u32>,\n')])
    two = 'struct Two {\n    h: Holder<u32>,\n}\n\nfn (t: Two).first() Holder<u32> {\n    return t.h\n}\n'
    yield far('parameter, moved', two, hol, low, (*g, 'move-field'))
    yield far('parameter, a result', 'fn go(_: u32, h: Holder<u32>) Holder<u32> {\n    return h\n}\n', hol, low, (*g, 'move-parameter'))
    yield far('parameter, shown', 'fn go(_: u32, h: Holder<u32>) String {\n    return "${h}"\n}\n', hol, 'import std\n\n' + low + '\nfn give(m: own std::Mutex<u32>) std::Mutex<u32> {\n    return m\n}\n', ('a lock', [('    n: u32,\n', '    n: std::Mutex<u32>,\n')], 'format-mutex'))
    bound = 'import std\n\nstruct Low<T: std::Clone> {\n    a: T,\n}\n'
    yield far('parameter, its bound', 'fn (h: Low<T>).twin() T {\n    return h.a.clone()\n}\n', 'import std\n\nstruct Holder<T: std::Clone> {\n    low: Low<T>,\n}\n', bound, ('goes', [('<T: std::Clone>', '<T>')], 'unmet-constraint'))
    yield far('parameter, spawned', 'import std\n\nstruct Two {\n    h: Holder<u32>,\n}\n\nfn (_: Two).one() u32 {\n    return 1\n}\n\nfn (t: Two).go(io: std::Io) u32 {\n    let n: u32\n    taskgroup (io) {\n        n = spawn t.one()\n    }\n    return n\n}\n', hol, 'import std::ptr\n\n' + low + '\nfn read(p: Ptr<u8>) u8 {\n    return ptr::read(p)\n}\n', ('a pointer', [('    n: u32,\n', '    n: Ptr<u8>,\n')], 'thread-bound'))


def generics():
    """By way of a function with parameters."""
    yield far('generic, plain in one instance', 'import std\n\nfn go(_: u32, h: Holder) Holder {\n    return first(h)\n}\n\nfn first<T: std::Clone>(x: T) T {\n    return x.clone()\n}\n', HOLD, WITH_LOCK, (*TO_LOCK, 'unmet-constraint'))


def rings():
    """A type that holds itself."""
    yield far('ring of three', 'struct Top {\n    h: ?Holder,\n}\n', HOLD, ITEM, ('it holds the first', [('    n: u32,\n', '    n: u32,\n    top: Top,\n')], 'recursive-type'))


def addresses():
    """The address of a C function is plain data that any thread may have, and a raw pointer is neither."""
    owner = 'import std\n\nstruct Owner implements std::Cleanup {\n    n: i32,\n}\n\nfn (o: mut Owner)->cleanup() {\n    o.n = 0\n}\n\n' \
        'struct Holder {\n    owner: Owner,\n    f: fn(i32) i32,\n    item: Item,\n}\n'
    need = 'import std\n\nfn need<T: std::AnyThread>(_: T, _: T) u32 {\n    return 1\n}\n\nfn (h: Holder).go(o: Holder) u32 {\n    return need(h, o)\n}\n'
    item = WITH_POINTER.replace('n: u32', 'f: ?fn(i32) i32')
    yield far('holds functions', need, owner, item, ('one is of C', [('    f: ?fn', '    f: ?export fn')], ()), ('one is a pointer', [('    f: ?fn(i32) i32', '    f: ?Ptr<u8>')], 'unmet-constraint'))


def traps():
    for made in (constants, owned, threads, bounds, defaults, senders, c_types, addresses, parameters, generics, rings):
        yield from made()

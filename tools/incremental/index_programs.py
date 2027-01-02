"""Programs for reuse.py that try to get a wrong result past a check that leaves bodies out.

Such a check asks which bodies a changed declaration can touch: by the names in their text, the functions they use, and
what a type tells of itself without a name (whether it copies, needs cleanup, may cross threads, and so on). Each
program here has a body that nobody edits, and an edit elsewhere whose effect on it is hard to see. Before the edit the
program says nothing, or the body would be checked again for that alone (`quiet` is false where an error elsewhere hides
what is sought); after it, a clean check must say `says`. A program that says something else shows nothing, and fails.

`same_places` marks an edit that moves nothing: what follows it lies where it lay, so no place gives it away.
"""
from dataclasses import dataclass, field
import re

MANIFEST = 'name = "app"\nversion = "0.1.0"\n'
USE, DECL, LOW = 'src/use.kova', 'src/decl.kova', 'src/low/low.kova'


@dataclass
class Try:
    """An edit: what it does, the replacements that make it, and the codes that a clean check then gives."""
    name: str
    changes: list  # (path, old, new); old None: the whole file is `new`; new None: the file goes
    says: tuple = ()
    same_places: bool = False
    sliced: bool = False  # it may not be a reason to check everything
    silent: bool = False  # nothing is said, and only the edited body may be checked again


@dataclass
class Trap:
    name: str
    files: dict
    tries: list = field(default_factory=list)
    quiet: bool = True  # nothing is said before the edit


def public(text):
    """Nothing is unused in a library whose declarations are all public."""
    return re.sub(r'^(fn|struct|enum|const|interface|type|iterator) ', r'pub \1 ', text, flags=re.M)


def trap(name, use, decl, *tries, low=False, more=None, quiet=True):
    """A body in one file and what it rests on in another, of the same module or of `low`."""
    place = LOW if low else DECL
    files = {'kova.toml': MANIFEST, USE: public(use), place: public(decl)} | {k: public(v) for k, v in (more or {}).items()}
    made = []
    for what, changes, says, *marks in tries:
        changes = [(place, *c) if len(c) == 2 else c for c in changes]
        made.append(Try(what, changes, (says,) if isinstance(says, str) else says, 'same places' in marks, 'silent' in marks))
    return Trap(name, files, made, quiet)


ITEM = 'struct Item {\n    n: u32,\n}\n\n'
HOLDER = 'struct Holder {\n    item: Item,\n}\n'
IN_ITEM = '    n: u32,\n'


def nature():
    """What a body learns of a type without writing one of its members' names."""
    go = 'fn (p: Holder).go() '
    yield trap('moved', go + 'usize {\n    var a = p.item\n    a.n += 1\n    return usize(a.n)\n}\n', ITEM + HOLDER,
               ('a plain type gets an owner', [(IN_ITEM, IN_ITEM + '    names: List<String> = List<String>.new(),\n')], 'move-field'))
    yield trap('moved, two types down', go + 'usize {\n    var a = p.item\n    a.n += 1\n    return usize(a.n)\n}\n',
               'struct Deep {\n    k: u32 = 0,\n}\n\nstruct Item {\n    n: u32,\n    deep: Deep = Deep{ .. },\n}\n\n' + HOLDER,
               ('a type in it gets an owner', [('    k: u32 = 0,\n', '    k: u32 = 0,\n    names: List<String> = List<String>.new(),\n')],
                'move-field'))
    yield trap('copied', go + 'Item {\n    return p.item.clone()\n}\n',
               'struct Item {\n    n: List<u32>,\n}\n\n' + HOLDER,
               ('an owner becomes plain data', [('List<u32>', '[8]u32')], 'copy-word'))
    yield trap('equality', 'fn (p: Holder).go(q: Holder) bool {\n    return p.item == q.item\n}\n',
               'import std\n\nstruct Item implements std::Equality {\n    n: u32,\n}\n\n' + HOLDER,
               ('equality goes', [('import std\n\n', ''), (' implements std::Equality', '')], 'operand-type'))
    yield trap('operator', go + 'u32 {\n    let s = p.item + p.item\n    return s.n\n}\n',
               ITEM + 'fn (a: Item) + (b: Item) Item {\n    return Item{ n: a.n + b.n }\n}\n\n' + HOLDER,
               ('an operator goes', [('pub fn (a: Item) + (b: Item) Item {\n    return Item{ n: a.n + b.n }\n}\n\n', '')], 'operand-type'))
    plus = 'fn (a: Item) + (b: Item) Item {\n    return Item{ n: a.n + b.n }\n}\n'
    two = ITEM + 'struct Factor {\n    n: u32,\n}\n\nfn (a: Item) * (b: Factor) Item {\n    return Item{ n: a.n * b.n }\n}\n\n' \
        'struct Holder {\n    item: Item,\n    by: Factor,\n}\n'
    gives = ('(b: Factor) Item {\n    return Item{', '(b: Factor) Factor {\n    return Factor{')
    yield trap('operator, of two types', go + 'Item {\n    return p.item * p.by\n}\n', two,
               ('its operands change places', [('(a: Item) * (b: Factor)', '(a: Factor) * (b: Item)')], 'operand-type'),
               ('it gives another type', [gives], 'type-mismatch'),
               ('that, and its type gets a field', [gives, (ITEM.strip(), ITEM.strip().replace(IN_ITEM, IN_ITEM + '    k: u32 = 0,\n'))], 'type-mismatch'))
    yield trap('operator, twice', plus, ITEM + HOLDER,
               ('the same one again', [(HOLDER.strip(), HOLDER.strip() + '\n\npub ' + plus.strip())], 'duplicate-operator'))
    yield trap('shown', go + 'String {\n    return "${p.item}"\n}\n', ITEM + HOLDER,
               ('a field that can\'t be shown', [('pub struct Item', 'import std\n\npub struct Item'),
                                                 (IN_ITEM, IN_ITEM + '    f: ?std::Mutex<u32> = null,\n')], 'format-mutex'))
    yield trap('generic', go + 'bool {\n    return same(p.item, p.item)\n}\n',
               'import std\n\nstruct Item implements std::Equality {\n    n: u32,\n}\n\n' + HOLDER
               + '\nfn same<T: std::Equality>(a: T, b: T) bool {\n    return a == b\n}\n',
               ('what a generic function asks goes', [(' implements std::Equality', '')], 'unmet-constraint'))
    yield trap('library generic', go + 'bool {\n    return p.items.contains(p.items[0])\n}\n',
               'import std\n\nstruct Item implements std::Equality {\n    n: u32,\n}\n\nstruct Holder {\n    items: List<Item>,\n}\n',
               ('what a function of the library asks goes', [('import std\n\n', ''), (' implements std::Equality', '')], 'unmet-constraint'))
    yield trap('cloned items', go + 'usize {\n    let all: List<Item> = p.items.clone()\n    return all.len()\n}\n',
               'import std\n\n' + ITEM + 'struct Holder {\n    items: List<Item>,\n}\n\nfn when(d: std::Duration) std::Duration {\n    return d\n}\n',
               ('an item gets a cleanup', [('pub struct Item {\n    n: u32,\n}\n', 'pub struct Item implements std::Cleanup {\n    n: u32,\n}\n\n'
                                            'pub fn (i: mut Item)->cleanup() {\n    i.n = 0\n}\n')], 'no-clone'))
    yield trap('conditional', go + 'bool {\n    return same(p.left, p.left)\n}\n',
               'import std\n\nstruct Item implements std::Equality {\n    n: u32,\n}\n\n'
               'struct Left<T> implements std::Equality if T: std::Equality {\n    inner: T,\n}\n\n'
               'struct Holder {\n    left: Left<Item>,\n}\n\nfn same<T: std::Equality>(a: T, b: T) bool {\n    return a == b\n}\n',
               ('what a type has only if its argument does', [('pub struct Item implements std::Equality', 'pub struct Item')], 'unmet-constraint'))
    yield trap('across tasks', 'import std\n\nfn (p: Holder).go(io: std::Io) u32 {\n    let n: u32\n    taskgroup (io) {\n'
               '        n = spawn p.item.read()\n    }\n    return n\n}\n',
               ITEM + 'fn (i: Item).read() u32 {\n    return i.n\n}\n\n' + HOLDER,
               ('a field that may not cross threads', [(IN_ITEM, IN_ITEM + '    p: ?Ptr<u8> = null,\n')], 'thread-bound'))
    yield trap('taken', 'fn (i: own Item).go() u32 {\n    return 1\n}\n',
               'import std\n\nstruct Part implements std::Cleanup {\n    n: u32,\n}\n\nfn (p: mut Part)->cleanup() {\n    p.n = 0\n}\n\n'
               'struct Item {\n    part: Part,\n    name: String,\n}\n',
               ('what was taken for its cleanup has none', [('import std\n\n', ''), (' implements std::Cleanup', ''),
                                                            ('pub fn (p: mut Part)->cleanup() {\n    p.n = 0\n}\n\n', '')], 'unused-own'))
    # A record that holds only what a view may copy is itself returned as a view.
    viewed = 'fn (h: Holder).wrapped() Wrap in h {\n    return Wrap{ item: h.item }\n}\n'
    yield trap('viewed', viewed, 'struct Item {\n    name: String,\n}\n\nstruct Holder {\n    item: Item,\n}\n\nstruct Wrap {\n    item: Item,\n}\n',
               ('a record of text gets a list', [('    name: String,\n', '    name: String,\n    all: List<String> = List<String>.new(),\n')], 'cannot-check'))
    chain = ''.join(f'struct Link{i} {{\n    next: Link{i + 1},\n}}\n\n' for i in range(1, 15))
    yield trap('viewed, sixteen deep', viewed,
               'struct Item {\n    next: Link1,\n}\n\n' + chain + 'struct Link15 {\n    name: String,\n}\n\nstruct Holder {\n    item: Item,\n}\n\n'
               'struct Wrap {\n    item: Item,\n}\n',
               ('one record more in the last', [('pub struct Link15 {\n    name: String,\n}\n',
                                                 'pub struct Link15 {\n    next: Link16,\n}\n\npub struct Link16 {\n    name: String,\n}\n')], 'cannot-check'))
    # Whether what a loop reads holds the items that a writable loop around it got from a call.
    yield trap('read beside lent items', 'fn (h: mut Holder)->go(factor: u32) {\n    for i in mut h->row(0) {\n        for r in h.rules {\n'
               '            i.n = r.by * factor\n        }\n    }\n}\n',
               ITEM + 'struct Rule {\n    by: u32,\n}\n\nstruct Holder {\n    rows: List<List<Item>>,\n    rules: List<Rule>,\n}\n\n'
               '#also_mut\nfn (h: Holder).row(i: usize) List<Item> in h {\n    return h.rows[i]\n}\n',
               ('what is read gets such an item', [('    by: u32,\n', '    by: u32,\n    of: Item = Item{ n: 0 },\n')], 'loop-change'))
    # Something that only a type two or more away has, in a ring that comes back to the first.
    ring = 'import std\n\nstruct Aye {\n    n: u32,\n    all: List<Bee> = List<Bee>.new(),\n}\n\nstruct Bee {\n    back: ?List<Aye> = null,\n}\n\n' \
        'fn (a: Aye).size() u32 {\n    return a.n\n}\n\nstruct Holder {\n    item: Aye,\n    wait: std::Duration,\n}\n'
    back = '    back: ?List<Aye> = null,\n'
    mutex, pointer = ((back, back + f'    m: ?{what} = null,\n') for what in ('std::Mutex<u32>', 'Ptr<u8>'))
    yield trap('ring, shown', go + 'String {\n    return "${p.item}"\n}\n', ring, ('a mutex in the other type', [mutex], 'format-mutex'))
    yield trap('ring, cloned', go + 'u32 {\n    let c = p.item.clone()\n    return c.n\n}\n', ring,
               ('a mutex in the other type', [mutex], 'no-clone'))
    yield trap('ring, across tasks', 'import std\n\nfn (p: Holder).go(io: std::Io) u32 {\n    let n: u32\n    taskgroup (io) {\n'
               '        n = spawn p.item.size()\n    }\n    return n\n}\n', ring, ('a raw pointer in the other type', [pointer], 'thread-bound'))


GUARD = 'import std\n\nstruct Guard implements std::Cleanup {\n    n: u32,\n}\n\nfn (g: mut Guard)->cleanup() {\n    g.n = 0\n}\n\n' \
    'fn make() Guard {\n    return Guard{ n: 1 }\n}\n'


def sets():
    """Questions about all of a type's functions, fields or interfaces, whose answer has no name to go by."""
    hold = 'import app::low\n\nfn work() {}\n\nfn go() {\n    hold low::make() {\n        work()\n    }\n}\n'
    yield trap('held', hold, GUARD,
               ('the first function on a value', [('pub fn make()', 'pub fn (g: Guard).count() u32 {\n    return g.n\n}\n\npub fn make()')], 'hold-type'),
               ('the first public field', [(IN_ITEM, '    pub n: u32,\n')], 'hold-type'),
               ('an interface of the library', [('std::Cleanup {', 'std::Cleanup, std::Equality {')], 'hold-type'),
               ('no cleanup any more', [('import std\n\n', ''), (' implements std::Cleanup', '')], 'hold-type'),
               low=True)
    # A comment leaves the first method in its place, before the one in the unedited file.
    # Another receiver's method of the same name must not be needed to get that order right.
    first = 'src/low/a.kova'
    other = 'struct Other {\n    n: u32,\n}\n\nfn (o: Other).count() u32 {\n    return o.n\n}\n\n'
    yield trap('first method in a hold diagnostic', hold.replace('fn go()', other + 'fn (_: Other).go()'), GUARD,
               ('edit only the first file', [(first, '}\n', '}\n\n// End.\n')], 'hold-type'),
               low=True, quiet=False, more={first: 'fn (g: Guard).count() u32 {\n    return g.n\n}\n',
                                            'src/low/z.kova': 'fn (g: Guard).size() u32 {\n    return g.n\n}\n'})
    # An interface fixes the modes of a function that implements it, and neither names the other.
    sink = 'import app::low\n\nstruct Count implements low::Sink {\n    n: u32,\n}\n\n' \
        'fn (c: mut Count)->put(n: u32) u32 {\n    return c.n + n\n}\n\nfn (c: Count).keep(_: own String) u32 {\n    return c.n\n}\n\n' \
        'fn (c: Count).last() u32 {\n    return c.n\n}\n'
    yield trap('fixed by an interface', sink,
               'interface Sink {\n    fn (x: mut Self)->put(n: u32) u32\n    fn (x: Self).keep(s: own String) u32\n    fn (x: Self).last() u32\n}\n',
               ('it no longer asks for a `mut` function', [('    fn (x: mut Self)->put(n: u32) u32\n', '')], 'unchanged-mut'),
               ('it no longer asks for what takes an owner', [('    fn (x: Self).keep(s: own String) u32\n', '')], 'unused-own'),
               low=True)
    # The body is checked again for what it said, and what a slice leaves must have too that the interface asks for it now.
    asks = 'interface Sink {\n    fn (x: Self).last() u32\n}\n'
    yield trap('asked for from now on', sink.replace('fn (c: Count).keep(_: own String) u32 {\n    return c.n\n}\n\n', ''), asks,
               ('it asks for a `mut` function', [('last() u32\n', 'last() u32\n    fn (x: mut Self)->put(n: u32) u32\n')], ()),
               low=True, quiet=False)
    # What a type holds follows from the fields of an instance in it: a slice's index must have that too, where those are others
    # and the type is what it was to who has a value of it.
    other = 'struct One {\n    n: u32,\n}\n\nstruct Two {\n    n: u32,\n}\n\nstruct Crate<T> {\n    items: List<T>,\n    kind: One,\n}\n'
    yield trap('holds an instance', 'struct Outer {\n    crate: Crate<u16>,\n}\n\nfn (o: Outer).go() usize {\n    return o.crate.items.len()\n}\n', other,
               ('it holds another type', [('    kind: One,\n}\n', '    kind: Two,\n}\n\npub fn more(n: u32) u32 {\n    return n + 1\n}\n')], ()))
    # Whether a value may be passed is said by an interface that neither the body nor the value's type names.
    chain = 'interface Named {\n    fn (x: Self).name() String\n}\n\ninterface Middle extends Named {\n    fn (x: Self).mid() u32\n}\n\n' \
        'interface Widget extends Middle {\n    fn (x: Self).wide() u32\n}\n\nfn title(n: Named) String {\n    return "[${n.name()}]"\n}\n\n' \
        'fn both<T: Named>(a: T, b: T) String {\n    return "${a.name()}${b.name()}"\n}\n'
    button = 'import app::low\n\nstruct Button implements low::Widget {\n    n: u32,\n}\n\nfn (b: Button).name() String {\n    return "${b.n}"\n}\n\n' \
        'fn (b: Button).mid() u32 {\n    return b.n\n}\n\nfn (b: Button).wide() u32 {\n    return b.n\n}\n\nstruct Panel {\n    main: Button,\n}\n'
    for what, body in (('to an interface', '    return low::title(p.main)\n'), ('to a constraint', '    return low::both(p.main, p.main)\n')):
        yield trap(f'passed {what}', 'import app::low\n\nfn (p: Panel).go() String {\n' + body + '}\n', chain,
                   ('an interface two away extends another no more', [('pub interface Middle extends Named', 'pub interface Middle')],
                    'type-mismatch' if 'interface' in what else 'unmet-constraint'),
                   ('the intermediate interface is renamed', [('interface Middle', 'interface Other')],
                    ('unknown-interface', 'type-mismatch' if 'interface' in what else 'unmet-constraint')),
                   low=True, more={'src/button.kova': button})
    yield trap('passed on', 'import app::low\n\nfn go(w: low::Widget) String {\n    return low::title(w)\n}\n', chain,
               ('an interface two away extends another no more', [('pub interface Middle extends Named', 'pub interface Middle')], 'type-mismatch'),
               low=True)
    yield trap('overloaded', 'fn (p: Holder).go() u32 {\n    let s = p.item * 2\n    return s.n\n}\n',
               ITEM + 'fn (a: Item) * (b: u32) Item {\n    return Item{ n: a.n * b }\n}\n\n' + HOLDER,
               ('the operator takes another number', [('* (b: u32) Item {\n    return Item{ n: a.n * b }', '* (b: Item) Item {\n    return Item{ n: a.n * b.n }')],
                'operand-type'))


def reached():
    """A changed member whose type the body doesn't name, by each way a value of the type comes to it."""
    rename = ('the field gets another name', [('pub struct Item {\n    n: u32,\n}', 'pub struct Item {\n    m: u32,\n}')], 'unknown-field', 'same places')
    retype = ('the field gets another type', [('pub struct Item {\n    n: u32,\n}', 'pub struct Item {\n    n: i32,\n}')], 'type-mismatch', 'same places')
    both = (rename, retype)
    yield trap('by a field', 'fn (p: Holder).go() u32 {\n    return p.item.n\n}\n', ITEM + HOLDER, *both)
    yield trap('by an item', 'fn (p: Holder).go() u32 {\n    var s: u32 = 0\n    for x in p.items {\n        s += x.n\n    }\n    return s\n}\n',
               ITEM + 'struct Holder {\n    items: List<Item>,\n}\n', *both)
    yield trap('by a map', 'fn (p: Holder).go() u32 {\n    var s: u32 = 0\n    for e in p.items.entries() {\n        s += e.value.n\n    }\n    return s\n}\n',
               ITEM + 'struct Holder {\n    items: Map<String, Item>,\n}\n', *both)
    yield trap('by an interface', 'fn go(s: Source) u32 {\n    return s.get().n\n}\n',
               ITEM + 'interface Source {\n    fn (x: Self).get() Item\n}\n', *both)
    yield trap('by a function', 'fn go() u32 {\n    return item().n\n}\n', ITEM + 'fn item() Item {\n    return Item{ n: 1 }\n}\n',
               ('the field gets another name', [('struct Item {\n    n:', 'struct Item {\n    m:'), ('Item{ n: 1 }', 'Item{ m: 1 }')], 'unknown-field', 'same places'))
    yield trap('by a constant', 'fn go() u32 {\n    return TABLE_OF[1].n\n}\n', ITEM + 'const TABLE_OF: [2]Item = [Item{ n: 1 }, Item{ n: 2 }]\n',
               ('the field gets another type', retype[1], 'type-mismatch', 'same places'))
    yield trap('by a function value', 'fn (p: Holder).go() u32 {\n    let x = run(p.make)\n    return x.n\n}\n\nfn run<T>(f: fn() T) T {\n    return f()\n}\n',
               ITEM + 'struct Holder {\n    make: fn() Item,\n}\n', *both)
    yield trap('by an iterator', 'fn (p: Holder).go() u32 {\n    var s: u32 = 0\n    for x in p.each() {\n        s += x.n\n    }\n    return s\n}\n',
               ITEM + 'struct Holder {\n    items: List<Item>,\n}\n\niterator (p: Holder).each() Item {\n    for x in p.items {\n        yield x\n    }\n}\n', *both)
    yield trap('by an operator and a function', 'fn (p: Holder).go() u32 {\n    return (p.left + p.left).item().n\n}\n',
               ITEM + 'struct Left {\n    k: u32,\n}\n\nfn (a: Left) + (b: Left) Left {\n    return Left{ k: a.k + b.k }\n}\n\n'
               'fn (x: Left).item() Item {\n    return Item{ n: x.k }\n}\n\nstruct Holder {\n    left: Left,\n}\n',
               ('the field gets another name', [('struct Item {\n    n:', 'struct Item {\n    m:'), ('Item{ n:', 'Item{ m:')], 'unknown-field', 'same places'))
    yield trap('by an alias', 'fn (p: Holder).go() u32 {\n    return p.item.n\n}\n',
               ITEM + 'type Nick = Item\n\ntype Second = Nick\n\nstruct Holder {\n    item: Second,\n}\n', *both)
    yield trap('by a parameter\'s mode', 'fn (p: Holder).go() u32 {\n    return p.item.take()\n}\n',
               ITEM + 'fn (i: Item).take() u32 {\n    return i.n\n}\n\n' + HOLDER,
               ('a function changes its value', [('(i: Item).take() u32 {\n', '(i: mut Item)->take() u32 {\n    i.n += 1\n')], 'missing-arrow'))
    # What the body writes, in every place where a scan of the text could lose it.
    texts = {'after `//` in a string': '"http://${p.item.n}"', 'after a quote as a character': '"${p.mark == \'"\'} ${p.item.n}"',
             'in a string in a string': '"${"a ${p.item.n}"}"', 'after an escaped one': '"\\${ ${p.item.n}"',
             'in a fence': '"""\n        one ${p.item.n}\n        """', 'after a raw string': '"${r"\\".len()} ${p.item.n}"',
             'after a raw one with marks': '"${r#"a"b"#.len()} ${p.item.n}"'}
    for what, text in texts.items():
        yield trap(f'written {what}', 'fn (p: Holder).go() String {\n    return ' + text + '\n}\n',
                   ITEM + 'struct Holder {\n    item: Item,\n    mark: u8,\n}\n', rename)


def one_last_name():
    """A file imports another module of the same last name: what it says by that name reads as it did, and is of other types."""
    wire = 'pub interface Parse {\n    fn Self.parse(text: String) Self\n}\n'
    item = 'import app::wire\n\npub struct Item implements wire::Parse {\n    pub n: u32,\n}\n\npub fn Item.parse(text: String) Item {\n    return Item{ n: u32(text.len()) }\n}\n'
    use = 'import app::wire\n\npub struct Page<T: wire::Parse> {\n    item: T,\n}\n\npub fn go() u32 {\n    return Page<Item>{ item: Item.parse("a") }.item.n\n}\n'
    yield Trap('an interface of the same name', {'kova.toml': MANIFEST, 'src/wire/wire.kova': wire, 'src/new/wire/wire.kova': wire, DECL: item, USE: use},
               [Try('it implements that of the other module', [(DECL, 'import app::wire', 'import app::new::wire')], ('unmet-constraint',))])


def halves():
    """An error in the text of a pair is said of one half; who calls the other reaches it too."""
    use = 'fn (h: mut Holder)->go() {\n    let one = mut h->at(0)\n    one.* = 1\n}\n'
    decl = 'struct Holder {\n    all: List<u32>,\n}\n\n#also_mut\nfn (h: Holder).at(i: usize) u32 in h {\n    return h.all[i]\n}\n'
    test = {'src/use.test.kova': 'test "go" {\n    var h = Holder{ all: List<u32>.from([2]) }\n    h->go()\n}\n'}
    yield trap('a test reaches the other half', use, decl, ('its text gets an error', [('return h.all[i]', 'let one: u32 = "one"\n    return h.all[i] + one')], 'type-mismatch'), more=test)


def written():
    """Literals, patterns, and what a name leads to by way of an alias, a constant or an import."""
    # The first search needn't read the caller, which doesn't import low. The next must.
    yield trap('alias through another module', 'import app::middle\n\nfn go(n: middle::Value) u32 {\n    return n\n}\n',
               'type Number = u32\n', ('the underlying type changes', [('u32', 'i32')], 'type-mismatch'), low=True,
               more={'src/middle/middle.kova': 'import app::low\n\ntype Value = low::Number\n'})
    # Only the clean check sees the other call that loads the generic result of Map.new.
    yield trap('a constructor outside the slice', 'fn go() Value {\n    return Value{ n: 1 }\n}\n',
               ITEM + 'type Value = Item\n', ('the literal becomes private', [('Value = Item', 'Value = Map<String, u32>')], 'private-field'),
               more={'src/aside.kova': 'fn aside() Map<String, u32> {\n    return Map<String, u32>.new()\n}\n'})
    point = 'struct Point {\n    x: u32,\n    y: u32,\n}\n'
    first = '    x: u32,\n    y: u32,\n'
    yield trap('literal', 'fn go() u32 {\n    let p = Point{ x: 1, y: 2 }\n    return p.x + p.y\n}\n', point,
               ('fields trade places', [(first, '    y: u32,\n    x: u32,\n')], 'field-order', 'same places'),
               ('one more field', [(first, first + '    z: u32,\n')], 'missing-field'))
    yield trap('literal of an alias', 'fn go() u32 {\n    let p = Nick{ x: 1, y: 2 }\n    return p.x + p.y\n}\n\ntype Nick = Point\n', point,
               ('fields trade places', [(first, '    y: u32,\n    x: u32,\n')], 'field-order', 'same places'),
               ('one more field', [(first, first + '    z: u32,\n')], 'missing-field'))
    yield trap('literal of an instance', 'fn go() u32 {\n    let p = Pair<u32>{ x: 1, y: 2 }\n    return p.x + p.y\n}\n',
               'struct Pair<T> {\n    x: T,\n    y: u32,\n}\n',
               ('one more field', [('    y: u32,\n', '    y: u32,\n    z: u32,\n')], 'missing-field'),
               ('fields trade places', [('    x: T,\n    y: u32,\n', '    y: u32,\n    x: T,\n')], 'field-order', 'same places'))
    # `Run` is in no word of the body: the literal, the member and the default lead to it by the alias alone.
    run = 'struct Run<T> {\n    start: u32 = 0,\n    count: u32 = 0,\n    kind: ?T = null,\n}\n'
    count, kind = '    count: u32 = 0,\n', '    kind: ?T = null,\n'
    yield trap('literal of an alias of an instance', 'fn go() u32 {\n    var r = NumRun{ .. }\n    r = NumRun{ start: 1, count: 2, .. }\n    return r.count\n}\n', run,
               ('one more field', [(count, count + '    more: u32,\n')], 'missing-field'),
               ('a field goes', [(count, '')], 'unknown-field'),
               ('a field gets another name', [(count, '    total: u32 = 0,\n')], 'unknown-field'),
               ('fields trade places', [('    start: u32 = 0,\n' + count, count + '    start: u32 = 0,\n')], 'field-order', 'same places'),
               ('the last field left out goes', [(kind, '')], 'redundant-defaults'),
               more={'src/num_run.kova': 'type NumRun = Run<u16>\n'})
    defaults = 'struct Opt {\n    a: u32 = 1,\n    b: u32 = 2,\n    c: u32,\n}\n'
    yield trap('literal with defaults', 'fn go() u32 {\n    let o = Opt{ a: 1, c: 3, .. }\n    return o.c\n}\n', defaults,
               ('a default goes', [('    b: u32 = 2,\n', '    b: u32,\n')], 'missing-field'),
               ('the last field left out goes', [('    b: u32 = 2,\n', '')], 'redundant-defaults'))
    kinds = 'enum Kind {\n    One,\n    Two,\n}\n\nstruct Box1 {\n    kind: Kind,\n}\n'
    yield trap('match', 'fn (p: Box1).go() u32 {\n    match p.kind {\n        Kind.One => return 1\n        Kind.Two => return 2\n    }\n}\n', kinds,
               ('one more variant', [('    Two,\n', '    Two,\n    Three,\n')], 'incomplete-match'),
               ('a variant gets another name', [('    Two,\n', '    Tow,\n')], 'unknown-variant', 'same places'))
    yield trap('match of anything', 'fn (p: Box1).go() u32 {\n    match p.kind {\n        _ => return 1\n    }\n}\n', kinds,
               ('one more variant', [('    Two,\n', '    Two,\n    Three,\n')], (), 'silent'),
               ('the enum becomes a struct', [('enum Kind {\n    One,\n    Two,\n}', 'struct Kind {\n    one: u32,\n}')], 'cannot-check'))
    yield trap('match with an alias', 'import app::low\n\ntype Grade = low::Level\n\nfn go(g: Grade) u32 {\n    match g {\n        Grade.Low => return 1\n'
               '        Grade.High => return 2\n    }\n}\n', 'enum Level {\n    Low,\n    High,\n}\n',
               ('one more variant', [('    Low,\n', '    Low,\n    Mid,\n')], 'incomplete-match'), low=True)
    buf = 'fn (p: Pack).go() u8 {\n    return p.buf[12]\n}\n'
    yield trap('length', buf, 'const N_ITEMS: usize = 16\n\nstruct Pack {\n    buf: [N_ITEMS]u8,\n}\n',
               ('a constant in the type of a field', [('= 16', '= 11')], 'index-range', 'same places'))
    yield trap('length, two constants away', buf,
               'const FEW_ITEMS: usize = 7\n\nconst N_ITEMS: usize = FEW_ITEMS * 2\n\nstruct Pack {\n    buf: [N_ITEMS]u8,\n}\n',
               ('the first constant', [('= 7', '= 6')], 'index-range', 'same places'))
    yield trap('length of a parameter', 'fn go() usize {\n    return size([1, 2, 3])\n}\n',
               'const N_ITEMS: usize = 3\n\nfn size(x: [N_ITEMS]u8) usize {\n    return x.len()\n}\n',
               ('its constant', [('= 3', '= 4')], 'array-length', 'same places'))
    yield trap('constant', 'fn go() u32 {\n    let a: [_]u32 = [1, 2, 3]\n    return a[OUTER_ONE]\n}\n',
               'const INNER_ONE: usize = 1\n\nconst OUTER_ONE: usize = INNER_ONE + 1\n',
               ('the constant it is made from', [('= 1\n', '= 7\n')], 'index-range', 'same places'))
    taken = 'import app::low\n\npub const TOP_ONE: low::Pack = low::Pack{ .. }\n\npub fn go() usize {\n    return TOP_ONE.n\n}\n'
    yield Trap('constant of defaults of another module', {'kova.toml': MANIFEST, USE: taken, LOW: 'const INNER_ONE: usize = 1\n\npub struct Pack {\n    pub n: usize = INNER_ONE,\n}\n'},
               [Try('the private constant of the default', [(LOW, '= 1\n', '= 7\n')], (), True)])
    yield trap('match on constants of another module', 'import app::low\n\nfn go(k: u8) u32 {\n    match k {\n        low::AA_ONE => return 1\n        low::BB_ONE => return 2\n        _ => return 3\n    }\n}\n',
               'const AA_ONE: u8 = 1\n\nconst BB_ONE: u8 = 2\n',
               ('they become equal', [('= 2', '= 1')], 'overlapping-arms', 'same places'),
               ('one is of another type', [('BB_ONE: u8 ', 'BB_ONE: u16 ')], 'type-mismatch'),
               ('one is private', [('pub const BB', 'const BB')], 'private'), low=True)
    small = 'type Small = u32\n\nstruct Pack {\n    n: Small,\n}\n\nfn size() Small {\n    return 1\n}\n'
    for what, body, value in (('a field', '(p: Pack).go()', 'p.n'), ('a result', 'go()', 'size()')):
        yield trap(f'alias in the type of {what}', f'fn {body} u32 {{\n    let x: u32 = {value}\n    return x\n}}\n', small,
                   ('it names another number', [('= u32', '= i32')], 'type-mismatch', 'same places'))
    name = 'fn go() u32 {\n    let brand = u32(3)\n    return brand\n}\n'
    yield trap('local', name, 'fn other() u32 {\n    return 1\n}\n',
               ('a function gets the name of a local', [('fn other', 'fn brand')], 'shadowing', 'same places'))
    yield trap('parameter', 'fn go(brand: u32) u32 {\n    return brand\n}\n', 'fn other() u32 {\n    return 1\n}\n',
               ('a function gets the name of a parameter', [('fn other', 'fn brand')], 'shadowing', 'same places'))
    yield trap('visible', 'import app::low\n\nfn go() u32 {\n    return low::make()\n}\n', 'fn make() u32 {\n    return 1\n}\n\nfn more() u32 {\n    return make()\n}\n',
               ('a function is public no more', [('pub fn make', 'fn make')], 'private'), low=True)


def moved():
    """The same text in another file, where it means something else."""
    picks = {f'src/{side}/pick/pick.kova': f'struct Thing {{\n    pub {field}: u32,\n}}\n\nfn make() Thing {{\n    return Thing{{ {field}: 1 }}\n}}\n'
             for side, field in (('left', 'n'), ('right', 'm'))}
    keep = 'fn {}() pick::Thing {{\n    return pick::make()\n}}\n'
    body = '\npub fn chosen() u32 {\n    return pick::make().n\n}\n'
    head = '\npub fn thing() pick::Thing {\n    return pick::make()\n}\n'
    kind = '\npub struct Held {\n    pub thing: pick::Thing,\n}\n'
    one, two = 'src/one.kova', 'src/two.kova'
    for what, text, use in (('a function', body, 'fn go() u32 {\n    return chosen()\n}\n'), ('a function\'s result', head, 'fn go() u32 {\n    return thing().n\n}\n'),
                            ('a type', kind, 'fn (h: Held).go() u32 {\n    return h.thing.n\n}\n')):
        files = {one: 'import app::left::pick\n\n' + keep.format('first') + text, two: 'import app::right::pick\n\n' + keep.format('second')}
        yield trap(f'{what} in another file', use, 'fn spare() u32 {\n    return 1\n}\n',
                   (f'{what} moves to where the import differs', [(one, text, ''), (two, '    return pick::make()\n}\n', '    return pick::make()\n}\n' + text)],
                    'unknown-field'), more=picks | files)
    # A declaration that only tests may use any more.
    for what, text, use in (('a function', 'pub fn helper() u32 {\n    return 1\n}\n', 'helper()'), ('a constant', 'pub const HELP_ME: u32 = 1\n', 'HELP_ME')):
        yield trap(f'{what} of tests', f'fn go() u32 {{\n    return {use}\n}}\n', 'fn spare() u32 {\n    return 1\n}\n',
                   (f'{what} moves to a file of tests', [('src/help.kova', text, ''), ('src/more.test.kova', None, text)], 'test-only' if 'const' in text else 'cannot-check'),
                   more={'src/help.kova': 'fn stays() u32 {\n    return 2\n}\n\n' + text})
    # The same function and type names in a module of another name.
    lib = {'lib/kova.toml': 'name = "lib"\nversion = "0.1.0"\n', 'lib/src/lib.kova': 'fn make() Item {\n    return Item{ n: 1 }\n}\n\nstruct Item {\n    pub n: u32,\n}\n'}
    files = {'kova.toml': MANIFEST + '\n[deps]\nlib = { path = "lib" }\n'}
    yield trap('dependency', 'import lib\n\nfn go() u32 {\n    return lib::make().n\n}\n', 'fn make() u32 {\n    return 1\n}\n',
               ('a field of another package\'s type', [('lib/src/lib.kova', '    pub n: u32,\n', '    pub n: i32,\n')], 'type-mismatch', 'same places'),
               ('its function goes', [('lib/src/lib.kova', 'fn make()', 'fn mark()')], 'unknown-function', 'same places'),
               more=lib | files)


def javascript():
    """`import js` is a module of its own in each package, though all write it the same."""
    manifest = MANIFEST + 'targets = ["linux-x86_64", "linux-arm64", "macos-arm64", "browser-wasm"]\n\n[deps]\nlib = { path = "lib" }\n'
    count = '/** @returns {number} */\nexport function count() { return 3; }\n'
    # The ordinary module app::js and the indirect dependency's js.js must not satisfy `import js` in app.
    made = 'import js\n\npub fn made() f64 {\n    return js::count()\n}\n'
    files = {
        'kova.toml': manifest, 'js.js': count, DECL: 'pub fn other() u32 {\n    return 1\n}\n',
        'src/main.kova': 'import app::js\nimport lib\n\nfn main() u8 {\n    if js::made() < lib::made() {\n        return 1\n    }\n    return 0\n}\n',
        'src/js/made.kova': made,
        'lib/kova.toml': 'name = "lib"\nversion = "0.1.0"\n\n[deps]\nleaf = { path = "../leaf" }\n',
        'lib/src/lib.kova': 'import leaf\n\npub fn made() f64 {\n    return leaf::made()\n}\n',
        'leaf/kova.toml': 'name = "leaf"\nversion = "0.1.0"\n', 'leaf/js.js': count, 'leaf/src/leaf.kova': made,
    }
    for whose, path in (("a dependency's", 'leaf/js.js'), ("the package's", 'js.js')):
        yield Trap(f'{whose} js.js', files, [
            Try('a body elsewhere', [(DECL, '1', '2')]),
            Try('its function gives another type', [(path, '{number}', '{string}')], ('type-mismatch',)),
            Try('its function goes', [(path, 'function count', 'function counted')], ('unknown-function',)),
            Try('it moves', [(path, None, None), (path + '.old', None, count)], ('js-missing',)),
            Try('it goes', [(path, None, None)], ('js-missing',))])
        missing = {k: v for k, v in files.items() if k != path}
        yield Trap(f'adding {whose} js.js', missing, [Try('it appears', [(path, None, count)])], quiet=False)


def passes():
    """What is said of a file that stays the same, because another body or an import changed."""
    main = 'src/main.kova'
    source = 'import std\nimport std::stdout\nimport app::far\n\nfn main(io: std::Io) !std::IoError {\n' \
        '    try stdout::print("${only()} ${other()} ${far::one()}\\n", io)\n}\n\nfn other() u32 {\n    return near()\n}\n'
    files = {'kova.toml': MANIFEST, main: source,
             'src/names.kova': 'const SPARE_ONE: u32 = 5\n\nstruct Lone {\n    n: u32,\n}\n\nfn only() u32 {\n    return SPARE_ONE + Lone{ n: 1 }.n + inner()\n}\n\n'
             'fn near() u32 {\n    return 1\n}\n\nfn inner() u32 {\n    return 3\n}\n',
             'src/far/far.kova': 'pub fn one() u32 {\n    return 1\n}\n', 'src/off/off.kova': 'import app::far\n\npub fn two() u32 {\n    return far::one()\n}\n'}
    yield Trap('passes over all', files, [
        Try('nothing calls a function any more', [(main, '    return near()\n', '    return 1\n')], ('unused-function',)),
        Try('nothing calls a function that alone called another', [(main, '${only()} ', '')], ('unused-function',)),
        Try('a constant and a type lose their only use', [('src/names.kova', 'SPARE_ONE + Lone{ n: 1 }.n', '5')], ('unused-constant', 'unused-type')),
        Try('an import loses its only use', [(main, ' ${far::one()}', '')], ('unused-import',)),
        Try('two modules import each other', [('src/far/far.kova', 'pub fn one() u32 {\n    return 1\n}\n',
                                               'import app::off\n\npub fn one() u32 {\n    return off::two()\n}\n')], ('import-cycle',)),
        Try('a body, and nothing else', [('src/names.kova', '    return 3\n', '    return 4\n')], same_places=True, silent=True),
        Try('nothing but a comment between two functions', [(main, '}\n\nfn other', '}\n\n// Calls another.\nfn other')], silent=True),
        Try('no syntax after the last function', [('src/names.kova', '    return 3\n}\n', '    return 3\n}\n}\n')], ('syntax',)),
        Try('a line break too many between two functions', [('src/names.kova', '}\n\nfn near', '}\n\n\n\nfn near')]),
        Try('a second function of the name in another file', [('src/twice.kova', None, 'fn near() u32 {\n    return 2\n}\n')], ('duplicate-function',)),
    ])
    # A message in an instance alone: neither who makes it nor what it calls by name is edited.
    layer = 'struct {0}<T> implements Grow if T: std::Clone {{\n    inner: T,\n}}\n\nfn (_: {0}<T: std::Clone>).grow(n: u32) u32 {{\n    return n\n}}\n\n'
    source = 'import std\n\ninterface Grow {\n    fn (x: Self).grow(n: u32) u32\n}\n\n' + layer.format('Left') + layer.format('Right') \
        + 'fn feed<T: Grow>(x: T, y: T, n: u32) u32 {\n    return x.grow(n) + y.grow(n)\n}\n'
    grow = 'pub fn (_: {0}<T: std::Clone>).grow(n: u32) u32 {{\n    return n\n}}\n'
    ends = 'pub fn (x: {0}<T: std::Clone>).grow(n: u32) u32 {{\n    if n == 0 {{\n        return 0\n    }}\n    let more = {1}<{0}<T>>{{ inner: x.clone() }}\n' \
        '    return feed(more, more, n - 1)\n}}\n'
    yield trap('instances', 'fn go() u32 {\n    let x = Left<u8>{ inner: 1 }\n    return feed(x, x, 3)\n}\n', source,
               ('a function that only an instance reaches makes them without end',
                [(grow.format(a), ends.format(a, b)) for a, b in (('Left', 'Right'), ('Right', 'Left'))], 'endless-instance'),
               ('such a function makes a type too big',
                [(grow.format('Left'), grow.format('Left').replace('    return n\n', '    let all = List<[1125899906842624]T>.new()\n    return n + u32(all.len())\n'))],
                'type-too-big'))


def behind_errors():
    """What an error elsewhere keeps from being shown: the edit mends that, and nothing in the file that it is said of."""
    bad, mended = 'pub fn odd() u32 {\n    return true\n}\n', [(DECL, 'true', '1')]
    lone = 'import {0}\n\npub fn go() u32 {{\n    return 1\n}}\n'
    yield Trap('behind an error', {'kova.toml': MANIFEST, USE: lone.format('std::math'), DECL: bad},
               [Try('an import that nothing uses', mended, ('unused-import',))], quiet=False)
    yield Trap('behind an error, of C', {'kova.toml': MANIFEST, USE: lone.format('c'), DECL: bad, 'c.h': 'int app_one(void);\n'},
               [Try('an import that nothing uses', mended, ('unused-import',))], quiet=False)
    yield Trap('behind an error, a type', {'kova.toml': MANIFEST, USE: 'pub fn go(xs: List<u32>) usize {\n    let n = xs.len()\n    return n\n}\n', DECL: bad},
               [Try('it is written into the text', mended)], quiet=False)
    # A name that other languages have is as any other in a program that declares it.
    yield Trap('behind an error, a type beside a habit\'s name', {'kova.toml': MANIFEST, USE: 'pub fn go(xs: List<u32>) usize {\n    let n = xs.len()\n    return n\n}\n', DECL: bad},
               [Try('a type takes a name that is a habit', mended + [(DECL, None, 'pub struct Pin {\n    n: u32,\n}\n\npub fn odd() u32 {\n    return 1\n}\n')])], quiet=False)
    named = 'import std::math as numbers\n\npub fn far(x: f64) f64 {\n    return numbers::sqrt(x)\n}\n'
    right = [('src/named.kova', ' as numbers', ''), ('src/named.kova', 'numbers::', 'math::')]
    yield Trap('behind the name of an import', {'kova.toml': MANIFEST, 'src/first.kova': lone.format('std::math'), 'src/named.kova': named,
                                                USE: lone.format('std::path').replace('go', 'gone')},
               [Try('imports that nothing uses', right, ('unused-import',))], quiet=False)
    # Every import of the file is in use, so its text alone doesn't tell that one has something said of it.
    yield Trap('a name that an import doesn\'t need', {'kova.toml': MANIFEST, 'src/named.kova': named, DECL: 'pub fn odd() u32 {\n    return 1\n}\n'},
               [Try('nothing', [], ('import-alias',)), Try('a body elsewhere', [(DECL, '1', '2')], ('import-alias',)),
                Try('a body that uses it', [('src/named.kova', '(x)', '(x + 1.0)')], ('import-alias',))], quiet=False)
    one = 'pub fn {0}() u32 {{\n    return 1\n}}\n'
    yield Trap('a module meant by its last name', {'kova.toml': MANIFEST, 'src/first/far/far.kova': one.format('one'), 'src/second/far/far.kova': one.format('two'),
                                                  USE: 'pub fn go() u32 {\n    return far::one()\n}\n'},
               [Try('of two, only the second is edited', [('src/second/far/far.kova', '1', '2')], ('missing-import',))], quiet=False)
    # A name without its import means the first module of that name: here one of the library.
    net = 'pub struct Listener {\n    pub n: u32,\n}\n'
    use = 'import app::net\n\npub fn go() u32 {\n    var l = net::Listener{ n: 1 }\n    serve(mut l, 2)\n    return l.n\n}\n'
    yield Trap('a type of another module, by a lost import', {'kova.toml': MANIFEST, 'src/net/net.kova': net, USE: use,
                                                              DECL: 'import app::net\n\npub fn serve(l: mut net::Listener, n: u32) {\n    l.n = n\n}\n'},
               [Try('the import is gone', [(DECL, 'import app::net\n\n', '')], ('missing-import', 'type-mismatch'))])
    yield Trap('a constant of a module that isn\'t imported', {'kova.toml': MANIFEST, 'src/far/far.kova': 'pub const MAX_FAR: u32 = 4\n', DECL: 'import app::far\n\npub const MAX_ODD: u32 = far::MAX_FAR\n',
                                                               USE: 'pub fn go() u32 {\n    return MAX_ODD\n}\n'},
               [Try('the import is gone', [(DECL, 'import app::far\n\n', '')], ('missing-import',))])


def conditional_imports():
    marked = '#c(never_blocks)\npub fn go() u32 {\n    return called(odd)\n}\n'
    yield Trap('the last C mark goes', {'kova.toml': MANIFEST, 'src/called.kova': 'pub fn called(f: fn(u32) u32) u32 {\n    return f(1)\n}\n', DECL: 'pub fn odd(n: u32) u32 {\n    return n\n}\n', USE: marked},
               [Try('the mark alone', [(USE, '#c(never_blocks)\n', '')])])
    # The constant stops the check after an error, and what the other error says needs a head that the slice lacks.
    held = 'import std\n\npub struct Num<T: std::Clone> {\n    pub n: T,\n}\n\npub const MAX: Num<f32> = Num<f32>{ n: 1.5 }\n'
    yield Trap('a slice that stops', {'kova.toml': MANIFEST, LOW: held, DECL: 'pub fn lowest() u32 {\n    return 1\n}\n', 'src/use.test.kova': 'import std::testing\n\ntest "go" {\n    testing::expect(lowest() == 1)\n}\n'},
               [Try('a name misspelt and a bound missed', [(LOW, 'std::Clone', 'std::Integer'), ('src/use.test.kova', 'lowest', 'lowes')], ('unknown-function', 'unmet-constraint'))])
    # Of two declared alike a call means the first by the files' names.
    second = 'pub fn (i: Item).second() {} {{\n    return {}\n}}\n'
    yield Trap('a function that is declared again', {'kova.toml': MANIFEST, DECL: 'pub struct Item {\n    pub n: u32,\n}\n', 'src/other.kova': second.format('u32', 'i.n'),
                                                    USE: 'pub fn (i: Item).go() u32 {\n    return i.second() + 1\n}\n'},
               [Try('before the first', [('src/again.kova', None, second.format('bool', 'i.n == 0'))], ('duplicate-function', 'operand-type'))])
    # The operator's own text doesn't say that its body is read where a type's instance needs it.
    label = 'pub struct Label<T> implements std::Equality if T: std::Equality {\n    pub tag: u32,\n    pub value: T,\n}\n\n' \
        'pub fn (a: Label<T: std::Equality>) == (b: Label<T>) bool {\n    return a.tag == b.tag && a.value == b.value\n}\n'
    yield Trap('an operator with a type parameter, behind an error', {'kova.toml': MANIFEST, DECL: 'import std\n\npub struct Item {\n    pub n: u8,\n}\n\n' + label,
                                                                       USE: 'pub fn go(n: u32) bool {\n    let i = Item{ n: n }\n    let l = Label<u32>{ tag: i.n, value: 2 }\n    return l == l\n}\n'},
               [Try('the error goes', [(DECL, 'u8', 'u32')])], quiet=False)
    # Where another type has a function of the name, an interface too, no call is taken for one of this function.
    yield Trap('the name of a function that an interface asks for', {'kova.toml': MANIFEST, LOW: 'pub interface Named {\n    fn (x: Self).name(n: u32) u32\n}\n',
                                                                      DECL: 'import std::stdout\n\npub struct Item {\n    pub n: u32,\n}\n\npub fn (i: Item).name(n: u32) u32 {\n    return i.n + n\n}\n\npub fn say(io: std::Io) !std::IoError {\n    try stdout::print("a\\n", io)\n}\n'.replace('import std::', 'import std\nimport std::', 1),
                                                                      USE: 'pub fn (i: Item).go() u32 {\n    return i.name(1)\n}\n'},
               [Try('it needs what it lacks', [(DECL, '    return i.n + n\n', '    say(io)\n    return i.n + n\n')], ('unknown-name',))])
    # A body asks no operator whose right operand is another, so the proof has nothing to say of it.
    span = 'pub struct Span {\n    pub n: u32,\n}\n\npub fn (a: Span) + (b: Span) Span {\n    return Span{ n: a.n + b.n }\n}\n'
    mark = 'import app::low\n\npub struct Mark {\n    pub n: u32,\n}\n\npub fn (a: low::Span) + (b: Mark) Mark {\n    return Mark{ n: a.n + b.n }\n}\n'
    yield Trap('an operator of another right operand', {'kova.toml': MANIFEST, LOW: span, 'src/early/early.kova': mark, USE: 'import app::low\n\npub fn go(a: low::Span) u32 {\n    let b = a + a\n    return b.n\n}\n'},
               [Try('its type goes', [('src/early/early.kova', 'pub struct Mark {\n    pub n: u32,\n}\n\n', '')], ('unknown-type',)),
                Try('it takes the same', [('src/early/early.kova', '(b: Mark)', '(b: low::Span)')], ('operator-home',))])
    yield Trap('an import for a condition', {'kova.toml': MANIFEST, LOW: 'pub interface Sized {\n    fn (s: Self).size() u32\n}\n', DECL: 'pub fn odd() u32 {\n    return 1\n}\n',
                                            USE: 'import std\nimport app::low\n\npub struct Crate<T> implements std::Equality if T: low::Sized {\n    pub item: T,\n}\n',
                                            'src/same.kova': 'import app::low\n\npub fn (a: Crate<T: low::Sized>) == (b: Crate<T>) bool {\n    return a.item.size() == b.item.size()\n}\n'},
               [Try('nothing', []), Try('a body elsewhere', [(DECL, '1', '2')])])


def half_finished():
    """Names of what isn't there yet, at each place that a head or a body has one: what an agent writes amid an edit. A slice
    answers each."""
    low = 'pub interface Named {\n    fn (x: Self).name() u32\n}\n\npub interface Aged {\n    fn (x: Self).age() u32\n}\n\npub struct Item implements Named {\n    n: u32,\n}\n\npub fn (i: Item).name() u32 {\n    return i.n\n}\n\n' \
        'pub enum Kind {\n    Blue,\n    Red,\n}\n\npub const LIMIT: u32 = 3\n\npub fn make() Item {\n    return Item{ n: LIMIT }\n}\n\npub type Many = List<Item>\n'
    use = 'import app::low\nimport std\n\npub struct Mine {\n    n: u32,\n}\n\npub fn (m: Mine).name() u32 {\n    return m.n\n}\n\npub fn go(k: low::Kind) u32 {\n    let i = low::make()\n    match k {\n        low::Kind.Blue => return i.name()\n        low::Kind.Red => return low::LIMIT\n    }\n}\n'
    lib = {'lib/kova.toml': 'name = "lib"\nversion = "0.1.0"\n', 'lib/src/lib.kova': 'struct Hidden {\n    n: u32,\n}\n\npub struct Seen {\n    n: u32,\n}\n\npub fn (h: Hidden).seen() Seen {\n    return Seen{ n: h.n }\n}\n'}
    files = {'kova.toml': MANIFEST + '\n[deps]\nlib = { path = "lib" }\n', USE: use, LOW: low, DECL: 'pub fn other() u32 {\n    return 1\n}\n'} | lib
    given = 'pub fn go(k: low::Kind) u32 {\n'
    mine = 'pub struct Mine {'
    tries = []
    for what, old, new, *says in (
            ('imports a module', 'import std\n', 'import app::later\nimport std\n', 'unknown-module'),
            ('imports a module near one', 'import app::low\n', 'import app::lov\n', 'unknown-module'),
            ('imports a module by a wrong path', 'import app::low\n', 'import app::more::low\n', 'unknown-module'),
            ('imports a function', 'import std\n', 'import app::low::make\nimport std\n', 'import-member'),
            ('imports a type', 'import std\n', 'import app::low::Aged\nimport std\n', 'import-member'),
            ('imports what a module lacks', 'import std\n', 'import app::low::later\nimport std\n', 'unknown-module'),
            ('implements what is nowhere', mine, 'pub struct Mine implements Later {', 'unknown-interface'),
            ('implements what is near one', mine, 'pub struct Mine implements low::Aget {', 'unknown-type'),
            ('implements what a module lacks', mine, 'pub struct Mine implements low::Later {', 'unknown-type'),
            ('implements what the library lacks', mine, 'pub struct Mine implements std::Later {', 'not-built'),
            ('a constraint that is nowhere', 'pub fn go(', 'pub fn keep<T: Later>(x: T) T {\n    return x\n}\n\npub fn go(', 'unknown-interface'),
            ('a constraint that the library lacks', 'pub fn go(', 'pub fn keep<T: std::Later>(x: T) T {\n    return x\n}\n\npub fn go(', 'not-built'),
            ('a field of no type', '    n: u32,\n', '    n: u32,\n    m: Later,\n', 'unknown-type'),
            ('a field of a type that a module lacks', '    n: u32,\n', '    n: u32,\n    m: low::Itme,\n', 'unknown-type'),
            ('a parameter of no type', given, 'pub fn go(k: low::Kind, l: Later) u32 {\n', 'unknown-type'),
            ('a result of no type', given, 'pub fn go(k: low::Kind) low::Later {\n', 'unknown-type'),
            ('a constant of no type', mine, 'pub const MORE: Later = 1\n\n' + mine, 'unknown-type'),
            ('a constant of an unknown one', mine, 'pub const MORE: u32 = low::LIMITS\n\n' + mine),
            ('a default of an unknown one', '    n: u32,\n', '    n: u32,\n    m: u32 = low::LIMITS,\n'),
            ('a type of the library that is nowhere', '    n: u32,\n', '    n: u32,\n    m: ?std::Later = null,\n', 'unknown-type'),
            ('a hidden type of another package', 'import std\n', 'import lib\nimport std\n\npub fn hide(h: lib::Hidden) lib::Seen {\n    return h.seen()\n}\n', 'private'),
            ('a function on no type', 'pub fn (m: Mine)', 'pub fn (m: Later)'),
            ('a function that is nowhere', '    let i =', '    later()\n    let i =', 'unknown-function'),
            ('a function that a module lacks', '    let i =', '    low::later()\n    let i =', 'unknown-function'),
            ('a function of a module that is nowhere', '    let i =', '    later::now()\n    let i =', 'unknown-module'),
            ('a function of a type', 'i.name()', 'i.nane()'),
            ('a field that a type lacks', 'i.name()', 'i.nn'),
            ('a constant that a module lacks', 'low::LIMIT', 'low::LIMITS'),
            ('a name that is nowhere', 'low::LIMIT', 'LATER', 'unknown-name'),
            ('a variant that an enum lacks', 'low::Kind.Red', 'low::Kind.Rad'),
            ('a value of no type', '    let i =', '    let j = Later{ n: 1 }\n    let i =', 'unknown-type'),
            ('a value of a type that a module lacks', '    let i =', '    let j = low::Later{ n: 1 }\n    let i =', 'unknown-type'),
            ('a local of no type', '    let i =', '    let j: Later = 1\n    let i =', 'unknown-type'),
            ('a hidden type of another package, in a body', '    let i =', '    let j: ?lib::Hidden = null\n    let i ='),
            ('an argument too many', 'low::make()', 'low::make(1)'),
            ('a file that ends early', '    match k {', '    match k')):
        assert use.count(old) >= 1, what
        tries.append(Try(what, [(USE, None, use.replace(old, new, 1))], tuple(says), sliced=True))
    tries.append(Try('imports a file of its own module', [(USE, None, 'import app::decl\n' + use)], ('sibling-import',), sliced=True))
    yield Trap('half finished', files, tries, quiet=False)


def glued():
    """A name that a scan of the text by itself reads as a part of a longer word, or in another order than it stands."""
    width = 'const WIDTH: usize = 4\n\nfn other() u32 {\n    return 1\n}\n'
    for spec in '0WIDTH$', '#0WIDTH$x', '>WIDTH$':
        show = 'fn show(value: u32) String {\n    return "${value:%s}"\n}\n' % spec
        yield trap(f'width of {spec}', show, width, ('it goes', [('pub const WIDTH: usize = 4\n\n', '')], 'unknown-name'),
                   ('it is of another type', [('usize', 'u32')], 'format-spec'))
        yield Trap(f'private width of {spec}', {'kova.toml': MANIFEST, DECL: 'const WIDTH: usize = 4\n\npub fn other() u32 {\n    return 1\n}\n',
                                                USE: 'pub ' + show + '\npub fn last() u32 {\n    return 1\n}\n'},
                   [Try('a body after the one that uses it', [(USE, 'return 1', 'return 2')])])


def guards():
    """A type that is a guard no more, as it holds one now that the same module sees."""
    guard = 'import std\n\npub struct Key implements std::Cleanup {\n    n: List<u32>,\n}\n\npub fn (k: mut Key)->cleanup() {\n    k.n->clear()\n}\n\n' \
        'pub struct Item implements std::Cleanup {\n    pub n: List<u32>,\n    key: Key,\n}\n\npub fn (i: mut Item)->cleanup() {\n    i.n->clear()\n}\n\n' \
        'pub fn make() Item {\n    return Item{ n: List<u32>.new(), key: Key{ n: List<u32>.new() } }\n}\n'
    yield Trap('a guard, or what holds one', {'kova.toml': MANIFEST, 'src/low/low.kova': guard, USE: 'import app::low\n\npub fn go() {\n    low::make()\n}\n'},
               [Try('the guard in it goes, and it is one', [('src/low/low.kova', '    pub n: List<u32>,\n    key: Key,\n', '    n: List<u32>,\n'),
                                                            ('src/low/low.kova', ', key: Key{ n: List<u32>.new() }', '')], ('cannot-check',))])


def asked_for():
    """What an interface asks for of a type whose functions are in a file that nobody edits: the index that a slice leaves has to know."""
    ask = 'interface %s {\n    fn (s: Self).%s() u32\n}\n'
    use, one = 'fn all(w: Wide) u32 {\n    return w.%s()\n}\n\npub fn go() u32 {\n    return all(Item{ n: 1 })\n}\n', 'pub fn one() u32 {\n    return 1\n}\n'
    base = {'kova.toml': MANIFEST, 'src/item.kova': 'struct Item implements Wide {\n    n: u32,\n}\n', USE: use % 'low',
            'src/functions.kova': 'fn (i: Item).low() u32 {\n    return i.n\n}\n\nfn (i: Item).top() u32 {\n    return i.n + 1\n}\n\npub fn (i: Item).other() u32 {\n    return i.top()\n}\n'}
    said, now = ('unused-function',), (USE, 'w.low()', 'w.top()')
    yield Trap('an interface from another file', base | {DECL: ask % ('Wide', 'low'), 'src/one.kova': one},
               [Try('it moves and asks for something else', [(DECL, None, None), ('src/one.kova', None, one + '\n' + ask % ('Wide', 'top')), now], said)])
    yield Trap('an interface by an alias', base | {DECL: 'type Wide = Low\n', 'src/two.kova': ask % ('Low', 'low') + '\n' + ask % ('Top', 'top') + '\nfn most(t: Top) u32 {\n    return t.top()\n}\n\n'
                                                  'struct Part implements Top {\n    n: u32,\n}\n\nfn (p: Part).top() u32 {\n    return p.n\n}\n\npub fn first() u32 {\n    return most(Part{ n: 1 })\n}\n'},
               [Try('it is another', [(DECL, 'Low', 'Top'), now], said)])


def named_at_home():
    """A struct for C that isn't public, used by the file that declares it: the index that a slice leaves has to know that it is."""
    pair = 'export c struct Pair {\n    a: Num,\n}\n\nexport c fn app_pair(p: Pair) i32 {\n    return i32(p.a)\n}\n'
    yield Trap('a struct for C', {'kova.toml': MANIFEST, DECL: 'pub type Num = i32\n', USE: pair}, [Try('a type in it is another', [(DECL, 'i32', 'u8')])])


def declarations():
    """What a clean check says of a declaration that nobody edits, or of two that only it sees side by side."""
    base = {
        'kova.toml': MANIFEST,
        'src/item.kova': 'import std\n\npub interface Named {\n    fn (x: Self).name() String\n}\n\npub struct Item implements Named, std::Order {\n    n: u32,\n}\n\n'
        'pub struct Holder {\n    item: Item,\n}\n\npub const WIDE_ONE: u32 = 200\n\npub fn plain() u32 {\n    return 1\n}\n',
        'src/named.kova': 'pub fn (i: Item).name() String {\n    return "${i.n}"\n}\n\npub fn (a: Item) < (b: Item) bool {\n    return a.n < b.n\n}\n\n'
        'pub fn (a: Item) + (b: Item) Item {\n    return Item{ n: a.n + b.n }\n}\n',
        'src/uses.kova': 'pub const NARROW_ONE: u32 = WIDE_ONE + 4294967000\n\npub fn (h: Holder).shown() Item {\n    return h.item\n}\n',
        'src/other.kova': 'pub fn other() u32 {\n    return 1\n}\n',
        'src/one.test.kova': 'import std::testing\n\ntest "the sum" {\n    testing::expect(plain() + other() == 2)\n}\n',
        'src/two.test.kova': 'import std::testing\n\ntest "the difference" {\n    testing::expect(plain() - other() == 0)\n}\n'}
    item, named, other = 'src/item.kova', 'src/named.kova', 'src/other.kova'
    again = 'pub fn other() u32 {\n    return 1\n}\n'
    yield Trap('declarations', base, [
        Try('a function that an interface requires goes', [(named, 'pub fn (i: Item).name() String {\n    return "${i.n}"\n}\n\n', '')], ('missing-function',)),
        Try('an operator that an interface requires goes', [(named, 'pub fn (a: Item) < (b: Item) bool {\n    return a.n < b.n\n}\n\n', '')], ('missing-operator',)),
        Try('an interface requires one more', [(item, '.name() String\n', '.name() String\n    fn (x: Self).more() u32\n')], ('missing-function',)),
        Try('a second operator', [(other, again, again + '\npub fn (a: Item) + (b: Item) Item {\n    return a\n}\n')], ('duplicate-operator',)),
        Try('a second function on a type', [(other, again, again + '\npub fn (i: Item).name() String {\n    return "a"\n}\n')], ('duplicate-function',)),
        Try('a second function on no value', [(other, again, again + '\npub fn plain() u32 {\n    return 2\n}\n')], ('duplicate-function',)),
        Try('a second type', [(other, again, again + '\npub struct Item {\n    n: u32,\n}\n')], ('duplicate-type',)),
        Try('a second constant', [(other, again, again + '\npub const WIDE_ONE: u32 = 1\n')], ('duplicate-constant',)),
        Try('a second test', [('src/two.test.kova', '"the difference"', '"the sum"')], ('duplicate-test',)),
        Try('a constant made from it is out of range', [(item, 'u32 = 200', 'u32 = 900')], ('constant-range',), same_places=True),
        Try('a type is private, and a public function gives it', [(item, 'pub struct Item', 'struct Item')], ('private-in-pub',)),
        Try('a type holds one that holds it', [(item, 'std::Order {\n    n: u32,\n', 'std::Order {\n    n: u32,\n    held: Holder,\n')], ('recursive-type',)),
        Try('a test\'s function goes', [(other, again, '')], ('unknown-function',)),
    ])


def asked():
    """Questions that body checks ask of all that a type holds, found by reading them one by one."""
    # A type that writes its own text hides a mutex in it, and an interpolation doesn't say `format`.
    yield trap('own text', 'fn (p: Holder).go() String {\n    return "${p.item}"\n}\n',
               'import std\n\nstruct Item implements std::Format {\n    n: u32,\n    f: ?std::Mutex<u32> = null,\n}\n\nfn (i: Item).format(out: mut String) {\n    out->append("${i.n}")\n}\n\n' + HOLDER,
               ('only the method is renamed', [('.format(', '.other(')], ('missing-function', 'format-mutex')),
               ('the function that writes it goes', [(' implements std::Format', ''), ('pub fn (i: Item).format(out: mut String) {\n    out->append("${i.n}")\n}\n\n', '')], 'format-mutex'))
    yield trap('held kind', 'import app::low\n\nfn work() {}\n\nfn go() {\n    hold low::make() {\n        work()\n    }\n}\n', GUARD,
               ('the type becomes an enum', [('pub struct Guard implements std::Cleanup {\n    n: u32,\n}', 'pub enum Guard implements std::Cleanup {\n    On,\n    Off,\n}'),
                                             ('    g.n = 0\n', '    match g {\n        Guard.On => {}\n        Guard.Off => {}\n    }\n'), ('Guard{ n: 1 }', 'Guard.On')], 'hold-type'), low=True)
    # A drop is a call that nobody writes: a function that reaches C by one alone must say so, and no other may.
    header = {'c.h': 'static inline int kova_app_close(int n) { return n; }\n'}
    mark = '#c(never_blocks)\n'
    made = trap('dropped', 'import app::low\n\n' + mark + 'fn go() u32 {\n    let g = low::make()\n    return u32(g.count())\n}\n',
                'import std\nimport c\n\nstruct Guard implements std::Cleanup {\n    n: i32,\n}\n\n' + mark + 'fn (g: mut Guard)->cleanup() {\n'
                '    g.n = c::kova_app_close(g.n)\n}\n\nfn make() Guard {\n    return Guard{ n: 1 }\n}\n\nfn (g: Guard).count() i32 {\n    return g.n\n}\n\n'
                + mark + 'fn close(n: i32) i32 {\n    return c::kova_app_close(n)\n}\n',
                ('its cleanup calls C no more', [(mark + 'pub fn (g: mut Guard)->cleanup() {\n    g.n = c::kova_app_close(g.n)\n',
                                                  'pub fn (g: mut Guard)->cleanup() {\n    g.n = 0\n')], 'c-call-mark'), low=True)
    made.files |= header
    yield made
    lib = {'lib/kova.toml': 'name = "lib"\nversion = "0.1.0"\npublic = ["part"]\n', 'lib/src/part/part.kova': 'fn make() u32 {\n    return 1\n}\n',
           'lib/src/lib.kova': 'fn whole() u32 {\n    return 1\n}\n', 'kova.toml': MANIFEST + '\n[deps]\nlib = { path = "lib" }\n'}
    yield trap('module of a dependency', 'import lib::part\n\nfn go() u32 {\n    return part::make()\n}\n', 'fn spare() u32 {\n    return 1\n}\n',
               ('it is public no more', [('lib/kova.toml', 'public = ["part"]\n', '')], 'private-module'), more=lib)


# The least number of 16-byte items that can't be laid out, and other sizes about the limit of 2^50 bytes.
def sizes():
    foo = 'struct Foo {\n    a: [2]u64,\n}\n'
    big = [('a: [2]u64', 'a: [67108864]u64')]  # 2^29 bytes
    body = 'fn go() usize {{\n    let all = List<{}>.new()\n    return all.len()\n}}\n'
    much = 'type-too-big'
    yield trap('size of an array in a body', body.format('[33554432]Foo'), foo, ('its item grows to 2^29 bytes', big, much),
               ('its item grows to just under the limit', [('a: [2]u64', 'a: [4194303]u64')], ()))
    yield trap('size of nothing', body.format('[8388608][8388608]Foo'), 'struct Foo {}\n', ('its item gets 16 bytes', [('Foo {}', 'Foo {\n    a: [2]u64,\n}')], much))
    pair = 'struct Pair<T> {\n    x: T,\n    n: u8,\n}\n'
    more = [('    x: T,\n', '    x: [8388608]T,\n')]
    yield trap('size of a type with a parameter', body.format('[1048576]Pair<Foo>'), foo.replace('[2]', '[16]') + '\n' + pair, ('its field becomes an array', more, much))
    yield trap('size of a type with a parameter, alone', body.format('Pair<Foo>'), foo + '\n' + pair,
               ('its field becomes an array past the limit', [('    x: T,\n', '    x: [140737488355328]T,\n')], much))
    yield trap('size of a type by another', body.format('Outer'), foo + '\nstruct Outer {\n    all: [1048576]Middle,\n}\n\nstruct Middle {\n    foo: Foo,\n}\n',
               ('what no body names grows', [('a: [2]u64', 'a: [134217728]u64')], much))
    yield trap('size in a function\'s instance', 'fn go(all: List<Foo>) usize {\n    return outer(all, all)\n}\n',
               foo + '\nfn outer<T>(x: List<T>, y: List<T>) usize {\n    return inner(x, y)\n}\n\nfn inner<T>(x: List<T>, y: List<T>) usize {\n'
               '    let all = List<[1048576]T>.new()\n    return x.len() + y.len() + all.len()\n}\n',
               ('neither who makes it nor it itself is edited', [('a: [2]u64', 'a: [134217728]u64')], much))
    yield trap('size by a constant', body.format('Outer'), 'const N_ITEMS: usize = 1\n\nstruct Outer {\n    all: [N_ITEMS]Middle,\n}\n\nstruct Middle {\n    a: [2]u64,\n}\n',
               ('it is past the limit', [('= 1\n', '= 70368744177664\n')], much))


def exports():
    """What C is given of the program, which bodies that call C by the same name rest on."""
    header = {'c.h': 'int app_query(void);\nstatic inline int app_each(int (*f)(int)) { return f(1); }\n'}
    use = 'import c\n\n#c(never_blocks)\n'
    query, twice = 'export c fn app_query(_: std::Io) i32 {\n    return 1\n}\n', 'export c fn app_twice(n: i32) i32 {\n    return n * 2\n}\n'
    calls = use + 'fn go() i32 {\n    return c::app_query()\n}\n'
    given = use + 'fn go() i32 {\n    return c::app_each(app_twice)\n}\n'
    std = 'import std\n\n'

    def of(name, use, decl, *tries):
        made = trap(name, use, decl, *tries)
        made.files |= header
        return made
    yield of('export, called through C', calls, 'fn spare() u32 {\n    return 1\n}\n',
             ('one of that name is new', [(DECL, None, std + query)], 'c-callback'))
    yield of('export, called through C, by its new name', calls, std + query.replace('app_query', 'app_quest'),
             ('it is renamed to what C declares', [('app_quest', 'app_query')], 'c-callback', 'same places'))
    yield of('export, given to C', given, twice,
             ('it is no export any more', [('export c fn', 'pub fn')], 'c-callback'),
             ('it takes another type', [('n: i32) i32 {\n    return n * 2', 'n: i64) i32 {\n    return i32.wrap(n * 2)')], 'type-mismatch'),
             ('it is renamed', [('app_twice', 'app_thrice')], 'unknown-name'))
    # The error is at the `c fn`, whose file nobody edited.
    pointed = 'c fn app_thrice(n: i32) i32 {\n    return n * 3\n}\n\nc fn app_twice(n: i32) i32 {\n    return n * 2\n}\n'
    yield of('c fn, given to C', use + 'fn go() i32 {\n    return c::app_each(app_thrice) + c::app_each(app_twice)\n}\n', pointed,
             ('its last pass becomes a call', [(USE, 'c::app_each(app_thrice)', 'app_thrice(1)')], 'c-callback'),
             ('its last pass goes', [(USE, 'c::app_each(app_thrice) + ', '')], 'c-callback'))
    yield of('export, called here alone', 'fn go() i32 {\n    return app_twice(1)\n}\n', twice,
             ('it loses its `export`', [('export c fn', 'c fn')], 'c-callback'))
    yield of('export, twice', 'export c fn app_twice(n: i32) i32 {\n    return n * 2\n}\n', 'fn spare() u32 {\n    return 1\n}\n',
             ('another file has one of the name', [(DECL, None, 'export c fn app_twice(n: i32) i32 {\n    return n * 3\n}\n')], 'duplicate-function'),
             ('another module has one of the name', [('src/apart/apart.kova', None, 'export c fn app_twice(n: i32) i32 {\n    return n * 3\n}\n')], 'export-name'))


def headers():
    """What a C header changes in bodies that say `c::`, and in those that only hold what it declares."""
    header = """typedef struct { int a; int b; } app_pair;
enum { APP_WIDE = 3 };
static inline app_pair app_make(int n) { app_pair p; p.a = n; p.b = 2; return p; }
"""
    holder = 'import c\n\nstruct Holder {\n    pair: c::app_pair,\n}\n'
    give = holder + '\n#c(never_blocks)\nfn give() c::app_pair {\n    return c::app_make(1)\n}\n'
    renamed = ('c.h', 'typedef struct { int a; int b; } app_pair;', 'typedef struct { int z; int b; } app_pair;')
    tries = (('a constant goes', [('c.h', 'APP_WIDE', 'APP_WIDTH')], 'unknown-name'),
             ('a function takes something else', [('c.h', 'app_make(int n)', 'app_make(char *n)'), ('c.h', 'p.a = n;', 'p.a = n != 0;')], 'missing-mut'))
    for name, body, decl, tried in (
            ('named', 'import c\n\n#c(never_blocks)\nfn go() i32 {\n    return c::app_make(2).b + i32(c::APP_WIDE)\n}\n', holder, tries),
            ('a field of what a function gives', '#c(never_blocks)\nfn go() i32 {\n    let p = give()\n    return p.a\n}\n', give, (('it is renamed', [renamed, ('c.h', 'p.a = n', 'p.z = n')], 'unknown-field'),)),
            ('a field of what a type holds', 'fn (h: Holder).go() i32 {\n    return h.pair.a\n}\n', holder, (('it is renamed', [renamed, ('c.h', 'p.a = n', 'p.z = n')], 'unknown-field'),))):
        made = trap(f'C header, {name}', body, decl, *tried)
        # No public function of a package's first module may give what C declares.
        made.files = {path: text.replace('pub fn give', 'fn give') for path, text in made.files.items()} | {'c.h': header}
        yield made
    # The library's code for a type of C is named in no row of the index. What it is made from lies two files down.
    made = trap('C header, in a list', """import c

fn go(n: usize) i32 {
    var all = List<c::app_pair>.new()
    for i in 0..<n {
        var p = c::app_pair.zero()
        p.b = i32(i)
        all->push(p)
    }
    var sum: i32 = 0
    for p in all {
        sum += p.b
    }
    return sum
}
""", 'fn other() u32 {\n    return 1\n}\n',
                ('a type below is a longer one', [('src/low.h', 'typedef int app_num;', 'typedef long long app_num;')], ()),
                ('an array is longer', [('src/low.h', 'APP_LEN 2', 'APP_LEN 9')], ()),
                ('a field moves', [('src/low.h', 'int b; app_num a;', 'app_num a; int b;')], ()),
                ('a field of bits arrives', [('src/low.h', 'int b;', 'int b; unsigned c: 3;')], ()))
    made.files |= {'c.h': '#include "src/middle.h"\n', 'src/middle.h': '#include "low.h"\n', 'src/low.h': """#define APP_LEN 2
typedef int app_num;
struct app_inner { char a[APP_LEN]; };
typedef struct { struct app_inner in; int b; app_num a; } app_pair;
""", 'cmd/made/main.kova': 'import app\n\nfn main() {\n    if app::go(3) == 5 {\n        panic("five")\n    }\n}\n'}
    yield made


def reserved_in_c():
    """Names that C may give and Kova reserves, as `c::in`, in several files that import `c`, a test's among them."""
    header = '#define match 7\nstatic inline int in(int n) { return n + 1; }\n'
    use = 'import c\n\n#c(never_blocks)\npub fn go() i32 {\n    return c::in(one())\n}\n\npub fn plain() u32 {\n    return 1\n}\n'
    decl = 'import c\n\npub fn seven() i32 {\n    return i32(c::match)\n}\n'
    one = 'pub fn one() i32 {\n    return 1\n}\n'
    test = 'import c\nimport std::testing\n\n#c(never_blocks)\ntest "ask" {\n    testing::expect(c::in(1) + go() != 0)\n}\n\ntest "plain" {\n    testing::expect(plain() != 0)\n}\n'
    files = {'kova.toml': MANIFEST, 'c.h': header, USE: use, DECL: decl, 'src/one.kova': one, 'src/use.test.kova': test}
    unused = '\n#c(never_blocks)\nfn unused() i32 {\n    return c::in(1)\n}\n'
    yield Trap('a name of C that Kova reserves', files, [
        Try('a body beside it', [(USE, 'return 1\n', 'return 2\n')], sliced=True),
        Try('a body elsewhere', [('src/one.kova', 'return 1', 'return 2')], sliced=True),
        Try('an unused function names it too', [(DECL, None, decl + unused)], ('unused-function',), sliced=True),
        Try('a file more imports `c`', [('src/more.kova', None, 'import c\n\n#c(never_blocks)\npub fn more() i32 {\n    return c::in(3)\n}\n')], sliced=True),
        Try('what it is given has another type', [('src/one.kova', 'i32', 'u8')], sliced=True),
        Try('what it is given is a text', [('src/one.kova', None, 'pub fn one() String {\n    return "1"\n}\n')], ('type-mismatch',)),
        Try('it takes something else', [('c.h', 'in(int n) { return n + 1; }', 'in(const char *n) { return n != 0; }')], ('type-mismatch',)),
        Try('it goes', [('c.h', ' in(', ' inn(')], ('unknown-name',)),
        Try('a constant goes', [('c.h', 'match', 'matches')], ('unknown-name',))])
    yield Trap('a name of C that Kova reserves, in a body that has a message', files | {USE: use.replace('c::in(one())', 'c::in("a")')}, [
        Try('a body elsewhere', [('src/one.kova', 'return 1', 'return 2')], ('type-mismatch',), sliced=True)], quiet=False)


def names_in_c():
    """Names of fields, types and constants that C may give and Kova reserves: after a `.`, in a type and in a pattern."""
    header = ('typedef struct { int in; int match; int test; } app_pair;\ntypedef app_pair match;\nenum { hold = 2, defer = 3 };\n'
              'static inline app_pair app_made(int n) { app_pair p = { n, n + 1, n + 2 }; return p; }\n')
    held = 'import c\n\npub struct Held {\n    pair: c::app_pair,\n    other: c::match,\n}\n'
    use = ('fn (h: Held).go() i32 {\n    return h.pair.in + (h.other.match - one())\n}\n\nfn (h: mut Held)->set() {\n    h.pair.in = one()\n    h.other.test += h.pair.in\n}\n\n'
           'pub fn (h: Held).says() String {\n    return "${h.pair.in:>4} ${(h.other.match - one())}"\n}\n\npub fn plain() u32 {\n    return 1\n}\n')
    made = ('import c\n\n#c(never_blocks)\npub fn made() Held {\n    var pair: c::match = c::app_made(one())\n    pair.match = one()\n    return Held{ pair: pair, other: c::match.zero() }\n}\n\n'
            'pub fn which(n: i32) i32 {\n    match n {\n        c::hold => return one()\n        c::defer => return 2\n        _ => return 3\n    }\n}\n')
    one = 'pub fn one() i32 {\n    return 1\n}\n'
    files = {'kova.toml': MANIFEST, 'c.h': header, USE: public(use), DECL: held, 'src/made.kova': made, 'src/one.kova': one}
    yield Trap('names of fields and types of C that Kova reserves', files, [
        Try('a body beside them', [(USE, 'return 1\n', 'return 2\n')], sliced=True),
        Try('a body elsewhere', [('src/one.kova', 'return 1', 'return 2')], sliced=True),
        Try('a function they use has another type', [('src/one.kova', 'i32', 'i64')], ('type-mismatch',)),
        Try('a body names them', [('src/more.kova', None, 'pub fn (h: Held).more() i32 {\n    return h.pair.match - h.other.in\n}\n')], sliced=True),
        Try('a field goes', [('c.h', '{ int in;', '{ int inn;')], ('unknown-field',)),
        Try('a field is wider', [('c.h', '{ int in;', '{ long long in;')], ('type-mismatch',)),
        Try('a field of ours has another type of C', [(DECL, 'other: c::match', 'other: c_int'), (DECL, 'import c\n', 'import c\nimport std::c_int\n')], ()),
        Try('a type goes', [('c.h', ' match;\nenum', ' matches;\nenum')], ('unknown-type',)),
        Try('a constant goes', [('c.h', 'hold = 2, ', '')], ('unknown-name',)),
        Try('two constants are one', [('c.h', 'defer = 3', 'defer = 2')], ('overlapping-arms',))])


def as_typed():
    """Text as it stands before it is formatted: with spaces in paths, before a field's `:` and in an import."""
    low = 'pub struct Item {\n    pub n: i32,\n    pub k: i32 = 2,\n}\n\npub fn one() i32 {\n    return 1\n}\n'
    use = 'import app::low\nimport c\n\n#c(never_blocks)\npub fn go() i32 {\n    return c::in(low::one())\n}\n'
    spaced = 'import app :: low\nimport  c\n\n#c ( never_blocks )\npub fn go() i32 {\n    let i = low :: Item { n : low:: one(),\n  k\n : 2 }\n    return c :: in(i . n) + c ::match\n}\n'
    yield Trap('text that isn\'t formatted', {'kova.toml': MANIFEST, 'c.h': 'enum { match = 7 };\nstatic inline int in(int n) { return n + 1; }\n', USE: use, LOW: low}, [
        Try('spaces in paths', [(USE, None, spaced)], sliced=True),
        Try('spaces in paths, of what has another type', [(USE, None, spaced), (LOW, 'one() i32', 'one() u8')], ('type-mismatch',)),
        Try('a name between spaces is gone', [(USE, None, spaced.replace(':: one', ':: none'))], ('unknown-function',))])


def reserved_here():
    """A declaration with a name that Kova reserves, which is reported where it is declared, and an edit elsewhere."""
    one = 'pub fn one() i32 {\n    return 1\n}\n'
    for what, decl in (('a function', 'pub fn in() i32 {\n    return one()\n}\n\npub fn go() i32 {\n    return in()\n}\n'),
                       ('a field', 'pub struct Item {\n    match: i32,\n}\n\npub fn (i: Item).go() i32 {\n    return i.match + one()\n}\n'),
                       ('a method', 'pub struct Item {\n    n: i32,\n}\n\npub fn (i: Item).test() i32 {\n    return i.n + one()\n}\n')):
        files = {'kova.toml': MANIFEST, DECL: decl, 'src/one.kova': one, USE: 'pub fn plain() u32 {\n    return 1\n}\n'}
        yield Trap(f'{what} with a name that Kova reserves', files, [
            Try('a body elsewhere', [('src/one.kova', 'return 1', 'return 2')], ('reserved-word',)),
            Try('a type elsewhere', [('src/one.kova', 'i32', 'u8')], ('reserved-word',))], quiet=False)
    decl = 'pub fn inn() i32 {\n    return one()\n}\n\npub fn go() i32 {\n    return inn()\n}\n'
    yield Trap('a name becomes one that Kova reserves', {'kova.toml': MANIFEST, DECL: decl, 'src/one.kova': one}, [
        Try('where it is declared', [(DECL, 'fn inn', 'fn in')], ('reserved-word',)),
        Try('everywhere', [(DECL, 'fn inn', 'fn in'), (DECL, 'return inn', 'return in')], ('reserved-word',))])


def carried():
    """What a C header changes in a file that never says `c::`, by each thing that carries a C type or value there. No
    Kova text is edited."""
    header = """typedef struct { int a; int b; } app_pair;
typedef int app_num;
typedef int app_tag;
enum { APP_WIDE = 3 };
static inline app_num app_count(void) { return 4; }
"""
    longer = ('c.h', 'typedef int app_num;', 'typedef long long app_num;')
    pointer = ('c.h', 'typedef int app_tag;', 'typedef char *app_tag;')
    start = 'import c\n\n'
    holder = start + 'struct Holder {\n    tag: c::app_tag,\n}\n'
    # What holds a pointer of C is a handle, and nothing may copy that out of it.
    copies = 'fn (h: {}).go() bool {{\n    let t = h.{}\n    return t == h.{}\n}}\n'
    for name, body, decl, *tried in (
            ('a field', 'struct Count {\n    n: i32,\n}\n\nfn (h: Counted).go() Count {\n    return Count{ n: h.n }\n}\n',
             start + 'struct Counted {\n    n: c::app_num,\n}\n', ('its type is a longer one', [longer], 'type-mismatch')),
            ('a field, by a literal', 'fn go(n: i32) Counted {\n    return Counted{ n: n }\n}\n',
             start + 'struct Counted {\n    n: c::app_num,\n}\n', ('its type is a longer one', [longer], 'type-mismatch')),
            ('a constant', 'fn go() i32 {\n    return MOST_WIDE\n}\n', start + 'const MOST_WIDE: c::app_num = 3\n', ('its type is a longer one', [longer], 'type-mismatch')),
            ('a constant of a constant', 'const LESS_WIDE: i32 = MOST_WIDE\n\nfn go() i32 {\n    return LESS_WIDE\n}\n', start + 'const MOST_WIDE: c::app_num = 3\n',
             ('its type is a longer one', [longer], 'type-mismatch')),
            ('a default', 'struct Top {\n    h: Counted = Counted{ .. },\n}\n\nfn go() i32 {\n    let t = Top{ .. }\n    return t.h.n\n}\n',
             start + 'struct Counted {\n    n: c::app_num = 3,\n}\n', ('its type is a longer one', [longer], 'type-mismatch')),
            ('what a function takes', 'fn go(n: i32) i32 {\n    take(n)\n    return n\n}\n', start + 'fn take(n: c::app_num) {\n    if n == 0 {\n        panic("none")\n    }\n}\n',
             ('it is a longer number', [longer], 'type-mismatch')),
            ('what a function gives', 'fn go() i32 {\n    return count()\n}\n', start + '#c(never_blocks)\nfn count() c::app_num {\n    return c::app_count()\n}\n',
             ('it is a longer number', [longer], 'type-mismatch')),
            ('a property', copies.format('Holder', 'tag', 'tag'), holder, ('it is a pointer', [pointer], 'handle-pointer')),
            ('a property, two types down', copies.format('Outer', 'holder.tag', 'holder.tag'), holder + '\nstruct Outer {\n    holder: Holder,\n}\n', ('it is a pointer', [pointer], 'handle-pointer')),
            ('a property, by a type with parameters', copies.format('Outer', 'left.inner.tag', 'left.inner.tag'), holder + '\nstruct Left<T> {\n    inner: T,\n}\n\nstruct Outer {\n    left: Left<Holder>,\n}\n',
             ('it is a pointer', [pointer], 'handle-pointer')),
            ('a size', 'fn (all: Many).go() usize {\n    return all.pairs.len()\n}\n\nstruct Most {\n    all: [1000]Many,\n}\n',
             start + 'struct Many {\n    pairs: [1000000]c::app_pair,\n}\n', ('it is past what any type may have', [('c.h', '{ int a; int b; }', '{ int a; int b[1000000]; }')], 'type-too-big'))):
        made = trap(f'C header, by {name}', body, decl, *tried)
        # No public function of a package's first module may take or give what C declares.
        made.files = {path: re.sub('pub fn (take|count)', r'fn \1', text) for path, text in made.files.items()} | {'c.h': header}
        yield made
    # An alias can't carry one.
    for what, of in (('a type', 'app_pair'), ('a number', 'app_num')):
        yield Trap(f'C header, by an alias of {what}', {'kova.toml': MANIFEST, DECL: 'pub fn one() u32 {\n    return 1\n}\n', 'c.h': header}, [
            Try('it is refused', [(DECL, None, f'import c\n\npub type Alias = c::{of}\n')], ('c-in-type-alias',))])


def rules():
    """An edit for each rule that no other here needs: it was taken out of the compiler, and nothing noticed."""
    # Bodies with parameters of types are read for each use, so who uses one learns of what that uses.
    yield trap('three functions', 'fn (p: Holder).go() String {\n    return outer(p.item, p.item)\n}\n',
               'fn inner<T>(_: T, _: T) String {\n    return "x"\n}\n', 
               ('the last of them makes a type too big', [('    return "x"\n', '    let all = List<[1125899906842624]T>.new()\n    return "${all.len()}"\n')], 'type-too-big'),
               more={'src/outer.kova': 'fn outer<T>(x: T, y: T) String {\n    return inner(x, y)\n}\n',
                     'src/item.kova': ITEM + HOLDER})
    # A name in the head of an interface, that neither who calls it nor who has its value writes.
    face = 'interface Sink {\n    fn (x: Self).put(n: Num) u32\n}\n\nstruct Tub implements Sink {\n    n: u32,\n}\n\nfn (t: Tub).put(n: Num) u32 {\n    return t.n + u32(n)\n}\n'
    yield trap('interface with an alias', 'fn go(s: Sink, n: u16) u32 {\n    return s.put(n)\n}\n', 'type Num = u16\n',
               ('it names another type', [('= u16', '= u8')], 'type-mismatch'), more={'src/face.kova': face})
    # Calls that no text shows.
    guard = 'import std\nimport c\n\nstruct Guard implements std::Cleanup {\n    n: i32,\n}\n\n#c(never_blocks)\nfn (g: mut Guard)->cleanup() {\n    c::app_free(g.n)\n}\n'
    made = trap('cleanup that calls C', '#c(never_blocks)\nfn (g: own Guard).go() i32 {\n    let h = own g\n    return h.n\n}\n', guard,
                ('it calls C no more', [('import c\n', ''), ('#c(never_blocks)\n', ''), ('    c::app_free(g.n)\n', '    g.n = 0\n')], 'c-call-mark'))
    made.files |= {'c.h': 'static inline void app_free(int n) { (void)n; }\n'}
    yield made
    made = trap('calls of C', 'fn (p: Holder).go() u32 {\n    return p.item.n\n}\n', ITEM + HOLDER,
                ('a field gets another name', [('n: u32', 'm: u32')], 'unknown-field', 'same places'),
                more={'src/calls.kova': 'import c\n\n#c(never_blocks)\nfn first() i32 {\n    return c::app_one()\n}\n\n#c(never_blocks)\nfn second() i32 {\n    return first()\n}\n'})
    made.files |= {'c.h': 'static inline int app_one(void) { return 1; }\n'}
    yield made
    yield trap('operator of two types', 'fn (p: Holder).go() u32 {\n    return (p.item + p.other).n\n}\n',
               'fn (a: Item) + (b: Other) Item {\n    return Item{ n: a.n + b.k }\n}\n\nfn spare() u32 {\n    return 1\n}\n',
               ('it goes', [('pub fn (a: Item) + (b: Other) Item {\n    return Item{ n: a.n + b.k }\n}\n\n', '')], 'operand-type'),
               ('it gives another type', [('Other) Item {\n    return Item{ n: a.n + b.k }', 'Other) Other {\n    return Other{ k: a.n + b.k }')], 'cannot-check'),
               more={'src/item.kova': ITEM + 'struct Other {\n    k: u32,\n}\n\nstruct Holder {\n    item: Item,\n    other: Other,\n}\n'})
    # The function that an interface asks for lies in another file than the type.
    yield trap('interface met in another file', 'interface Named {\n    fn (x: Self).size() u32\n}\n\nstruct Item implements Named {\n    n: u32,\n}\n',
               'fn (i: Item).size() u32 {\n    return i.n\n}\n',
               ('its function gives another type', [('size() u32 {\n    return i.n', 'size() u64 {\n    return u64(i.n)')], 'mismatched-function'),
               ('its function goes', [('pub fn (i: Item).size() u32 {\n    return i.n\n}\n', 'pub fn other() u32 {\n    return 1\n}\n')], 'missing-function'))
    # What is wrong stands on the nested struct, and the one that is exported asks.
    yield trap('a nested struct of an exported one', 'fn (p: Pair).made() Inner {\n    return p.inner\n}\n', 'pub export c struct Inner {\n    n: i32,\n}\n',
               ('a field gets a name that C has', [('n: i32', 'int: i32')], 'export-name'), more={'src/pair.kova': 'pub export c struct Pair {\n    pub inner: Inner,\n}\n'})
    yield trap('modules', 'fn go() u32 {\n    return 1\n}\n', 'fn spare() u32 {\n    return 1\n}\n',
               ('a new import closes a ring', [('src/aa/aa.kova', 'pub fn one', 'import app::bb\n\npub fn two() u32 {\n    return bb::one()\n}\n\npub fn one')], 'import-cycle'),
               more={'src/aa/aa.kova': 'fn one() u32 {\n    return 1\n}\n', 'src/bb/bb.kova': 'import app::aa\n\nfn one() u32 {\n    return aa::one()\n}\n'})


def own_heads():
    """A body whose own head names what changed: it no longer fits it, and nobody that uses it has to say so."""
    alias = 'type Num = u16\n'
    other = [('= u16', '= u8')]
    yield trap('own result by an alias', 'fn go(n: u16) Num {\n    return n\n}\n', alias, ('it names another type', other, 'type-mismatch'))
    yield trap('own parameter by an alias', 'fn go(n: Num) u16 {\n    let m: u8 = u8(1)\n    return n + take(n) + u16(m)\n}\n\nfn take(n: u16) u16 {\n    return n\n}\n', alias, ('it names another type', [('= u16', '= u32')], 'type-mismatch'))
    yield trap('own result by an alias, one file', 'fn spare() u32 {\n    return 1\n}\n', alias + '\nfn go(n: u16) Num {\n    return n\n}\n', ('it names another type', other, 'type-mismatch'))
    yield trap('own result by a constant', 'fn go(n: [2]u8) [SIZE_OF]u8 {\n    return n\n}\n', 'const SIZE_OF: usize = 2\n', ('it is another number', [('= 2', '= 3')], 'type-mismatch'))
    yield trap('own result by two aliases', 'fn go(n: u16) Second {\n    return n\n}\n', 'type Num = u16\n', ('the first names another type', other, 'type-mismatch'), more={'src/second.kova': 'type Second = Num\n'})
    yield trap('own iterator by an alias', 'iterator go(n: u16) Num {\n    yield n\n}\n', alias, ('it names another type', other, 'type-mismatch'))
    yield trap('own receiver field by an alias', 'fn (p: Holder).go() u16 {\n    return p.num\n}\n', alias, ('it names another type', [('= u16', '= u32')], 'type-mismatch'), more={'src/holder.kova': 'struct Holder {\n    num: Num,\n}\n'})


def values_in_heads():
    """A constant's value or a default writes what changed: it is checked as a body is, though nobody edited it."""
    item = 'struct Item {\n    n: u32 = 1,\n}\n'
    kind = 'enum Kind {\n    Blue,\n    Red,\n}\n'
    literal = (('one more field', [('    n: u32 = 1,\n', '    n: u32 = 1,\n    m: u32,\n')], 'missing-field'),
               ('no default any more', [(' = 1', '')], 'missing-field'))
    given = (('another type', [('n: u32 = 1', 'n: bool = true')], 'type-mismatch'), ('another name', [('n: u32 = 1', 'k: u32 = 1')], 'unknown-field'))
    gone = ('a variant goes', [('    Red,\n', '    Rad,\n')], 'unknown-variant')
    for where, head in (('a constant', 'const TOP: %s = %s\n'), ("a field's default", 'struct Top {\n    h: %s = %s,\n}\n')):
        yield trap(f'literal of defaults in {where}', head % ('Item', 'Item{ .. }'), item, *literal)
        yield trap(f'literal in {where}', head % ('Item', 'Item{ n: 2 }'), item, literal[0], *given)
        yield trap(f'literal in a list in {where}', head % ('[2]Item', '[Item{ .. }, Item{ n: 3 }]'), item, *literal)
        yield trap(f'variant in {where}', head % ('Kind', 'Kind.Red'), kind, gone)
        yield trap(f'constant in {where}', head % ('u8', 'MOST'), 'const MOST: u8 = 3\n', ('another type', [('u8 = 3', 'u32 = 300')], 'type-mismatch'))
    yield trap('a default of defaults', 'struct Top {\n    h: Holder = Holder{ .. },\n}\n\nfn go() Top {\n    return Top{ .. }\n}\n', item, *literal,
               more={'src/holder.kova': 'struct Holder {\n    item: Item = Item{ .. },\n}\n'})


def made_in_heads():
    """A value in a head is of the type written there or of one inside that, at any depth, so an index says nothing else
    of it. First what would break this: it is refused. Then changes inside, that only who holds a type hears of."""
    config = 'struct Config {\n    size: u32 = 3,\n    on: bool = false,\n}\n\nenum Kind implements std::Equality {\n    Blue,\n    Red {\n        n: u32,\n    },\n}\n\n' \
        'const BASE_CONFIG: Config = Config{ .. }\n\nconst SOME_KIND: Kind = Kind.Blue\n\nfn (c: Config).total() u32 {\n    return c.size\n}\n\nfn (_: Kind).total() u32 {\n' \
        '    return 1\n}\n\nfn sized(_: u32, _: Config) u32 {\n    return 1\n}\n'
    values = (('a field of a literal', 'u32', '3', 'Config{ .. }.size'), ('a field of a constant', 'u32', '3', 'BASE_CONFIG.size'),
              ('a function of a literal', 'u32', '3', 'Config{ .. }.total()'), ('a function of a variant', 'u32', '3', 'Kind.Blue.total()'),
              ('a function that takes one', 'u32', '3', 'sized(1, Config{ .. })'), ('a comparison', 'bool', 'true', 'SOME_KIND == Kind.Blue'),
              ('an item of a list', 'u32', '3', '[Config{ .. }][0].size'), ('how many are in a list', 'usize', '3', '[Config{ .. }].len()'),
              ('a text of one', 'String', '"a"', '"${BASE_CONFIG.size}"'), ('a choice', 'u32', '3', 'if SOME_KIND == Kind.Blue { 1 } else { 2 }'))
    for where, head in (('a constant', 'const MOST_ALL: %s = %s\n'), ("a field's default", 'struct Top {\n    h: %s = %s,\n}\n')):
        yield Trap(f'made on the way in {where}', {'kova.toml': MANIFEST, DECL: public('import std\n\n' + config), USE: public(head % ('u8', '1'))}, [
            Try(what, [(USE, None, public(head % (type_, value)))], ('constant-value',)) for what, type_, _, value in values])
    item, name = 'struct Item {\n    n: u32 = 1,\n}\n\n', '    n: u32 = 1,\n'
    holder = item + 'struct Holder {\n    item: Item = Item{ .. },\n}\n\n'
    kind = item + 'enum Holder {\n    None,\n    Some {\n        item: Item,\n    },\n}\n\nconst SOME_ITEM: Item = Item{ .. }\n\n'
    edits = (('an owner inside', [(name, name + '    all: List<u32> = List<u32>.new(),\n')], 'constant-type'),
             ('a cleanup inside', [('pub struct Item {', 'import std\n\npub struct Item implements std::Cleanup {'),
                                   (name + '}\n', name + '}\n\npub fn (i: mut Item)->cleanup() {\n    i.n = 0\n}\n')], 'constant-type'))
    for what, decl, type_, value in (('nested literals', holder, 'Holder', 'Holder{ .. }'), ('a payload', kind, 'Holder', 'Holder.Some{ item: SOME_ITEM }'),
                                     ('a list of them', holder, '[2]Holder', '[Holder{ .. }, Holder{ .. }]'),
                                     ('an absent field', item + 'struct Holder {\n    item: ?Item = null,\n}\n\n', 'Holder', 'Holder{ .. }')):
        yield trap(f'{what} in a constant', f'const TOP_ALL: {type_} = {value}\n', decl, *edits)


def without_value():
    """A body that depends on a type it has no value of, by each way there is. An interface that a type implements is in
    `sets` and `declarations`, one that a value is passed for in `sets`."""
    named = 'interface Named {\n    fn (x: Self).name() String\n}\n'
    yield trap('a constraint', 'fn go<T: Named>(x: T, y: T) String {\n    let s: String = x.name()\n    return "${s}${y.name()}"\n}\n', named,
               ('what it asks for gives something else', [('.name() String', '.name() u32')], 'type-mismatch'),
               ('it asks for it no more', [('    fn (x: Self).name() String\n', '    fn (x: Self).other() String\n')], 'unknown-function'))
    item = 'import std\n\nstruct Item implements std::Equality {\n    n: u32,\n}\n\ntype Nick = Item\n'
    loses = ('it loses an interface', [('import std\n\n', ''), (' implements std::Equality', '')], 'unmet-constraint')
    count = {'src/count.kova': 'import std\n\nfn count<T: std::Equality>() usize {\n    return List<T>.new().len()\n}\n'}
    yield trap('an argument of a call', 'fn go() usize {\n    return count<Item>()\n}\n', item, loses, more=count)
    yield trap('an argument of a call, by an alias', 'fn go() usize {\n    return count<Nick>()\n}\n', item, loses, more=count)
    yield trap('an argument of a call, in another type', 'fn go() usize {\n    return count<Left<Nick>>()\n}\n', item, loses,
               more=count | {'src/left.kova': 'import std\n\nstruct Left<T> implements std::Equality if T: std::Equality {\n    inner: T,\n}\n'})
    num = 'type Num = u16\n'
    other = ('it names another type', [('= u16', '= u32')], 'type-mismatch')
    yield trap('what a number is converted to', 'fn go(n: u64) u16 {\n    return Num(n)\n}\n', num, other)
    yield trap('what a pointer is cast to', 'import std::ptr\n\nfn go(p: ?Ptr<u8>) ?Ptr<u16> {\n    let q: ?Ptr<Num> = ptr::cast(p)\n    return q\n}\n', num, other)
    yield trap('what a function value takes', 'fn (h: Holder).go(n: u16) u32 {\n    let f = h.take\n    return f(n)\n}\n', num, other,
               more={'src/holder.kova': 'struct Holder {\n    take: fn(Num) u32,\n}\n'})
    yield trap('a type only named', 'fn go() usize {\n    return List<Item>.new().len()\n}\n', item,
               ('it has another name', [('struct Item', 'struct Thing'), ('= Item', '= Thing')], 'unknown-type'))


def constraints():
    """A body or a head that depends on what constrains a type parameter, by each place where that stands. In all but the
    first few it has no value of the type that has the parameter. Neither an interface nor its functions, nor an alias,
    can have parameters. Then an alias that only the head of what the body names has."""
    named = 'interface Named {\n    fn (x: Self).name() String\n}\n'
    crate = {'src/crate.kova': named + '\nfn tell<T: Named>(x: T, y: T) String {\n    return "${x.name()}${y.name()}"\n}\n\nstruct Crate<T: Ranked> {\n    inner: T,\n}\n'}
    ranked = 'interface Ranked {\n    fn (x: Self).rank() u32\n}\n'
    extends = ranked.replace(' {', ' extends Named {', 1)
    less = [(' extends Named', '')]
    yield trap('a constraint of its type', 'fn (b: Crate<T>).go() u32 {\n    return b.inner.rank()\n}\n', ranked,
               ('what it asks for gives something else', [('.rank() u32', '.rank() i32')], 'type-mismatch', 'same places'), more=crate)
    yield trap('a constraint of its type, by what it extends', 'fn (b: Crate<T>).go() String {\n    return b.inner.name()\n}\n', extends,
               ('it extends it no more', less, 'unknown-function'), more=crate)
    yield trap('a constraint of its type, for another', 'fn (b: Crate<T>).go() String {\n    return tell(b.inner, b.inner)\n}\n', extends,
               ('it extends it no more', less, 'unmet-constraint'), more=crate)
    sized = {'src/crate.kova': 'struct Crate<T: Ranked> {\n    inner: List<T>,\n}\n'}
    signed = ('what it asks for gives something else', [('.rank() u32', '.rank() i32')], 'type-mismatch', 'same places')
    yield trap('a constraint of its type, of a known size', 'fn (b: Crate<T>).go() u32 {\n    return b.inner[0].rank()\n}\n', ranked, signed, more=sized)
    yield trap('a constraint of its type, without a value of it', 'fn Crate<T>.go(x: T, y: T) u32 {\n    return x.rank() + y.rank()\n}\n', ranked, signed,
               ('the inherited constraint disappears', [('interface Ranked', 'interface Other')], ('unknown-interface', 'type-parameter')), more=crate)
    threads = ('import std\n\nfn (b: Crate<T>).go(io: std::Io) u32 {\n    let n: u32\n    taskgroup (io) {\n        n = spawn read(b.inner)\n    }\n    return n\n}\n\n'
               'fn read(x: Ranked) u32 {\n    return x.rank()\n}\n')
    yield trap('a constraint of its type, across tasks', threads, 'import std\n\n' + ranked.replace(' {', ' extends std::AnyThread {', 1),
               ('it may not cross threads', [('import std\n\n', ''), (' extends std::AnyThread', '')], 'thread-bound'), more=crate)
    sizes = '\nfn count<T: Named>() usize {\n    return List<T>.new().len()\n}\n'
    wide = {'src/crate.kova': named + sizes + '\nstruct Crate<T: Ranked> {\n    inner: T,\n}\n\nstruct Bin<T> implements Named if T: Named {\n    inner: T,\n}\n\n'
            'fn (b: Bin<T: Named>).name() String {\n    return b.inner.name()\n}\n'}
    lost = ('it extends it no more', less, 'unmet-constraint')
    yield trap('a constraint of its own', 'fn go<T: Ranked>() usize {\n    return count<T>()\n}\n', extends, lost, more=wide)
    yield trap('a constraint, for an argument alone', 'fn Crate<T>.go() usize {\n    return count<T>()\n}\n', extends, lost, more=wide)
    yield trap('a constraint, in another type', 'fn Crate<T>.go() usize {\n    return count<Bin<T>>()\n}\n', extends, lost, more=wide)
    yield trap('a constraint, in two other types', 'fn Crate<T>.go() usize {\n    return count<Bin<Bin<T>>>()\n}\n', extends, lost, more=wide)
    ranks = 'fn Crate<T>.go(x: T, y: T) u32 {\n    return x.rank() + y.rank()\n}\n'
    placed = 'interface Placed extends Ranked {\n    fn (x: Self).place() u32\n}\n'
    for what, decl, constraint in (('the first of two', named, 'Ranked & Named'), ('the second of two', named, 'Named & Ranked'), ('by another interface', placed, 'Placed'),
                                   ('by two other interfaces', placed + '\ninterface Found extends Placed {\n    fn (x: Self).found() u32\n}\n', 'Found'),
                                   ('by one of two others', named + '\n' + placed, 'Named & Placed')):
        yield trap(f'a constraint, {what}', ranks, ranked, signed, more={'src/crate.kova': decl + f'\nstruct Crate<T: {constraint}> {{\n    inner: T,\n}}\n'})
    yield trap('a constraint, for an argument, by another interface', 'fn Crate<T>.go() usize {\n    return count<Bin<T>>()\n}\n', extends, lost,
               more={'src/crate.kova': wide['src/crate.kova'].replace('T: Ranked', 'T: Placed') + '\n' + placed})
    # Heads.
    outer = {'src/crate.kova': named + '\nstruct Crate<T: Named> {\n    inner: T,\n}\n\nstruct Outer<T: Ranked> {\n    inner: T,\n}\n\nstruct Item implements Ranked {\n    n: u32,\n}\n\n'
             'fn (i: Item).name() String {\n    return "${i.n}"\n}\n\nfn (i: Item).rank() u32 {\n    return i.n\n}\n'}
    for what, use in (('a field', 'struct Other<T: Ranked> {\n    inner: Crate<T>,\n}\n'), ('a field, of a type', 'struct Other {\n    inner: Crate<Item>,\n}\n'),
                      ('a function', 'fn Outer<T>.go(x: List<Crate<T>>) usize {\n    return x.len()\n}\n'), ('an alias', 'type Nick = Crate<Item>\n'),
                      ('a function of an interface', 'interface Source {\n    fn (x: Self).get() Crate<Item>\n}\n')):
        yield trap(f'a constraint, in the head of {what}', use, extends, lost, more=outer)
    alias = {'src/crate.kova': 'type Rank = Ranked\n\nstruct Crate<T: Rank> {\n    inner: T,\n}\n'}
    yield trap('a constraint, by an alias', ranks, ranked, signed, more=alias)
    # Neither the static method nor its caller writes the constraint. The caller doesn't even name Crate.
    bound = trap('an inherited constraint changes through an alias', ranks, 'type Rank = Ranked\n',
                 ('it grants a different method', [('Rank = Ranked', 'Rank = Named')], 'unknown-function'),
                 more={'src/crate.kova': 'struct Crate<T: Rank> {\n    inner: T,\n}\n',
                       'src/item.kova': ranked + '\n' + named + '\nstruct Item implements Ranked, Named {\n    n: u32,\n}\n\n'
                       'fn (i: Item).rank() u32 {\n    return i.n\n}\n\nfn (i: Item).name() String {\n    return "${i.n}"\n}\n'})
    bound.files['src/main.kova'] = 'type Box = Crate<Item>\n\nfn main() {\n    let x = Item{ n: 1 }\n    if Box.go(x, x) != 2 {\n        panic("rank")\n    }\n}\n'
    yield bound
    yield trap('a constraint of an iterator', 'iterator (b: Crate<T>).go() u32 {\n    for x in b.inner {\n        yield x.rank()\n    }\n}\n', ranked, ('what it asks for gives something else', signed[1], 'type-mismatch', 'same places'), more=sized)
    yield trap('a constraint of an operator', 'fn (a: Crate<T>) == (b: Crate<T>) bool {\n    let n: u32 = a.inner[0].rank()\n    return n == b.inner[0].rank()\n}\n', ranked, signed,
               more={'src/crate.kova': 'import std\n\nstruct Crate<T: Ranked> implements std::Equality {\n    inner: List<T>,\n}\n'})

    # An alias that the body doesn't name, by what it does name.
    num, other = 'type Num = u16\n', ('it names another type', [('= u16', '= u32')], 'type-mismatch')
    first = 'const FIRST: Num = 9\n'
    row = '\nstruct Row {\n    n: Num = FIRST,\n}\n'
    for what, use, more in (('a constant', 'fn go() u16 {\n    return FIRST\n}\n', first),
                            ('a constant, for a local', 'fn go() u16 {\n    let n: u16 = FIRST\n    return n\n}\n', first),
                            ('a list in a constant', 'fn go() u16 {\n    return ALL[1]\n}\n', 'const ALL: [2]Num = [1, 2]\n'),
                            ('two constants', 'fn go() u16 {\n    return SECOND\n}\n', first + 'const SECOND: Num = FIRST\n'),
                            ('a constant of a constant', 'fn go() u16 {\n    return SECOND.n\n}\n', first + 'const SECOND: Row = Row{ n: FIRST }\n' + row),
                            ('a default', 'fn go() u16 {\n    return (Row{ .. }).n\n}\n', first + row),
                            ('a default in a constant', 'fn go() u16 {\n    return SECOND.n\n}\n', first + 'const SECOND: Row = Row{ .. }\n' + row),
                            ('an alias in a constant', 'fn go() u16 {\n    return SECOND[0]\n}\n', 'type Pair = [2]Num\n\nconst SECOND: Pair = [1, 2]\n')):
        yield trap(f'an alias, by {what}', use, num, other, more={'src/first.kova': more})


def hidden():
    """A type that holds what changed looks the same: its parameter or another member of it hides the change."""
    sender = ('import std\n\nstruct Item {\n    out: std::Sender<u8>,\n}\n\nfn make_item() Item {\n    let ch = std::Channel<u8>.new(1)\n'
              '    return Item{ out: ch.sender.clone() }\n}\n')
    holder = ('struct Holder {\n    n: u32,\n    item: Item,\n}\n\nfn make_holder() Holder {\n    return Holder{ n: 0, item: make_item() }\n}\n\n'
              'fn (h: mut Holder)->touch(x: u32) {\n    h.n += x\n}\n')
    receives = ('import std\n\nfn go(cpu: std::Cpu) u32 {\n    let ch = std::Channel<u32>.new(1)\n    (own ch.sender).close()\n    var h = make_holder()\n'
                '    var n: u32 = 0\n    for let x = ch.receiver.receive(cpu) {\n        n += x\n        h->touch(x)\n    }\n    return n\n}\n')
    other = ('it sends another type', [('Sender<u8>', 'Sender<u32>'), ('Channel<u8>', 'Channel<u32>')], 'receive-holds-sender')
    yield trap('hidden sender', receives, sender, other, more={'src/holder.kova': holder})
    # What the type is to who holds it stays the same, and nobody but the function has the name.
    yield trap('a function of a type in another file', 'fn (i: Item).size() u32 {\n    return i.n\n}\n', 'struct Item {\n    pub n: u32,\n    pub all: List<u32>,\n    pub label: String,\n}\n',
               ('a field gets its name', [('pub all: List<u32>,\n', 'pub all: List<u32>,\n    pub size: List<u32>,\n')], 'field-function'),
               ('another field gets it', [('pub label', 'pub size')], 'field-function'), more={'src/third.kova': 'fn (i: mut Item)->touch() {\n    i.n = 2\n}\n'})
    # `Self` is a word that no rule looks for as a name.
    yield trap('a type with a reserved word for its name', 'interface Sized {\n    fn (x: Self).size() u32\n}\n', 'struct Item {\n    n: u32,\n}\n',
               ('it is `Self`', [('pub struct Item', 'struct Self')], 'reserved-word'))
    outer = ('struct Outer {\n    n: u32,\n    h: Holder,\n}\n\nfn make_outer() Outer {\n    return Outer{ n: 0, h: make_holder() }\n}\n\n'
             'fn (h: mut Outer)->touch(x: u32) {\n    h.n += x\n}\n')
    yield trap('hidden sender, two types up', receives.replace('make_holder', 'make_outer'), sender, other,
               more={'src/holder.kova': holder.split('\n\nfn (h')[0] + '\n', 'src/outer.kova': outer})
    grows = ('it gets a list', [('    n: u32,\n', '    n: List<u32>,\n')], 'move-parameter')
    go = 'fn go(_: u32, h: Holder<u32>) Holder<u32> {\n    return h\n}\n'
    low = 'struct Low<T> {\n    a: T,\n    n: u32,\n}\n'
    yield trap('hidden by a parameter', go, low, grows, more={'src/holder.kova': 'struct Holder<T> {\n    low: Low<T>,\n}\n'})
    yield trap('hidden by a parameter, two types up', go.replace('Holder', 'Outer'), low, grows,
               more={'src/holder.kova': 'struct Holder<T> {\n    low: Low<T>,\n}\n', 'src/outer.kova': 'struct Outer<T> {\n    h: Holder<T>,\n}\n'})
    yield trap("a plain type hidden by its holder's parameter", go, 'struct Item {\n    n: u32,\n}\n', grows,
               more={'src/holder.kova': 'struct Holder<T> {\n    a: T,\n    item: Item,\n}\n'})


def together():
    """Two changes in one edit: what the second adds must be looked for as well, where the first was looked for already."""
    decl = 'const COUNT: usize = 1\n\ntype Num = usize\n\nstruct Pair {\n    left: u32,\n    right: u32,\n}\n'
    left = ('    left: u32,\n', '    left: u8,\n')
    body = 'fn side(_: u32, s: Side) usize {\n    return s.left\n}\n'
    for what, member, change, says in (('a number', 'left: usize = COUNT', ('COUNT: usize = 1', 'COUNT: usize = 2'), ()),
                                       ('an alias', 'left: Num', ('Num = usize', 'Num = u32'), 'type-mismatch')):
        side = f'struct Side {{\n    {member},\n}}\n'
        for order, use in (('the body first', body + '\n' + side), ('the type first', side + '\n' + body)):
            yield trap(f'{what} and a member, {order}', use, decl, ('both', [change, left], says), ('it alone', [change], says))


def closed():
    """What a type is by what it holds, where another part of it is that already."""
    held = 'struct Outer {\n    g: Guard,\n}\n\nfn make() Outer {\n    return Outer{ g: Guard{ n: 1 } }\n}'
    yield trap('a held guard', 'import app::low\n\nfn work() {}\n\nfn go() {\n    hold low::make() {\n        work()\n    }\n}\n',
               GUARD.replace('fn make() Guard {\n    return Guard{ n: 1 }\n}', held),
               ('the first function on a value', [('pub fn make()', 'pub fn (g: Guard).count() u32 {\n    return g.n\n}\n\npub fn make()')], 'cannot-check'), low=True)
    crate = 'struct Crate<T> {\n    pub v: T,\n    a: [8]u64,\n}\n\n'
    outer = 'struct Outer<T> {\n    pub held: Crate<T>,\n}\n\n'
    make = 'Crate<u32>{ v: 1, a: [8]u64.filled(0) }'
    grown = [('    a: [8]u64,\n', '    a: [8]u64,\n    h: List<u8> = List<u8>.new(),\n'), ('filled(0) }', 'filled(0), .. }')]
    use = 'import app::low\n\nfn go() u32 {\n    let x = low::make()\n    var y = x\n    y.VALUE += 1\n    return x.VALUE + y.VALUE\n}\n'
    for what, decl, name, value, given in (('a parameter hides an owner', crate, 'Crate', 'v', make),
                                           ('a parameter hides an owner, one down', crate + outer, 'Outer', 'held.v', 'Outer<u32>{ held: ' + make + ' }')):
        yield trap(what, use.replace('VALUE', value), decl + f'fn make() {name}<u32> {{\n    return {given}\n}}\n',
                   ('a field that owns', grown, 'own-missing'), low=True)

    yield trap('a clock in a constant', 'import app::low\n\nconst SPOT: low::Holder = low::Holder{ .. }\n\nfn go() u32 {\n    return SPOT.n\n}\n',
               'import std\n\nenum Deep {\n    A,\n    B {\n        d: std::Duration,\n    },\n}\n\nstruct Holder {\n    pub n: u32 = 1,\n    pub deep: Deep = Deep.A,\n}\n',
               ('a variant with one', [('    B {\n        d: std::Duration,\n    },\n', '    B {\n        d: std::Duration,\n    },\n    C {\n        at: std::Instant,\n    },\n')], 'constant-type'), low=True)

    # A mark is needed by who reaches C through the cleanup or the `format` of what it holds.
    mark = '#c(never_blocks)\n'
    call, plain = '    c::app_note(1)\n', '    x.n = 0\n'
    decl = 'import c\nimport std\n\nstruct Item implements std::Cleanup {\n    n: u32,\n}\n\n' + mark + 'fn (x: mut Item)->cleanup() {\n' + plain + call + '}\n\n' \
        'struct Outer {\n    item: Item,\n}\n\nfn make() Outer {\n    return Outer{ item: Item{ n: 1 } }\n}\n\nfn (o: Outer).size() u32 {\n    return o.item.n\n}\n'
    made = trap('a mark for a cleanup', 'import app::low\n\n' + mark + 'pub fn go() u32 {\n    let x = low::make()\n    return x.size()\n}\n', decl,
                ('it calls C no more', [(call, ''), (mark, ''), ('import c\n', '')], 'c-call-mark'), low=True)
    made.files |= {'c.h': 'static inline void app_note(int n) { (void)n; }\n', 'src/aside.kova': 'pub fn aside() u32 {\n    return 1\n}\n'}
    made.tries.append(Try('a body that has nothing to do with it', [('src/aside.kova', 'return 1', 'return 2')], silent=True))
    yield made

    inner = 'pub export c struct Inner {\n    n: i32,\n}\n\npub export c struct Pair {\n    pub inner: Inner,\n}\n\nfn make() Pair {\n    return Pair{ inner: Inner{ n: 1 } }\n}\n'
    made = trap('C gets what holds an exported one', 'import app::low\nimport c\n\n' + mark + 'fn go() {\n    var x = low::make()\n    c::app_fill(mut x)\n}\n', inner,
                ('it is exported no more', [('pub export c struct Pair', 'pub struct Pair')], 'c-context'), low=True)
    made.files |= {'c.h': 'static inline void app_fill(void *p) { (void)p; }\n'}
    yield made
    yield trap('a ring through an instance', 'import app::low\n\nstruct Holder {\n    deep: low::Crate<low::Deep>,\n}\n', 'struct Deep {\n    n: u32,\n}\n\nstruct Crate<T> {\n    n: u32,\n    p: ?u32,\n    v: List<T>,\n}\n',
               ('a type in itself', [('    n: u32,\n}\n\npub struct Crate', '    n: u32,\n    c: Crate<Deep>,\n}\n\npub struct Crate'), ('v: List<T>', 'v: T')], 'recursive-type'), low=True)

    made = trap('unused but for a call of its bound', 'interface Wide {\n    fn (w: Self).wide() u32\n}\n\nfn same<T: Wide>(a: T, b: T) u32 {\n    return a.wide() + b.wide()\n}\n',
                'struct Item implements Wide {\n    n: u32,\n}\n\nfn (i: Item).wide() u32 {\n    return i.n\n}\n\nfn (i: Item).go() u32 {\n    return same(i, i)\n}\n',
                ('its last call goes', [('return same(i, i)', 'return i.n')], 'unused-function'))
    made.files = {path: text.replace('pub fn same', 'fn same') for path, text in made.files.items()}
    yield made


def used_in_bodies():
    """What only bodies of other files use is no less used when none of them is checked again."""
    item = 'struct Item {\n    a: u32 = 1,\n    b: u32 = 2,\n}\n\nconst MOST: u32 = 3\n'
    use = 'pub fn go() usize {\n    let all = List<Item>.new()\n    return all.len() + usize(MOST)\n}\n'
    swap = [(DECL, '    a: u32 = 1,\n    b: u32 = 2,\n', '    b: u32 = 2,\n    a: u32 = 1,\n')]
    yield Trap('used in a body alone', {'kova.toml': MANIFEST, USE: use, DECL: item}, [Try('its fields trade places', swap), Try('one more field', [(DECL, '    b: u32 = 2,\n', '    b: u32 = 2,\n    c: u32 = 3,\n')])])


def places():
    """What lies between a place that a call gives and the part of it that is assigned: the body has no value of it."""
    decl = 'struct Row {\n    n: u32,\n    one: Access,\n    many: List<Access>,\n}\n\nstruct Table {\n    rows: List<Row>,\n}\n\nfn (t: mut Table)->row(i: usize) mut Row in t {\n    return t.rows[i]\n}\n\nstruct Access {\n    open: bool,\n}\n'
    for what, to in [('a field', 'one'), ('an item', 'many[1]')]:
        yield trap(f'{what} in what a call gives', f'fn (t: mut Table)->go() {{\n    t->row(0).{to}.open = true\n}}\n', decl, ('it has another type', [('open: bool', 'open: u32')], 'type-mismatch'))
        # A function literal counts its own parameters and locals.
        write = f'fn(u: mut Table) {{ u->row(0).{to}.open = true }}'
        for where, call in ('a function literal', f'each(1, mut t, {write})'), ('a literal in one', f'each(1, mut t, fn(w: mut Table) {{ each(2, mut w, {write}) }})'):
            yield trap(f'{what} in what a call gives, in {where}', f'fn each(_: u32, t: mut Table, f: fn(mut Table)) {{\n    f(mut t)\n}}\n\nfn (t: mut Table)->go() {{\n    let first: u32 = t.rows[0].n\n    let next: u32 = first + 1\n    {call}\n    t.rows[0].n = next\n}}\n', decl, ('it has another type', [('open: bool', 'open: u32')], 'type-mismatch'))


def open_defaults():
    """A generic body that leaves out a field whose default is of a type parameter is checked for each instance."""
    use = ('import std\nimport app::low\n\nstruct Own<T: std::Integer> {\n    low: T = 3,\n    n: u32,\n}\n\nfn past<T: std::Integer>(x: T) u32 {\n    let o = Own<T>{ n: 1, .. }\n'
           '    let s = low::make()\n    var a = s\n    a->bump()\n    if o.low == x && a.zero() {\n        return 1\n    }\n    if s.zero() {\n        return 2\n    }\n    return o.n\n}\n\n'
           'fn take() u32 {\n    return past(u8(1))\n}\n')
    decl = 'struct Inner {\n    n: ?u32 = null,\n}\n\nfn make() Inner {\n    return Inner{ .. }\n}\n\nfn (i: Inner).zero() bool {\n    return i.n == null\n}\n\nfn (i: mut Inner)->bump() {\n    i.n = null\n}\n'
    yield trap('values of a body with an open default', use, decl, ('what it copies owns something', [('?u32', '?List<u32>')], 'own-missing'), low=True)


def called_by_language():
    """A function of a type that the language calls by itself, called by name where the type has none of its own."""
    use = 'fn (h: Holder).go(out: mut String) {\n    h.format(mut out)\n}\n'
    yield trap('`format` by its name', use, 'struct Holder {\n    n: u32,\n}\n',
               ('the type gets one', [('    n: u32,\n}\n', '    n: u32,\n}\n\npub fn (h: Holder).format(out: mut String, n: u32) {\n    out->append("${h.n + n}")\n}\n')], 'argument-count'),
               ('it holds what isn\'t shown', [('pub struct Holder {\n    n: u32,', 'import std\n\npub struct Holder {\n    n: std::Mutex<u32>,')], 'format-mutex'))
    # What the held type has for functions is nobody's question while all of it can be shown.
    yield trap('`format` by its name, of what holds a type', use, 'struct Part {\n    n: u32,\n}\n\nstruct Holder {\n    part: Part,\n}\n',
               ('what it holds isn\'t shown', [('pub struct Part {\n    n: u32,', 'import std\n\npub struct Part {\n    n: std::Mutex<u32>,')], 'format-mutex'))


def named_by_tables():
    """Functions that only an interface's table, or the instance of a function, names: who leads there says nothing of them."""
    decl = 'interface Shown {\n    fn (s: Self).show(n: u32) u32\n}\n\nstruct Item implements Shown {\n    n: u32,\n}\n'
    show = 'pub fn (i: Item).show(n: u32) u32 {\n    return i.n + n\n}\n'
    for what, by, call in ('table', 's: Shown', 'x'), ('instance', 's: []T', '[x]'):
        of, one = ('<T: Shown>', 's[0]') if what == 'instance' else ('', 's')
        use = f'fn by{of}({by}, n: u32) u32 {{\n    return {one}.show(n)\n}}\n\nfn go(n: u32) u32 {{\n    let x = Item{{ n: n }}\n    return by({call}, n)\n}}\n'
        made = trap(f'a function that an {"interface's table" if what == "table" else what} names', use, decl, more={'src/show.kova': show, 'src/idle.kova': 'fn idle() u32 {\n    return 1\n}\n'})
        made.tries = [Try('it goes to another file', [('src/show.kova', None, None), ('src/new.kova', None, show)], sliced=True),
                      Try('its body is another', [('src/show.kova', '+ n', '+ n + 1')], sliced=True)]
        yield made


def part_of_others():
    """An operator's body is part of the code of whoever uses it, though a check of that asks only for its head."""
    side = 'struct Side {\n    n: u32,\n}\n\nfn (a: Side) + (b: Side) Side {\n    return Side{ n: a.n + b.n }\n}\n'
    made = trap('an operator in the code of others', 'fn go(n: u32) u32 {\n    let sum = Side{ n: n } + Side{ n: 2 }\n    return sum.n\n}\n', side,
                ('its body is another', [('a.n + b.n', 'a.n + b.n + 1')], ()))
    made.files['cmd/made/main.kova'] = 'import app\n\nfn main() {\n    if app::go(3) == 5 {\n        panic("five")\n    }\n}\n'
    for t in made.tries:
        t.sliced = True
    yield made


def twice():
    """A name that is looked for because of one change, before another makes a second thing of that name differ."""
    yield trap('a name sought twice', 'fn (s: Side).go() [3]u8 {\n    return s.left\n}\n', 'const SIZE_OF: usize = 3\n\nstruct Pair {\n    left: u32,\n}\n',
               ('both change', [('= 3', '= 4'), ('left: u32', 'left: u64')], 'type-mismatch'), more={'src/wide.kova': 'struct Side {\n    left: [SIZE_OF]u8,\n}\n'})


def seldom():
    """What few edits do, so that no other program here asks the rules for it."""
    read = '\n\nfn read(p: Ptr<u8>) u8 {\n    return ptr::read(p)\n}\n'
    exported = 'import std::ptr\n\npub export c struct {} {{\n    n: usize,\n}}'
    points = [('    n: usize,\n', '    n: Ptr<u8>,\n')]
    yield trap('an exported number, moved', 'import app::low\n\nstruct Holder {\n    raw: low::Raw,\n}\n\nfn (h: Holder).go() Holder {\n    return h\n}\n',
               exported.format('Raw') + read, ('it becomes a pointer', points, 'move-parameter'), low=True)
    yield trap('an exported number, spawned', 'import std\n\nstruct Two {\n    h: Holder,\n}\n\nfn (_: Two).one() u32 {\n    return 1\n}\n\nfn (t: Two).go(io: std::Io) u32 {\n'
               '    let n: u32\n    taskgroup (io) {\n        n = spawn t.one()\n    }\n    return n\n}\n', exported.format('Holder') + read, ('it becomes a pointer', points, 'thread-bound'))
    one = 'fn other() u32 {\n    return 1\n}\n'
    yield trap('a name that the compiler looks up', 'fn go() usize {\n    let a: [_]u32 = [1, 2]\n    return a.len()\n}\n', one,
               ('a type gets it', [('pub fn other', 'pub struct List {\n    n: u32,\n}\n\npub fn other')], 'builtin-name'))
    yield trap('a type gets a parameter', 'fn (_: Holder).go() usize {\n    return 1\n}\n', ITEM + HOLDER,
               ('what another holds', [('Item {\n    n: u32,', 'Item<T> {\n    n: T,')], 'type-arguments'))
    yield trap('a module goes', 'import app::low\n\nfn go() u32 {\n    return low::other()\n}\n', one, ('with its only file', [(LOW, None, None)], 'unknown-module'), low=True)
    yield trap('a program arrives', 'fn go() u32 {\n    return 1\n}\n', one,
               ('beside the library', [('cmd/tool/main.kova', None, 'import app\n\nfn main() {\n    let x: u32 = app::go()\n    panic("${x}")\n}\n')], ()))
    # Its `main` stands beside what the edit reaches, and isn't checked again for that.
    tool = {'cmd/tool/main.kova': 'import app\n\nfn main() {\n    let x: u32 = run()\n    panic("${x}")\n}\n\nfn run() u32 {\n    return app::go()\n}\n'}
    yield Trap('a program beside the library', {'kova.toml': MANIFEST, USE: 'pub fn go() u32 {\n    return 1\n}\n'} | tool,
               [Try('what it calls gives something else', [(USE, 'go() u32', 'go() i32')], ('type-mismatch',), sliced=True)])
    # The caller that nobody edits hands on more than its callee now needs.
    more = '    if io.cancelled() {\n        return 1\n    }\n'
    yield trap('authority', 'import std\n\nfn work(io: std::Io) usize {\n    return outer(io)\n}\n',
               'import std\n\nfn outer(io: std::Io) usize {\n    return inner(io)\n}\n\nfn inner(io: std::Io) usize {\n' + more + '    let cpu = io.cpu()\n    return cpu.parallelism()\n}\n',
               ('it needs less', [(more, '')], 'least-authority'))
    # Taking a function value suppresses a warning at the parameter, not in the caller.
    by_value = '    let f: fn(std::Io) usize = inner\n    return f(io)'
    yield trap('a saved authority candidate', 'import std\n\nfn work(io: std::Io) usize {\n' + by_value + '\n}\n',
               'import std\n\nfn inner(io: std::Io) usize {\n    let cpu = io.cpu()\n    return cpu.parallelism()\n}\n',
               ('still taken after a move', [('pub fn inner', '// moved\npub fn inner')], ()),
               ('no longer taken after a move', [('pub fn inner', '// moved\npub fn inner'),
                                                (USE, by_value, '    return inner(io)')], 'least-authority'))
    made = trap('C arrives', 'fn go() i32 {\n    return other()\n}\n', 'fn other() i32 {\n    return 1\n}\n',
                ('its first import, and another header', [(DECL, None, 'import c\n\n#c(never_blocks)\npub fn other() i32 {\n    return c::app_one()\n}\n'), ('c.h', 'return 1', 'return 2')], ()))
    made.files |= {'c.h': 'static inline int app_one(void) { return 1; }\n'}
    yield made
    # A build makes the code of a function with a mark each time, so it checks a body that nobody edited, whose reach is two files away.
    mark, call = '#c(never_blocks)\n', '    return c::app_one()\n'
    marked = trap('a mark in a program', mark + 'fn go() i32 {\n    return go_on()\n}\n', 'import app::low\n\nfn go_on() i32 {\n    return low::last()\n}\n',
                  ('what it leads to calls C no more', [(LOW, call, '    return 1\n'), (LOW, mark, ''), (LOW, 'import c\n\n', '')], 'c-call-mark'),
                  ('that calls C twice', [(LOW, 'return c::app_one()', 'return c::app_one() + c::app_one()')], ()),
                  ('that isn\'t called any more', [('return low::last()', 'return 1'), ('import app::low\n\n', '')], 'c-call-mark'),
                  ('the header has a number instead', [('c.h', 'static inline int app_one(void) { return 1; }', '#define app_one 1')], ('c-call',)),
                  ('the header has another body', [('c.h', 'return 1', 'return 2')], ()),
                  ('one beside it', [('src/aside.kova', 'return 1', 'return 2')], ()),
                  more={LOW: 'import c\n\n' + mark + 'fn last() i32 {\n' + call + '}\n', 'src/aside.kova': 'fn aside() i32 {\n    return 1\n}\n'})
    marked.files |= {'c.h': 'static inline int app_one(void) { return 1; }\n',
                     'cmd/tool/main.kova': 'import app\n\nfn main() {\n    let x: i32 = app::go() + app::aside()\n    if x == 0 {\n        panic("none")\n    }\n}\n'}
    yield marked
    unmarked = trap('no mark in a program', 'fn go() i32 {\n    return go_on()\n}\n', 'import app::low\n\nfn go_on() i32 {\n    return low::last()\n}\n',
                    ('what it leads to begins to call C', [(LOW, None, 'import c\n\n' + mark + 'pub fn last() i32 {\n' + call + '}\n')], ()), more={LOW: 'fn last() i32 {\n    return 1\n}\n'})
    unmarked.files |= {k: marked.files[k] for k in ('c.h',)} | {'cmd/tool/main.kova': marked.files['cmd/tool/main.kova'].replace(' + app::aside()', '')}
    yield unmarked
    # What a rule of `stale.kova` or `changes.kova` alone would find, if any did.
    ring = {'kova.toml': MANIFEST, 'src/use.kova': 'import app::one\n\npub fn go() u32 {\n    return one::left()\n}\n', 'src/one/one.kova': 'pub fn left() u32 {\n    return 1\n}\n\npub fn right() u32 {\n    return 2\n}\n',
            'src/two/two.kova': 'import app::three\n\npub fn left() u32 {\n    return 1\n}\n\npub fn right() u32 {\n    return three::left()\n}\n',
            'src/three/three.kova': 'import app::one\n\npub fn left() u32 {\n    return 1\n}\n\npub fn right() u32 {\n    return one::right()\n}\n'}
    yield Trap('a ring of three modules', ring, [Try('two of them not edited, nor what closes it used', [('src/one/one.kova', 'pub fn left() u32 {\n    return 1\n}\n', 'import app::two\n\npub fn left() u32 {\n    return two::left()\n}\n')], ('import-cycle',))])
    # The fix of a missing `io` names who calls the function, through all levels; none of them is edited.
    chain = {'kova.toml': MANIFEST, 'src/low/low.kova': 'pub fn leaf(n: u32) u32 {\n    return n\n}\n\npub struct Item {\n    n: u32,\n}\n\npub fn (i: Item).leaf() u32 {\n    return i.n\n}\n\npub fn make() Item {\n    return Item{ n: 1 }\n}\n',
             'src/mid/mid.kova': 'import app::low\n\npub fn middle(n: u32) u32 {\n    return low::leaf(n) + low::make().leaf()\n}\n\npub fn aside() u32 {\n    return 1\n}\n',
             'src/main.kova': 'import app::mid\nimport std\nimport std::stdout\n\nfn upper() u32 {\n    return mid::middle(2)\n}\n\nfn main(io: std::Io) {\n    if stdout::print("${upper() + mid::aside()}", io).error != null {}\n}\n'}
    say = [('src/low/low.kova', 'pub fn leaf(n: u32)', 'import std::stdout\n\npub fn leaf(n: u32)')]
    yield Trap('who calls it', chain, [Try('a function wants io', say + [('src/low/low.kova', '    return n\n', '    stdout::print("x", io)\n    return n\n')], ('unknown-name',)),
                                       Try('a function of a type does', say + [('src/low/low.kova', '    return i.n\n', '    stdout::print("x", io)\n    return i.n\n')], ('unknown-name',))])
    # A function that only an interface asked for, of a type that nothing leads to but its name.
    asked = {'kova.toml': MANIFEST, 'src/face.kova': 'interface Named {\n    fn (x: Self).name() u32\n    fn (x: Self).age() u32\n}\n',
             'src/item.kova': 'struct Item implements Named {\n    n: u32,\n}\n\nfn (i: Item).name() u32 {\n    return i.n\n}\n\nfn (i: Item).age() u32 {\n    return i.n + 1\n}\n\nfn (i: Item).other() u32 {\n    return i.n + 2\n}\n',
             'src/main.kova': 'import std\nimport std::stdout\n\nfn read(n: Named) u32 {\n    return n.name() + n.age()\n}\n\nfn main(io: std::Io) !std::IoError {\n    let i = Item{ n: 1 }\n    try stdout::print("${read(i)} ${i.other()}", io)\n}\n'}
    yield Trap('what only an interface asks for', asked, [
        Try('it asks for less', [('src/face.kova', '    fn (x: Self).age() u32\n', ''), ('src/main.kova', ' + n.age()', '')], ('unused-function',)),
        Try('the type implements it no more', [('src/item.kova', ' implements Named', ''), ('src/main.kova', '${read(i)} ', '${i.name()} '), ('src/main.kova', 'fn read(n: Named) u32 {\n    return n.name() + n.age()\n}\n\n', ''),
                                                 ('src/face.kova', 'interface', 'pub interface')], ('unused-function',)),
        Try('the type gets a field', [('src/item.kova', '    n: u32,\n', '    n: u32,\n    m: u32 = 1,\n')], ())])
    # The fix of a variant without its enum names every enum that has it.
    yield trap('a variant alone', 'fn go(n: u32) u32 {\n    return n\n}\n', 'pub enum Kind {\n    Blue,\n    Red,\n}\n\npub enum Level {\n    Low,\n    Red,\n}\n',
               ('two enums have it', [(USE, '    return n\n', '    let k = Red\n    return n\n')], 'bare-variant'), ('one has it', [(USE, '    return n\n', '    let k = Low\n    return n\n')], 'bare-variant'))
    face = 'interface Named {\n    fn (x: Self).name() String\n}\n\nstruct Item implements Named {\n    n: u32,\n}\n'
    yield trap('what an interface asks for', face, 'fn (i: Item).name() String {\n    return "${i.n}"\n}\n',
               ('it gives something else', [('.name() String {\n    return "${i.n}"', '.name() u32 {\n    return i.n')], 'mismatched-function'))
    for name in ('List', 'Slice', 'String', 'expect_equality', 'expect_order', 'y'):
        yield trap(f'the name `{name}`', 'fn go(a: []u32) usize {\n    let all: [_]u32 = [1, 2]\n    return a.len() + all.len() + "a".len()\n}\n', one,
                   ('a function gets it', [('pub fn other', f'fn {name}(n: u32) u32 {{\n    return n\n}}\n\npub fn other')], ()))
    # A mark for C holds as long as anything is reached that calls it, by a function that nobody writes too.
    mark = '#c(never_blocks)\n'
    note = 'import c\nimport std\n\nstruct Part implements std::Equality, std::Format {\n    n: u32,\n}\n\nfn (a: Part) == (b: Part) bool {\n    return noted(a.n) == noted(b.n)\n}\n\n' \
        'fn (p: Part).format(out: mut String) {\n    out->append("${noted(p.n)}")\n}\n\n' + mark + 'fn noted(n: u32) u32 {\n    c::app_note(1)\n    return n\n}\n\n' \
        'struct Item implements std::Equality {\n    part: Part,\n}\n\nstruct Outer implements std::Equality {\n    item: Item,\n}\n'
    equal, text = 'pub fn (a: Part) == (b: Part) bool {\n    return noted(a.n) == noted(b.n)\n}\n\n', 'pub fn (p: Part).format(out: mut String) {\n    out->append("${noted(p.n)}")\n}\n\n'
    for what, body in (('two compared', 'fn (o: Outer).go(p: Outer) bool {\n    return o == p\n}\n'), ('the text of one', 'fn (o: Outer).go() String {\n    return "${o}"\n}\n')):
        made = trap(f'a mark for {what}', mark + body, note,
                    ('it calls C no more', [(equal, equal.replace('noted(a.n) == noted(b.n)', 'a.n == b.n')), (text, text.replace('noted(p.n)', 'p.n'))], 'c-call-mark'),
                    ('nobody writes it any more', [(equal, ''), (text, ''), (', std::Format', '')], 'c-call-mark'))
        made.files |= {'c.h': 'static inline void app_note(int n) { (void)n; }\n', 'src/aside.kova': 'pub fn aside() u32 {\n    return 1\n}\n'}
        made.tries.append(Try('a body that has nothing to do with it', [('src/aside.kova', 'return 1', 'return 2')], silent=True))
        yield made
    own = 'fn (i: Item).hash() u64 {\n    return u64(i.n)\n}'
    yield trap('what its fields give it', 'import app::low\n\nfn go() u64 {\n    let x = low::make()\n    return x.hash()\n}\n',
               'import std\n\nstruct Item implements std::Equality, std::Hash {\n    n: u32,\n}\n\nfn make() Item {\n    return Item{ n: 1 }\n}\n',
               ('its own, not public', [('pub fn make()', own + '\n\npub fn make()')], ()), ('its own, that changes it', [('pub fn make()', 'pub ' + own.replace('(i: Item).', '(i: mut Item)->') + '\n\npub fn make()')], ()), low=True)
    yield trap('a field like what it has', 'fn (h: Holder).go() Holder {\n    return h.clone()\n}\n', 'struct Holder {\n    n: List<u32>,\n}\n', ('it is named `clone`', [('    n: List<u32>,\n', '    n: List<u32>,\n    clone: u32,\n')], ()))
    yield trap('a generic body has it', 'fn (h: Holder).go() u32 {\n    return both(u32(1), u32(2), h) + both(u8(1), u8(2), h)\n}\n', ITEM + HOLDER,
               ('it gets an owner', [(IN_ITEM, IN_ITEM + '    names: List<String> = List<String>.new(),\n')], 'move-field'),
               more={'src/both.kova': 'fn both<T>(a: own T, b: own T, h: Holder) u32 {\n    var all = List<T>.new()\n    all->push(own a)\n    all->push(own b)\n    var x = h.item\n    x.n += u32(all.len())\n    return x.n\n}\n'})
    # What a type leads to is asked before it is said that the type holds itself.
    node = 'type Inner = u32\n\nc struct Node {\n    nodes: Inner,\n}\n'
    yield trap('a C type in an array', 'fn (n: Node).go() u32 {\n    return n.nodes\n}\n', node,
               ('it holds itself, by an alias', [('type Inner = u32', 'type Inner = [1]Node')], 'recursive-type'))


# Two types that differ in one function alone: that of `Grow` has a bigger `Grow`, without end. It has a message only where
# something that is reached leads to an instance.
def growing(name, body, implements=' implements std::Equality, std::Hash if T: std::Clone'):
    return (f'struct {name}<T>{implements} {{\n    inner: T,\n    n: u32,\n}}\n\nfn (a: {name}<T>) == (b: {name}<T>) bool {{\n    return a.n == b.n\n}}\n\n'
            f'fn (a: {name}<T: std::Clone>).hash() u64 {{\n    {body}\n}}\n')


FINE, GROWS = 'return a.n.hash()', 'let x = Grow<Grow<T>>{ inner: a.clone(), n: a.n }\n    return x.n.hash()'


def derived():
    """What is compiled for a value though nobody writes it: its type's own functions, and those of all that it holds."""
    std, both = 'import std\n\n', growing('Fine', FINE) + '\n' + growing('Grow', GROWS)
    shell = '\nstruct Shell {\n    n: u32,\n    g: Fine<u8>,\n}\n'
    go = 'fn go() usize {\n    let x = List<Shell>.new()\n    return x.len()\n}\n'
    test = {'src/use.test.kova': 'test "go" {\n    go()\n}\n'}
    says = 'endless-instance'

    def made(name, use, decl, *tries, more=test):
        return trap(name, use, std + decl, *tries, more=more)

    field = ('a field has another type', [('g: Fine<u8>', 'g: Grow<u8>')], says)
    yield made('own functions of a field', go, both + shell, field)
    yield made('own functions of a field, for an absent value', 'fn go() u32 {\n    let x: ?Shell = null\n    if x != null {\n        return x.n\n    }\n    return 0\n}\n', both + shell, field)
    yield made('own functions of what a constant holds', 'const ONE: Shell = Shell{ n: 1, .. }\n\nfn go() u32 {\n    return ONE.n\n}\n',
               both + shell.replace('Fine<u8>', 'Fine<u8> = Fine<u8>{ inner: 1, n: 2 }'),
               ('a field has another type', [('g: Fine<u8> = Fine<u8>{', 'g: Grow<u8> = Grow<u8>{')], says))
    crate = '\nstruct Crate<T> {\n    v: T,\n    g: Fine<T>,\n}\n'
    inner = ('a field has another type', [('g: Fine<T>', 'g: Grow<T>')], says)
    yield made('own functions of what a type argument leads to', go.replace('Shell', 'Crate<u8>'), both + crate, inner)
    yield made('own functions of an instance in a field', go, both + crate + shell.replace('Fine', 'Crate'), inner)
    body = ('the body of one', [(FINE, GROWS)], says)
    yield made('own function', go, growing('Grow', FINE) + shell.replace('Fine', 'Grow'), body)
    part = '\nfn (a: Grow<T: std::Clone>).part() u64 {\n    return a.n.hash()\n}\n'
    yield made('what an own function calls', go, growing('Grow', 'return a.part()') + part + shell.replace('Fine', 'Grow'), body)
    cleaned = ('struct Grow<T> implements std::Cleanup {\n    inner: ?T,\n    n: List<u32>,\n}\n\nfn (a: mut Grow<T>)->cleanup() {\n    a.n->clear()\n}\n')
    yield made('cleanup', go, cleaned + shell.replace('Fine', 'Grow'),
               ('its body', [('    a.n->clear()\n', '    let x = Grow<Grow<T>>{ inner: null, n: List<u32>.new() }\n    a.n->push(u32(x.n.len()))\n')], says))
    shown = 'struct Grow<T> implements std::Format {\n    inner: T,\n    n: u32,\n}\n\nfn (a: Grow<T>).format(out: mut String) {\n    out->append("${a.n}")\n}\n'
    yield made('format', 'fn go() String {\n    return "${List<Shell>.new()}"\n}\n', shown + shell.replace('Fine', 'Grow'),
               ('its body', [('    out->append("${a.n}")\n', '    let x: ?Grow<Grow<T>> = null\n    out->append("${x}${a.n}")\n')], says))
    # Nothing is said of an instance that nothing reaches.
    grown = shell.replace('Fine', 'Grow')
    idle = {'src/use.test.kova': 'test "go" {}\n'}
    calls = [('src/use.test.kova', '{}', '{\n    go()\n}')]
    yield made('own functions of what nothing led to', go, both + grown, ('a test calls it', calls, says), more=idle)
    yield made('own functions of what nothing led to, by another', go + '\nfn far() usize {\n    return go()\n}\n', both + grown,
               ('a test calls it', [('src/use.test.kova', '{}', '{\n    far()\n}')], says), more=idle)
    hashed = ('struct Shell implements std::Equality, std::Hash {\n    n: u32,\n}\n\nfn (a: Shell) == (b: Shell) bool {\n    return a.n == b.n\n}\n\n'
              'fn (a: Shell).hash() u64 {\n    return part(a.n)\n}\n\nfn part(n: u32) u64 {\n    let x: ?Fine<u8> = null\n    if x == null {\n        return u64(n)\n    }\n    return 1\n}\n')
    yield made('what an own function calls, of no parameter', go, both + '\n' + hashed, ('the body of that', [('?Fine<u8>', '?Grow<u8>')], says))


def callers():
    """Who calls the function that a message is in, and who calls that in turn, as its fix gives each of them a parameter."""
    decl = 'struct Pile {\n    n: u32 = 0,\n}\n\nfn (p: mut Pile)->next() u32 {\n    p.n += 1\n    return p.n\n}\n'
    top = 'fn (p: mut Pile)->top() u32 {\n    let a: u32 = p.n + 1\n    return p->middle() + a\n}\n'
    low = {'src/way.kova': 'fn (p: mut Pile)->middle() u32 {\n    return p->low()\n}\n\nfn (p: mut Pile)->low() u32 {\n    return p->next()\n}\n'}
    takes_io = ('what it calls takes io', [('pub struct Pile', 'import std\n\npub struct Pile'), ('->next() u32 {\n', '->next(io: std::Io) u32 {\n')], 'argument-count')
    yield trap('callers of a function on a value', top, decl, takes_io, more=low)
    # Who calls is told by the text, so a call of another function of the name is named too.
    slept = ('it sleeps', [('    p.n += 1\n', '    p.n += 1\n    io.sleep(1ms)\n')], 'unknown-name')
    step = {'src/step.kova': 'interface Step {\n    fn (s: mut Self)->next() u32\n}\n'}
    heap = {'src/heap.kova': decl.replace('Pile', 'Heap')}
    yield trap('callers of an interface\'s function of the name', 'fn go(s: mut Step) u32 {\n    return s->next()\n}\n', decl, slept, more=step)
    yield trap('callers of another type\'s function of the name', 'fn go(_: u32, p: mut Heap) u32 {\n    return p->next()\n}\n', decl, slept, more=heap)
    yield trap('callers of the library\'s function of the name', 'fn go(xs: mut List<u32>) {\n    xs->push(1)\n}\n', decl.replace('next()', 'push(_: u32)'), slept)
    # The first message reads the bodies of its own file while that is open; the second needs one of them after it is closed.
    yield trap('callers in a file that was closed', 'fn (p: mut Pile)->one() u32 {\n    return p->next() + p->top()\n}\n\n' + top.replace('middle', 'low'), decl, takes_io,
               more={'src/way.kova': 'fn (p: mut Pile)->low() u32 {\n    return p->next()\n}\n'})


def on_the_wire():
    """`serialize` and `deserialize`: the compiler writes a type's own, which leads to those of its fields, each in a file of its own."""
    says, crates, shells = 'endless-instance', 'src/crate.kova', 'src/shell.kova'
    read = ('Deserialize', 'fn Grow<T: serde::Deserialize>.deserialize(d: mut serde::Deserializer) Grow<T>!serde::DeserializeError {\n    BODY\n    return Grow<T>{ inner: null, n: x }\n}\n',
            'let x = try u32.deserialize(mut d)', 'let x = (try Crate<T>.deserialize(mut d)).n',
            'import std::json\nimport std::serde\n\nfn go(s: String) Shell!serde::DocumentError {\n    return try json::deserialize<Shell>(s.clone())\n}\n',
            'test "go" {\n    testing::expect(go("{}").error != null)\n}\n')
    write = ('Serialize', 'fn (a: Grow<T: serde::Serialize>).serialize(s: mut serde::Serializer) !serde::SerializeError {\n    BODY\n}\n',
             'try a.n.serialize(mut s)', 'try Crate<T>{ n: a.n, more: null }.serialize(mut s)',
             'import std::json\nimport std::serde\n\nfn go(_: u8, x: Shell) String!serde::SerializeError {\n    return try json::serialize(x)\n}\n',
             'test "go" {\n    testing::expect(go(1, Shell{ n: 1, g: null }).error == null)\n}\n')
    for does, own, plain, grows, use, test in read, write:
        head = 'import std::serde\n\n'
        grow = f'struct Grow<T> implements serde::{does} if T: serde::{does} {{\n    inner: ?T,\n    n: u32,\n}}\n\n{own}'
        crate = f'struct Crate<T> implements serde::{does} if T: serde::{does} {{\n    n: u32 #key("n"),\n    more: ?List<T> #key("more"),\n}}\n'
        shell = f'struct Shell implements serde::{does} {{\n    n: u32 #key("n"),\n    g: ?List<Grow<u32>> #key("g"),\n}}\n'
        closes = ('?List<T>', '?List<Grow<Crate<T>>>')

        def made(name, *tries, body=plain, crate=crate, shell=shell):
            return trap(f'{does.lower()}, {name}', use, head + grow.replace('BODY', body), *tries,
                        more={crates: head + crate, shells: head + shell, 'src/use.test.kova': 'import std::testing\n\n' + test})

        yield made('the body of one', ('it makes a bigger one', [(plain, grows)], says), crate=crate.replace(*closes))
        yield made('a field of what it makes', ('it holds a bigger one', [(crates, *closes)], says), body=grows)
        yield made('a field that leads to it', ('it holds one', [(shells, '?List<u32>', '?List<Grow<u32>>')], says), body=grows,
                   crate=crate.replace(*closes), shell=shell.replace('Grow<u32>', 'u32'))


def habit_names():
    """Types that a program names as other languages do: each file is read by whether any file of the program declares one."""
    use = 'fn at(pin: Pin<u32>) u32 {\n    return pin.on\n}\n\nfn other() u32 {\n    return 1\n}\n'
    pin, seen = 'struct Pin<T> {\n    on: T,\n}\n', 'pub struct Seen {\n    n: u32,\n}\n'
    body = (USE, 'return 1', 'return 2')
    yield Trap('a type named as a habit', {'kova.toml': MANIFEST, USE: public(use), DECL: public(pin)}, [
        Try('nothing but a body elsewhere', [body], sliced=True, silent=True),
        Try('a body that names it', [(USE, 'pin.on', 'pin.on + 1')], sliced=True),
        Try('its field gets another name', [(DECL, 'on:', 'under:')], ('unknown-field',), sliced=True),
        Try('it goes', [(DECL, None, seen)], ('box-type',)),
        Try('it gets another name', [(DECL, 'Pin', 'Needle')], ('box-type',)),
        Try('it goes to another file', [(DECL, None, seen), ('src/new.kova', None, public(pin))], sliced=True)])
    yield Trap('a type named as a habit, that arrives', {'kova.toml': MANIFEST, USE: public(use), DECL: seen},
               [Try('nothing but a body', [body], ('box-type',)), Try('it arrives', [(DECL, None, seen + '\n' + public(pin))])], quiet=False)
    # Whoever doesn't see the type is told another thing where there is one.
    inside = 'fn at() u32 {\n    let pin: Pin<u32> = made()\n    return 1\n}\n'
    for where, text in ('head', use), ('body', inside):
        yield Trap(f'a type named as a habit, not seen by a {where}', {'kova.toml': MANIFEST, USE: public(text), DECL: seen, LOW: public(pin)}, [
            Try('a body elsewhere', [(DECL, None, seen + '\npub fn far() u32 {\n    return 1\n}\n')], ('unknown-type',), sliced=where == 'body'),
            Try('it goes', [(LOW, None, seen)], ('box-type',))], quiet=False)
    # A name that no type can have, whose uses are read as the type's until it is renamed.
    for name, params, args in ('Result', '<T, E>', '<u32, u8>'), ('Box', '<T>', '<u32>'), ('Result', '', ''):
        decl = public(f'struct {name}{params} {{\n    on: u32,\n}}\n')
        using = public(f'fn at(x: {name}{args}) u32 {{\n    return x.on\n}}\n\nfn other() u32 {{\n    return 1\n}}\n')
        yield Trap(f'a type that can\'t be named so: {name}{params}', {'kova.toml': MANIFEST, USE: using, DECL: decl}, [
            Try('a body elsewhere', [body], ('reserved-name',)),
            Try('it is renamed, and its use', [(DECL, name, 'Outcome'), (USE, name, 'Outcome')]),
            Try('it is renamed', [(DECL, name, 'Outcome')], ({'Box': 'box-type', 'Result': 'result-type'}[name] if params else 'unknown-type',))],
            quiet=False)


def given_names():
    """A message that gives a local a name: another where a function of the module or an import has it. None of them is named by the body."""
    holder = 'pub struct Holder {\n    pub NAME: fn(u32) u32,\n}\n\npub fn (h: Holder).calls() u32 {\n    return h.NAME(1)\n}\n'
    body, says = [(DECL, 'return 1', 'return 2')], ('field-call',)
    files = {'kova.toml': MANIFEST, DECL: 'pub fn other() u32 {\n    return 1\n}\n'}
    takes, two = 'pub fn y() u32 {\n    return 1\n}\n', 'pub fn y() u32 {\n    return 1\n}\n\npub fn y2() u32 {\n    return 1\n}\n'
    y = files | {USE: holder.replace('NAME', 'y')}
    for name, taken in ('a function', takes), ('two functions', two):
        yield Trap(f'{name} with the name that a message gives a local', y | {'src/taken.kova': taken}, [
            Try('a body elsewhere', body, says, sliced=True), Try('it goes', [('src/taken.kova', None, 'pub fn low() u32 {\n    return 1\n}\n')], says)], quiet=False)
    yield Trap('a name that a message gives a local', y, [Try('a function gets it', [(DECL, None, files[DECL] + '\n' + takes)], says)], quiet=False)
    uses = '\n#c(never_blocks)\npub fn uses_c() i32 {\n    return i32(c::one())\n}\n'
    yield Trap('`c` as the name that a message gives a local', files | {'c.h': 'static inline int one(void) { return 1; }\n', USE: 'import c\n\n' + holder.replace('NAME', 'c') + uses}, [
        Try('a body elsewhere', body, says, sliced=True)], quiet=False)


def versions():
    """The version in the manifest, which a program has in a source made of it: no check takes it for the old one."""
    other = 'pub fn other() u32 {\n    return 1\n}\n'
    named = 'import app::kova_toml\n\npub const NAMED_VERSION: String = kova_toml::VERSION\n\npub fn go() String {\n    return "app ${kova_toml::VERSION}"\n}\n'
    goes = [('kova.toml', '0.1.0', '0.2.0')]
    yield Trap('the version of the package', {'kova.toml': MANIFEST, USE: named, DECL: other}, [
        Try('it alone', goes),
        Try('it gets longer', [('kova.toml', '0.1.0', '1.0.0-rc.10')]),
        Try('it, and the use of another name', [*goes, (USE, '${kova_toml::VERSION}', '${kova_toml::NAME}')], ('unknown-name',))])
    lib = {'lib/kova.toml': 'name = "lib"\nversion = "0.1.0"\n', 'lib/src/lib.kova': 'import lib::kova_toml\n\npub const LIB_VERSION: String = kova_toml::VERSION\n'}
    yield Trap('the version of a dependency', {'kova.toml': MANIFEST + '\n[deps]\nlib = { path = "lib" }\n', DECL: other,
                                               USE: 'import lib\n\npub fn go() String {\n    return "lib ${lib::LIB_VERSION}"\n}\n'} | lib,
               [Try('it alone', [('lib/kova.toml', '0.1.0', '0.2.0')])])


def read_by_the_compiler():
    """The `deserialize` that the compiler writes of a type reads what its fields get where a key is absent. Who calls
    for it names only the type that holds that one, or nothing of either, so a slice has it for its layout alone."""
    wire = 'implements serde::Deserialize'
    head = 'import std::serde\n\n'
    outer = head + f'pub struct Outer {wire} {{\n    pub inner: Inner #key("inner"),\n}}\n'
    inner = head + f'pub struct Inner {wire} {{\n    pub cents: u32 #key("cents"),\n    MORE\n}}\n'
    more = 'pub more: u32 = 3 #key("more"),'
    main = ('import std::json\nimport std::serde\n\nfn read(s: String) bool {\n    let got: Outer!serde::DocumentError = json::deserialize<Outer>(s.clone())\n'
            '    return got.error == null\n}\n\nfn main() u8 {\n    if read("{\\"inner\\":{\\"cents\\":5}}") {\n        return 7\n    }\n    return 1\n}\n')
    tests = {'src/read.test.kova': 'import std::testing\n\ntest "an absent key" {\n    testing::expect(read("{\\"inner\\":{\\"cents\\":5}}"))\n}\n'}
    elsewhere = ('a body elsewhere', [('src/main.kova', 'return 7', 'return 9')])

    def made(name, *tries, field=more, outer=outer, inner=inner, extra=None, cents='5'):
        files = {'kova.toml': MANIFEST, 'src/main.kova': main, 'src/outer.kova': outer, DECL: inner.replace('MORE', field)} | (extra or {}) | tests
        files = {path: text.replace(':5}', f':{cents}}}') for path, text in files.items()}
        return Trap(f'a default read by the compiler: {name}', files, [Try(what, changes) for what, changes in (elsewhere, *tries)])

    yield made('a public field', ('it is another', [(DECL, '= 3', '= 4')]), ('it goes', [(DECL, ' = 3', '')]))
    yield made('a private field', field='more: u32 = 3 #key("more"),')
    yield made('an optional with a value', field='pub more: ?u32 = 3 #key("more"),')
    yield made('a constant of another file', ('it is another', [(LOW, '= 3', '= 4')]), field='pub more: u32 = low::MOST #key("more"),',
               inner=inner.replace(head, 'import app::low\n' + head), extra={LOW: 'pub const MOST: u32 = 3\n'})
    yield made('a literal of defaults', ('one of those is another', [('src/part.kova', '= 3', '= 4')]), field='pub more: Part = Part{ .. } #key("more"),',
               extra={'src/part.kova': head + f'pub struct Part {wire} {{\n    pub n: u32 = 3 #key("n"),\n}}\n'})
    yield made('a type with parameters', cents='{\\"n\\":5}', outer=outer.replace('Inner #', 'Inner<Leaf> #'),
               inner=inner.replace(f'Inner {wire}', f'Inner<T> {wire} if T: serde::Deserialize').replace('cents: u32', 'cents: T'),
               extra={'src/leaf.kova': head + f'pub struct Leaf {wire} {{\n    pub n: u32 #key("n"),\n}}\n'})
    yield made('an interface by an alias', inner=inner.replace(wire, 'implements Reads').replace(head, ''), extra={'src/reads.kova': head + 'pub type Reads = serde::Deserialize\n'})
    yield made('in a list', outer=outer.replace('pub inner: Inner #key("inner"),', 'pub inner: Inner #key("inner"),\n    pub all: List<Inner> = List<Inner>.new() #key("all"),'))
    # The type that holds it is read by nobody before the edit.
    plain = 'pub struct Outer {\n    pub inner: Inner,\n}\n'
    text = main.replace('Outer', 'Whole')
    yield Trap('a default read by the compiler: who holds it is read since the edit', {
        'kova.toml': MANIFEST, 'src/main.kova': text, DECL: inner.replace('MORE', more), 'src/outer.kova': plain,
        'src/whole.kova': outer.replace('Outer', 'Whole').replace('Inner #', 'Plain #'),
        'src/plain.kova': head + f'pub struct Plain {wire} {{\n    pub cents: u32 #key("cents"),\n}}\n'} | tests, [
        Try('it holds one', [('src/whole.kova', 'Plain #', 'Inner #')]),
        Try('another is read', [('src/outer.kova', None, outer), ('src/main.kova', None, main)])])


def traps():
    for made in (closed, exports, nature, sets, reached, written, moved, javascript, passes, behind_errors, conditional_imports, half_finished, glued, guards, asked_for, named_at_home, declarations, asked, sizes, headers, reserved_in_c, names_in_c, as_typed, reserved_here, carried, rules, own_heads, used_in_bodies, one_last_name, halves, together, values_in_heads,
                 made_in_heads, without_value, constraints, hidden, places, open_defaults, called_by_language, named_by_tables, part_of_others, twice, seldom, derived, callers, on_the_wire, read_by_the_compiler, habit_names, given_names, versions):
        yield from made()

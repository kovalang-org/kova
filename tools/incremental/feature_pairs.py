"""Programs for reuse.py that put each way to use a value beside each way to come by it.

`leaf.kova` declares a type and is the only file edited, `mid.kova` holds a value of it in one of `WAYS`, and each file
`use_*.kova` has one body that reaches the value that way and does one thing of `USES` with it. A use names the leaf's
type only where a check writes it at a `let`, so mostly nothing in its text tells that the edit concerns it. All uses
that a check says nothing of are in one program, so one edit asks about each of them: a body with a message that a
slice didn't ask for is a wrong result, even where another message has everything checked.
"""
from copy import deepcopy
from dataclasses import dataclass, field
from functools import partial
import re

LEAF, MID, HELP = 'src/leaf.kova', 'src/mid.kova', 'src/help.kova'

# What the uses hand a value to.
HELPERS = """import std

pub enum Oops implements std::Error {
    Bad,
}

pub interface Named {
    fn (x: Self).name() u32
}

pub fn note(_: u32) {}

pub fn text(_: String) {}

pub fn sink<T>(_: T, _: T) {}

pub fn take<T>(_: own T) {}

pub fn many<T>(xs: []T) u32 {
    return u32(xs.len())
}

pub fn same<T: std::Equality>(a: T, b: T) bool {
    return a == b
}

pub fn less<T: std::Order>(a: T, b: T) bool {
    return a < b
}

pub fn hashed<T: std::Hash>(a: T, b: T) u64 {
    return a.hash() ^ b.hash()
}

pub fn twin<T: std::Clone>(a: T) T {
    return a.clone()
}

pub fn cross<T: std::AnyThread>(_: T, _: T) {}

pub fn keyed<T: std::Hash & std::Equality>(a: own T) usize {
    var all = Set<T>.new()
    all->add(own a)
    return all.len()
}

pub fn locked<T>(a: own T) {
    let m = std::Mutex<T>.new(own a)
    lock m {
        sink(m, m)
    }
}

pub fn named(x: Named) u32 {
    return x.name()
}

pub fn shown(x: std::Format) String {
    return "${x}"
}

pub fn run(f: fn() u32) u32 {
    return f()
}

pub fn apply<T>(a: T, _: T, f: fn(T) u32) u32 {
    return f(a)
}

pub fn first<T>(xs: []T) T in xs {
    return xs[0]
}
"""


@dataclass
class Leaf:
    """The type that is edited: its line, fields as (name, type, default or None, value), functions and what else is there."""
    kind: str = 'struct'
    implements: tuple = ()
    fields: tuple = ()
    functions: dict = field(default_factory=dict)
    more: str = ''
    whole: str | None = None  # instead of all that

    def text(self):
        if self.whole is not None:
            body = self.whole
        else:
            line = f' implements {", ".join(self.implements)}' if self.implements else ''
            rows = ''.join(f'    pub {n}: {t}{f" = {d}" if d is not None else ""},\n' for n, t, d, _ in self.fields)
            given = ''.join(f'{n}: {v}, ' for n, _, d, v in self.fields if d is None)
            left = '..' if any(d is not None for _, _, d, _ in self.fields) else ''
            body = f'pub struct Item{line} {{\n{rows}}}\n\npub fn Item.make() Item {{\n    return Item{{ {(given + left).rstrip(", ")} }}\n}}\n\n'
            body += '\n'.join(self.functions.values())
        uses = {'std::ptr': 'ptr::read', 'std::serde': 'serde::'}
        always = 'pub fn at(p: Ptr<u8>, _: std::Duration) u8 {\n    return ptr::read(p)\n}\n'
        text = always + '\n' + self.more + '\n' + body
        return 'import std\n' + ''.join(f'import {m}\n' for m, w in uses.items() if w in text) + '\n' + text


FUNCTIONS = {
    'size': 'pub fn (i: Item).size() u32 {\n    return i.n\n}\n',
    'grow': 'pub fn (i: mut Item)->grow(by: u32) {\n    i.n += by\n}\n',
    'may': 'pub fn (i: Item).may() u32!Oops {\n    if i.n == 0 {\n        return Oops.Bad\n    }\n    return i.n\n}\n',
    'each': 'pub iterator (i: Item).each() u32 {\n    yield i.n\n}\n',
    'last': 'pub fn (i: Item).last() ?u32 {\n    if i.n == 0 {\n        return null\n    }\n    return i.n\n}\n',
    'words': 'pub fn (i: Item).words() String in i {\n    return i.label\n}\n',
}
WRITTEN = {
    'std::Order': ('less', 'pub fn (a: Item) < (b: Item) bool {\n    return a.n < b.n\n}\n'),
    'std::Format': ('format', 'pub fn (i: Item).format(out: mut String) {\n    out->append("${i.n}")\n}\n'),
    'std::Cleanup': ('cleanup', 'pub fn (i: mut Item)->cleanup() {\n    i.n = 0\n}\n'),
    'Named': ('name', 'pub fn (i: Item).name() u32 {\n    return i.n\n}\n'),
    'std::Clone': ('clone', 'pub fn (i: Item).clone() Item {\n    var it = Item.make()\n    it.n = i.n\n    return it\n}\n'),
}
PLUS = 'pub fn (a: Item) + (b: Item) Item {\n    var it = Item.make()\n    it.n = a.n + b.n\n    return it\n}\n'
PLAIN = (('n', 'u32', '1', '1'), ('k8', 'u8', '2', '2'), ('opt', '?u32', 'null', 'null'), ('arr', '[MANY_OF]u32', '[1, 2, 3, 4]', '[1, 2, 3, 4]'),
         ('ratio', 'f64', '0.5', '0.5'), ('call', '?fn(u32) u32', 'null', 'null'))
OWNED = PLAIN + (('label', 'String', '"a"', '"a"'), ('list', 'List<u32>', 'List<u32>.new()', 'List<u32>.new()'))
MORE = 'pub const MANY_OF: usize = 4\n\npub struct Core {\n    pub c: u32 = 1,\n}\n'
SOME = {name: FUNCTIONS[name] for name in ('size', 'grow', 'may', 'each', 'last')}


def with_(leaf, *interfaces):
    leaf = deepcopy(leaf)
    leaf.implements += tuple(interfaces)
    for name in interfaces:
        if name in WRITTEN:
            leaf.functions[WRITTEN[name][0]] = WRITTEN[name][1]
    return leaf


def alias(of):
    return Leaf(whole=f'pub type Item = {of}\n', more=MORE)


ALL = ('std::Equality', 'std::Order', 'Named')
LEAVES = {
    'plain': Leaf(fields=PLAIN, functions=SOME | {'plus': PLUS}, more=MORE),
    'plain, compared': with_(Leaf(fields=tuple(f for f in PLAIN if f[0] not in ('ratio', 'call')), functions=SOME, more=MORE), 'std::Hash', *ALL),
    'an owner': Leaf(fields=OWNED, functions=FUNCTIONS, more=MORE),
    'an owner, compared': with_(Leaf(fields=tuple(f for f in OWNED if f[0] not in ('ratio', 'call')), functions=FUNCTIONS, more=MORE), *ALL),
    'a cleanup': with_(Leaf(fields=PLAIN, functions=SOME, more=MORE), 'std::Cleanup'),
    'a cleanup and a clone': with_(Leaf(fields=OWNED, functions=FUNCTIONS, more=MORE), 'std::Cleanup', 'std::Clone'),
    'its own text': with_(Leaf(fields=PLAIN, functions=SOME, more=MORE), 'std::Format'),
    'a number': alias('u32'), 'a byte': alias('u8'), 'a text': alias('String'), 'a list': alias('List<u32>'), 'a map': alias('Map<String, u32>'),
    'an array': alias('[4]u32'), 'an optional': alias('?u32'), 'a float': alias('f64'), 'a function': alias('fn(u32) u32'),
    'a struct by its name': alias('Core'), 'a time': alias('std::Duration'),
    'an enum': Leaf(whole='pub enum Item implements std::Equality {\n    One,\n    Two,\n}\n\npub fn (i: Item).size() u32 {\n    match i {\n        Item.One => return 1\n        Item.Two => return 2\n    }\n}\n', more=MORE),
    'an enum with an owner': Leaf(whole='pub enum Item {\n    One,\n    Two {\n        label: String,\n    },\n}\n\npub fn (i: Item).size() u32 {\n    match i {\n        Item.One => return 1\n        Item.Two => return u32(i.label.len())\n    }\n}\n', more=MORE),
}

# Fields that an edit adds, or gives another field's place: the type, a constant for it, and a value for a function.
KINDS = {
    'String': ('"b"', '"b"'), 'List<u32>': ('List<u32>.new()',) * 2, '?Ptr<u8>': ('null',) * 2, 'Ptr<u8>': (None, None), 'std::Mutex<u32>': (None, 'std::Mutex<u32>.new(1)'),
    'std::Instant': (None, None), 'fn(u32) u32': (None, None), 'f64': ('0.5',) * 2, 'Core': ('Core{ .. }',) * 2, 'std::Duration': ('1s', '1s'),
    'List<fn(u32) u32>': ('List<fn(u32) u32>.new()',) * 2, 'u32': ('1', '1'), 'std::Stop': (None, 'std::Stop.new()'),
}


def edits(leaf):
    """(what, text) for each edit of the leaf."""
    if leaf.whole is not None:
        for name, other in LEAVES.items():
            if other.text() != leaf.text() and (other.whole is not None or name in ('plain', 'an owner')):
                yield f'it is {name} now', other.text()
        for name, (_, v) in KINDS.items():
            yield f'it is {name} now', alias(name).text()
        if 'enum' in leaf.whole:
            for what, old, new in (('a variant more', '    One,\n', '    One,\n    More,\n'), ('a variant gone', '    One,\n', ''), ('a payload', '    One,\n', '    One {\n        all: List<u32>,\n    },\n'),
                                   ('a lock in a payload', '    One,\n', '    One {\n        all: std::Mutex<u32>,\n    },\n'), ('no equality', ' implements std::Equality', ''),
                                   ('an order', 'enum Item {', 'enum Item implements std::Order {'), ('its function takes `mut`', '(i: Item).size', '(i: mut Item)->size')):
                if old in leaf.whole:
                    changed = deepcopy(leaf)
                    changed.whole = leaf.whole.replace(old, new, 1)
                    yield what, changed.text()
        return

    def made(what, **new):
        changed = deepcopy(leaf)
        for name, value in new.items():
            setattr(changed, name, value)
        return what, changed.text()
    for kind, (default, value) in KINDS.items():
        if value is None and kind not in ('Ptr<u8>', 'std::Instant', 'fn(u32) u32'):
            continue
        # One that no function can make: `Item.make` is given it.
        if value is None:
            what, text = made(f'a field of {kind}', fields=leaf.fields + (('mx', kind, None, 'mx'),))
            yield what, text.replace('Item.make() Item', f'Item.make(mx: own {kind}) Item' if kind == 'x' else f'Item.make(mx: {kind}) Item').replace('Item.make()', 'Item.make(i.mx)' if '(i: Item).clone' in text else 'Item.make(a.mx)')
        else:
            yield made(f'a field of {kind}', fields=leaf.fields + (('mx', kind, default, value),))
    for i, (name, kind, default, value) in enumerate(leaf.fields):
        def put(*rows):
            return leaf.fields[:i] + rows + leaf.fields[i + 1:]
        yield made(f'no field {name}', fields=put())
        yield made(f'field {name} has another name', fields=put((name + '_mx', kind, default, value)))
        yield made(f'field {name} has no default', fields=put((name, kind, None, value)))
        for other in {'n': ('u64', 'i32', '?u32', 'String'), 'k8': ('u16', 'i8', 'u32', '?u8', 'f64'), 'opt': ('u32', '?u64', '??u32'), 'arr': ('List<u32>', '[4]u64', '[2]u32'),
                      'ratio': ('u32', 'f32'), 'call': ('fn(u32) u32', '?fn(u64) u32', '?c fn(u32) u32'), 'label': ('List<u8>', '?String', 'u32'), 'list': ('List<u64>', '[]u32', 'Set<u32>', 'List<String>', '[4]u32')}[name]:
            v = {'List<u32>': 'List<u32>.new()', 'List<u64>': 'List<u64>.new()', 'Set<u32>': 'Set<u32>.new()', 'List<String>': 'List<String>.new()', '[2]u32': '[1, 2]', 'List<u8>': 'List<u8>.new()',
                 'String': '"a"', '?String': 'null', 'f64': '0.5', 'f32': '0.5', '[4]u64': '[1, 2, 3, 4]', '[4]u32': '[1, 2, 3, 4]'}.get(other, 'null' if other[0] == '?' else '1')
            yield made(f'field {name} is {other}', fields=put((name, other, v, v)))
    # What the language has for each type, and what a use calls it by.
    for name in ('clone', 'hash', 'format', 'cleanup', 'error', 'len', 'value', 'filled', 'name', 'size', 'make', 'has_134'):
        yield made(f'a field {name}', fields=leaf.fields + ((name, 'u32', '1', '1'),))
        if name in ('clone', 'hash', 'format'):
            yield made(f'a field {name} that can be called', fields=leaf.fields + ((name, '?fn() u32', 'null', 'null'),))
            yield made(f'a function {name} of the type', functions=leaf.functions | {name: f'pub fn Item.{name}(_: u32) u32 {{\n    return 1\n}}\n'})
    if len(leaf.fields) > 1:
        yield made('the first field last', fields=leaf.fields[1:] + leaf.fields[:1])
    for name in ('std::Equality', 'std::Hash', *WRITTEN, 'std::AnyThread', 'std::Error', 'serde::Serialize'):
        has = name in leaf.implements
        written = WRITTEN.get(name)
        if has:
            functions = {k: v for k, v in leaf.functions.items() if not written or k != written[0]}
            yield made(f'not {name}', implements=tuple(i for i in leaf.implements if i != name), functions=functions)
            if written:
                yield made(f'not {name}, but its function', implements=tuple(i for i in leaf.implements if i != name))
        else:
            yield made(f'also {name}', implements=leaf.implements + (name,), functions=leaf.functions | ({written[0]: written[1]} if written else {}))
    for name, text in leaf.functions.items():
        def swap(new, name=name):
            return leaf.functions | {name: new}
        yield made(f'no function {name}', functions={k: v for k, v in leaf.functions.items() if k != name})
        if name in ('size', 'may', 'last', 'each', 'words'):
            yield made(f'{name} takes `mut`', functions=swap(text.replace('(i: Item).', '(i: mut Item)->').replace('{\n', '{\n    i.n += 1\n', 1)))
            yield made(f'{name} takes `own`', functions=swap(text.replace('(i: Item).', '(i: own Item).')))
            yield made(f'{name} takes a number', functions=swap(text.replace('() ', '(_: u32) ', 1)))
        if name == 'size':
            for kind, value in (('u64', 'u64(i.n)'), ('?u32', 'i.n'), ('u32!Oops', 'i.n'), ('String', '"${i.n}"')):
                yield made(f'size gives {kind}', functions=swap(text.replace('() u32', f'() {kind}').replace('i.n', value)))
            yield made('size gives nothing', functions=swap(text.replace('() u32', '()').replace('return i.n', 'note(i.n)')))
            yield made('size is an iterator', functions=swap(text.replace('pub fn', 'pub iterator').replace('return', 'yield')))
            yield made('size needs an order', functions=swap(text.replace('pub fn', '#also_mut\npub fn')))
        if name == 'grow':
            yield made('grow only reads', functions=swap(text.replace('(i: mut Item)->', '(i: Item).').replace('i.n += by', 'note(i.n + by)')))
        if name == 'each':
            yield made('each gives texts', functions=swap(text.replace('() u32', '() String').replace('i.n', '"a".clone()')))
        if name == 'may':
            yield made('may has another error', functions=swap(text.replace('!Oops', '!std::IoError').replace('Oops.Bad', 'std::IoError.NotFound')))
            yield made('may gives an optional too', functions=swap(text.replace('u32!Oops', '?u32!Oops')))
    if 'plus' in leaf.functions:
        yield made('plus gives a number', functions=leaf.functions | {'plus': 'pub fn (a: Item) + (b: Item) u32 {\n    return a.n + b.n\n}\n'})
    for what, old, new in (('the length is less', 'MANY_OF: usize = 4', 'MANY_OF: usize = 3'), ('the length is more', 'MANY_OF: usize = 4', 'MANY_OF: usize = 5')):
        one, text = made(what, more=leaf.more.replace(old, new), fields=tuple((n, t, d and ('[1, 2, 3]' if '= 3' in new else '[1, 2, 3, 4, 5]') if n == 'arr' else d, v) for n, t, d, v in leaf.fields))
        yield one, text
    for name in ('an enum', 'an enum with an owner', 'a number', 'a text', 'a list', 'an optional', 'a struct by its name'):
        yield f'it is {name} now', LEAVES[name].text()


# How a value of the leaf's type comes to a body: declarations, what stands around the use, the value as it may be read, and as it
# may be written, or None.
WAYS = {
    'a field': ('pub struct Holder {\n    pub item: Item,\n}\n', '{}', 'p.item', 'p.item'),
    'a field of a field': ('pub struct Middle {\n    pub item: Item,\n}\n\npub struct Holder {\n    pub mid: Middle,\n}\n', '{}', 'p.mid.item', 'p.mid.item'),
    'an indirect field': ('pub struct Holder {\n    pub item: indirect Item,\n}\n', '{}', 'p.item', 'p.item'),
    'an optional': ('pub struct Holder {\n    pub item: ?Item,\n}\n', 'if p.item != null {{\n{}\n}}', 'p.item', 'p.item'),
    'an optional, by a return': ('pub struct Holder {\n    pub item: ?Item,\n}\n', 'if p.item == null {{\n    return\n}}\n{}', 'p.item', 'p.item'),
    'a list': ('pub struct Holder {\n    pub items: List<Item>,\n}\n', '{}', 'p.items[0]', 'p.items[0]'),
    'an array': ('pub struct Holder {\n    pub items: [2]Item,\n}\n', '{}', 'p.items[1]', 'p.items[1]'),
    'a map': ('pub struct Holder {\n    pub items: Map<String, Item>,\n}\n', '{}', 'p.items.at("a")', 'p.items->at("a")'),
    'an entry of a map': ('pub struct Holder {\n    pub items: Map<String, Item>,\n}\n', 'for e in p.items.entries() {{\n{}\n}}', 'e.value', None),
    'a lookup': ('pub struct Holder {\n    pub items: Map<String, Item>,\n}\n', 'let x = p.items.get("a")\nif x == null {{\n    return\n}}\n{}', 'x', None),
    'a loop': ('pub struct Holder {\n    pub items: List<Item>,\n}\n', 'for x in p.items {{\n{}\n}}', 'x', None),
    'a loop that writes': ('pub struct Holder {\n    pub items: List<Item>,\n}\n', 'for x in mut p.items {{\n{}\n}}', 'x', 'x'),
    'a loop over parts': ('pub struct Holder {\n    pub items: List<Item>,\n}\n', 'for x in p.items.chunks(2) {{\n{}\n}}', 'x[0]', None),
    'a type with a parameter': ('pub struct Pair<A, B> {\n    pub left: A,\n    pub right: B,\n}\n\npub struct Holder {\n    pub pair: Pair<Item, u8>,\n}\n', '{}', 'p.pair.left', 'p.pair.left'),
    'an alias': ('pub type Other = Item\n\npub struct Holder {\n    pub item: Other,\n}\n', '{}', 'p.item', 'p.item'),
    'a view': ('pub struct Holder {\n    pub item: Item,\n}\n\n#also_mut\npub fn (h: Holder).see() Item in h {\n    return h.item\n}\n', '{}', 'p.see()', 'p->see()'),
    'a view by a name': ('pub struct Holder {\n    pub item: Item,\n}\n', 'let x = p.item\n{}', 'x', None),
    'a view that may be null': ('pub struct Holder {\n    pub items: List<Item>,\n}\n\npub fn (h: Holder).see() ?Item in h {\n    return h.items.get(0)\n}\n', 'let x = p.see()\nif x == null {{\n    return\n}}\n{}', 'x', None),
    'a function': ('pub struct Holder {\n    pub items: List<Item>,\n}\n\npub fn (h: mut Holder)->give() Item {\n    return h.items->remove_at(0)\n}\n', '{}', 'p->give()', None),
    'a result by a name': ('pub struct Holder {\n    pub items: List<Item>,\n}\n\npub fn (h: mut Holder)->give() Item {\n    return h.items->remove_at(0)\n}\n', 'let x = p->give()\n{}', 'x', None),
    'a result that is kept': ('pub struct Holder {\n    pub items: List<Item>,\n}\n\npub fn (h: mut Holder)->give() Item {\n    return h.items->remove_at(0)\n}\n', 'var x = p->give()\n{}', 'x', 'x'),
    'a result or an error': ('pub struct Holder {\n    pub items: List<Item>,\n}\n\npub fn (h: mut Holder)->may() Item!Oops {\n    let it = h.items->pop()\n    if it == null {\n        return Oops.Bad\n    }\n    return it\n}\n', 'let x = p->may()\nif x.error != null {{\n    return\n}}\n{}', 'x', None),
    'a loop that takes': ('pub struct Holder {\n    pub items: List<Item>,\n}\n\npub fn (h: mut Holder)->next() ?Item {\n    return h.items->pop()\n}\n', 'for let x = p->next() {{\n{}\n}}', 'x', None),
    'an iterator': ('pub struct Holder {\n    pub items: List<Item>,\n}\n\npub iterator (h: Holder).each() Item in h {\n    for x in h.items {\n        yield x\n    }\n}\n', 'for x in p.each() {{\n{}\n}}', 'x', None),
    'an interface': ('pub interface Source {\n    fn (x: Self).get() Item in x\n}\n\npub struct Holder {\n    pub n: u32,\n}\n', '{}', 'src.get()', None),
    'a function with a parameter': ('pub struct Holder {\n    pub items: List<Item>,\n}\n', '{}', 'first(p.items)', None),
    'a function in a field': ('pub struct Holder {\n    pub make: fn() Item,\n}\n\npub fn made<T>(f: fn() T) T {\n    return f()\n}\n', '{}', 'made(p.make)', None),
    'a lock': ('import std\n\npub struct Holder {\n    pub cell: std::Mutex<Item>,\n}\n', 'lock p.cell {{\n{}\n}}', 'p.cell', None),
    'a lock that writes': ('import std\n\npub struct Holder {\n    pub cell: std::Mutex<Item>,\n}\n', 'lock mut p.cell {{\n{}\n}}', 'p.cell', 'p.cell'),
    'a handle': ('import std\n\npub struct Holder {\n    pub items: std::HandleMap<Item>,\n    pub at: std::Handle<Item>,\n}\n', '{}', 'p.items.at(p.at)', 'p.items->at(p.at)'),
    'a payload': ('pub enum Holder {\n    Empty,\n    Full {\n        item: Item,\n    },\n}\n', 'match p {{\n    Holder.Empty => {{}}\n    Holder.Full => {{\n{}\n    }}\n}}', 'p.item', 'p.item'),
    'a channel': ('import std\n\npub struct Holder {\n    pub out: std::Receiver<Item>,\n}\n', 'for let x = p.out.receive(io) {{\n{}\n}}', 'x', None),
    'a constant': ('pub struct Holder {\n    pub n: u32,\n}\n\npub const TABLE_OF: [2]Item = [Item{ .. }, Item{ .. }]\n', '{}', 'TABLE_OF[1]', None),
    'an operator': ('pub struct Holder {\n    pub items: List<Item>,\n}\n\npub fn (a: Holder) * (b: u32) Item {\n    return a.items[usize(b)].clone()\n}\n', '{}', '(p * 1)', None),
    'a closure': ('pub struct Holder {\n    pub items: List<Item>,\n}\n\npub fn (h: Holder).with(f: fn(Holder) u32) u32 {\n    return f(h)\n}\n', 'note(p.with(fn(h: Holder) u32 {{\n{}\n    return 1\n}}))', 'h.items[0]', None),
}

# What a body does with it: E is the value read, W the place written.
USES = {
    'reads a field': 'note(E.n)', 'reads a byte': 'note(u32(E.k8))', 'calls': 'note(E.size())', 'calls to write': 'W->grow(1)', 'writes a field': 'W.n = 3', 'adds to a field': 'W.n += 1',
    'writes a list': 'W.list->push(1)', 'copies into a var': 'var a = E\na.n += 1\nnote(a.n)', 'writes it whole': 'W = E', 'writes what a name views': 'W.* = Nick.make()',
    'names, then changes': 'let v = E\nW.n = 5\nnote(v.n)', 'names it': 'let v = E\nnote(v.n)\nnote(v.n)', 'names it, and nothing': 'let v = E\nsink(v, v)', 'takes it': 'take(E)', 'takes it twice': 'let v = E\ntake(v)\ntake(v)',
    'moves it': 'take(own E)', 'keeps it in a list': 'var all = List<Nick>.new()\nall->push(E)\nnote(u32(all.len()))', 'keeps a clone': 'var all = List<Nick>.new()\nall->push(E.clone())\nnote(u32(all.len()))',
    'clones': 'take(E.clone())', 'clones by a constraint': 'take(twin(E))', 'compares': 'if E == E {\n    note(1)\n}', 'compares with a new one': 'if E != Nick.make() {\n    note(1)\n}', 'orders': 'if E < E {\n    note(1)\n}',
    'compares by a constraint': 'if same(E, E) {\n    note(1)\n}', 'orders by a constraint': 'if less(E, E) {\n    note(1)\n}', 'hashes': 'sink(E.hash(), E.hash())', 'hashes by a constraint': 'sink(hashed(E, E), 1)',
    'is a key': 'sink(keyed(E.clone()), keyed(E.clone()))', 'is a key, copied': 'sink(keyed(E), keyed(E))', 'may cross threads': 'cross(E, E)', 'is locked': 'locked(E.clone())', 'passes an interface': 'note(named(E))', 'passes the format': 'text(shown(E))',
    'shows': 'text("${E}")', 'shows a literal': 'text("${E:?}")', 'shows to a width': 'text("${E:>9}")', 'shows a field in hex': 'text("${E.n:x}")', 'shows places': 'text("${E.ratio:.2}")', 'prints': 'debug_print(E)', 'appends': 'var out = "a"\nout->append("${E} ${E.n}")\ntext(out)',
    'lists': 'note(many([E, E]))', 'closes over': 'note(run(fn() u32 {\n    return E.n\n}))', 'closes over a call': 'note(run(fn() u32 {\n    return E.size()\n}))', 'closes over a name': 'let v = E\nnote(run(fn() u32 {\n    return v.n\n}))',
    'defaults': 'note(E.opt ?? 7)', 'defaults a call': 'note(E.last() ?? 7)', 'tests a field': 'let v = E\nif v.opt != null {\n    note(v.opt)\n}', 'loops while there is one': 'for let x = E.last() {\n    note(x)\n    break\n}',
    'tests an error': 'if E.may().error != null {\n    note(1)\n}', 'names a result': 'let r = E.may()\nif r.error == null {\n    note(r)\n}', 'loops over a field': 'for x in E.list {\n    note(x)\n}', 'loops over an array': 'for i, x in E.arr {\n    note(x + u32(i))\n}',
    'loops to write': 'for x in mut W.list {\n    x.* = 1\n}', 'loops over an iterator': 'for x in E.each() {\n    note(x)\n}', 'indexes': 'note(E.arr[3])', 'slices': 'note(many(E.arr[1..<4]))', 'fills a run': 'W.arr[1..<4] = [7, 8, 9]', 'covers a byte': 'let v = E\nmatch v.k8 {\n    0..=127 => note(1)\n    128..=255 => note(2)\n}',
    'shifts': 'note(u32(E.k8 << 7))', 'adds': 'take(E + E)', 'adds, and reads': 'note((E + E).n)', 'multiplies a field': 'note(E.n * 2)', 'negates': 'sink(-E.ratio, -E.ratio)', 'wraps': 'note(E.n +% 1)',
    'spawns': 'taskgroup (io) {\n    spawn E.size()\n}', 'spawns with it': 'taskgroup (io) {\n    spawn sink(E, E)\n}', 'spawns for a result': 'let n: u32\ntaskgroup (io) {\n    n = spawn E.size()\n}\nnote(n)', 'spawns with a clone': 'taskgroup (io) {\n    spawn take(E.clone())\n}',
    'tries a spawn': 'let n: u32\ntaskgroup (io) {\n    n = try spawn E.may()\n}\nnote(n)', 'holds': 'hold E.clone() {\n    note(1)\n}', 'holds it': 'hold own E {\n    note(1)\n}', 'drops it': 'E', 'drops a clone': 'E.clone()', 'drops a new one': 'Nick.make()', 'keeps a new one': 'let v = Nick.make()\nnote(v.n)', 'keeps one unread': 'let v = Nick.make()\nsink(v, v)',
    'calls a field': 'let f = E.call\nif f != null {\n    note(f(1))\n}', 'swaps': 'var v = Nick.make()\nmem::swap(mut W, mut v)\nnote(v.n)', 'replaces': 'take(mem::replace(mut W, Nick.make()))', 'replaces a field': 'note(mem::replace(mut W.n, 1))',
    'takes an address': 'sink(ptr::of(E.n), ptr::of(E.n))', 'takes the address of a name': 'let v = E\nsink(ptr::of(v.n), ptr::of(v.n))', 'takes an address to write': 'sink(ptr::of(mut W.n), ptr::of(mut W.n))', 'gives its function': 'sink(Nick.size, Nick.size)', 'maps with its function': 'note(apply(E, E, Nick.size))', 'serializes': 'let r = json::serialize(E)\nif r.error == null {\n    text(r)\n}',
    'writes a literal': 'let v = Nick{ n: 4, .. }\nnote(v.n)', 'writes a literal of defaults': 'sink(Nick{ .. }, Nick{ .. })', 'asserts': 'testing::expect(E == E)', 'asserts a field': 'testing::expect(E.n == 1)', 'is a number': 'note(E)', 'is a number, plus': 'note(E + 1)', 'is a text': 'text(E)', 'is counted': 'note(u32(E.len()))',
    'is matched as a number': 'let v = E\nmatch v {\n    0 => note(0)\n    _ => note(1)\n}', 'is matched as a text': 'let v = E\nmatch v {\n    "a" => note(0)\n    _ => note(1)\n}', 'is matched as an enum': 'let v = E\nmatch v {\n    Nick.One => note(0)\n    Nick.Two => note(1)\n}', 'is matched for a payload': 'let v = E\nmatch v {\n    Nick.One => note(0)\n    Nick.Two => text(v.label)\n}',
    'is a variant': 'let v = Nick.One\nsink(v, v)', 'is looped over': 'for x in E {\n    note(x)\n}', 'is indexed': 'note(E[1])', 'is defaulted': 'note(E ?? 1)', 'is tested': 'let v = E\nif v != null {\n    note(v)\n}', 'is called': 'let f = E\nnote(f(u32(1)))', 'is summed': 'note(E.sum())', 'is converted': 'sink(u64(E), u64(E))', 'is a list, sorted': 'W->sort()', 'grows': 'W->push(1)', 'is appended to': 'W->append("a")',
    'is given back': None, 'is given back as a view': None, 'is given back or an error': None, 'waits in a channel': 'let ch = std::Channel<Nick>.new(1)\nsink(ch, ch)\ntake(E)', 'locks one': 'let m = std::Mutex<Nick>.new(Nick.make())\nlock mut m {\n    m.n = 2\n}', 'fills an array': 'let all = [2]Nick.filled(Nick.make())\nnote(all[0].n)', 'fills a list': 'let all = List<Nick>.filled(2, E)\nnote(all[0].n)',
    'finds': 'let all = List<Nick>.new()\nif all.contains(E) {\n    note(1)\n}', 'sorts': 'var all = List<Nick>.new()\nall->sort()\nsink(all, all)', 'joins': 'let all = List<Nick>.new()\ntext(all.join(","))', 'sorts by a field': 'var all = List<Nick>.new()\nall->sort_by(fn(a: Nick, b: Nick) bool {\n    return a.n < b.n\n})\nsink(all, all)', 'waits for the largest': 'var all = std::MaxHeap<Nick>.new()\nall->push(Nick.make())\nsink(all.peek(), all.peek())', 'is a key of a map': 'let all = Map<Nick, u32>.new()\nsink(all.get(E), all.get(E))',
    'takes in a loop': 'let v = Nick.make()\nfor i in 0..<2 {\n    sink(i, i)\n    take(own v)\n}', 'takes a new one twice': 'let v = Nick.make()\ntake(v)\ntake(v)', 'chooses': 'let v: Nick\nif u32(1) == many([E, E]) {\n    v = E\n} else {\n    v = E\n}\nnote(v.n)', 'is `own` for nothing': None, 'is `mut` for nothing': None,
    'reads the words': 'text(E.words())', 'keeps the words, then changes': 'let w = E.words()\nW.n = 1\ntext(w)', 'maps an owner': 'let all = Map<String, Nick>.new()\nsink(all, all)', 'a pair in place': 'sink(Duo<Nick>{ a: E, b: 1 }, Duo<Nick>{ a: E, b: 1 })', 'a pair, compared': 'let d = Duo<Nick>{ a: Nick.make(), b: 1 }\nif d == d {\n    note(1)\n}',
    'is a function of its own': None, 'has a function that writes': None, 'has the name of a field to come': None, 'has an operator': None, 'has an iterator': None, 'is made elsewhere': None, 'is the first of a function': None, 'is cleaned up elsewhere': None,
}
SIGNED = {  # those whose own heads have the type, by its other name
    'is given back': 'pub fn (p: Holder).NAME(REST) Nick {\n    WRAP\n    return Nick.make()\n}\n',
    'is given back as a view': 'pub fn (p: Holder).NAME(REST) Nick in p {\n    return E\n}\n',
    'is given back or an error': 'pub fn (p: Holder).NAME(REST) Nick!Oops {\n    return E\n}\n',
    'is `own` for nothing': 'pub fn NAME(_: u32, i: own Nick) u32 {\n    return i.size()\n}\n',
    'is `mut` for nothing': 'pub fn NAME(_: u32, i: mut Nick) u32 {\n    i->grow(1)\n    return i.n\n}\n',
}
# How the type that the ways lead to holds the edited one, where that is a third: the type of a field, a constant for it, and
# how a use comes from the outer value to the edited one.
INNER = {
    'a field': ('Core', 'Core{ .. }', 'E.core'), 'an optional': ('?Core', 'null', None), 'a list': ('List<Core>', 'List<Core>.new()', 'E.core[0]'), 'an array': ('[2]Core', '[Core{ .. }, Core{ .. }]', 'E.core[1]'),
    'a map': ('Map<String, Core>', 'Map<String, Core>.new()', 'E.core.at("a")'), 'a type with a parameter': ('Two<Core, u8>', 'Two<Core, u8>{ left: Core{ .. }, right: 1 }', 'E.core.left'), 'an indirect field': ('indirect Core', 'Core{ .. }', 'E.core'),
    'a payload': ('Kind', 'Kind.Empty', None), 'a function': ('?fn(Core) u32', 'null', None), 'a list of optionals': ('List<?Core>', 'List<?Core>.new()', None), 'an alias': ('Another', 'Core{ .. }', 'E.core'),
}
ITEM = 'src/item.kova'
CORED = {'reads a field of what it holds': 'note(C.n)', 'calls what it holds': 'note(C.size())', 'copies what it holds': 'var a = C\na.n += 1\nnote(a.n)', 'takes what it holds': 'take(C)', 'clones what it holds': 'take(C.clone())', 'shows what it holds': 'text("${C}")',
         'compares what it holds': 'if C == C {\n    note(1)\n}', 'loops over what it holds': 'for x in C.each() {\n    note(x)\n}', 'spawns with what it holds': 'taskgroup (io) {\n    spawn sink(C, C)\n}', 'tries what it holds': 'let r = C.may()\nif r.error == null {\n    note(r)\n}', 'adds what it holds': 'note((C + C).n)'}


def item_with(inner):
    kind, default, _ = INNER[inner]
    more = {'a type with a parameter': 'pub struct Two<A, B> {\n    pub left: A,\n    pub right: B,\n}\n\n', 'a payload': 'pub enum Kind {\n    Empty,\n    Full {\n        it: Core,\n    },\n}\n\n',
            'an alias': 'pub type Another = Core\n\n'}.get(inner, '')
    text = more + ('pub struct Item {\n    pub n: u32 = 1,\n    pub core: ' + kind + ' = ' + default + ',\n}\n\npub fn Item.make() Item {\n    return Item{ .. }\n}\n\n' + FUNCTIONS['size'] + '\n' + FUNCTIONS['grow'])
    # A field that is allocated has no default.
    return text.replace(f'{kind} = {default},', f'{kind},').replace('Item{ .. }', f'Item{{ core: {default}, .. }}') if inner == 'an indirect field' else text


def as_core(text):
    return re.sub(r'\bItem\b', 'Core', re.sub(r'\bCore\b', 'Part', text))


SIGNED |= {
    'is a function of its own': 'pub fn (i: Item).NAME() u32 {\n    return i.n + i.size()\n}\n', 'has a function that writes': 'pub fn (i: mut Item)->NAME() {\n    i.n = 2\n}\n', 'has the name of a field to come': 'pub fn (i: Item).mx() u32 {\n    return i.n\n}\n', 'has an operator': 'pub fn (a: Item) * (b: u32) u32 {\n    return a.n * b\n}\n',
    'has an iterator': 'pub iterator (i: Item).NAME() u32 {\n    yield i.n\n}\n', 'is made elsewhere': 'pub fn Item.NAME() Item {\n    return Item{ .. }\n}\n', 'is the first of a function': 'pub fn NAME(i: Nick) {\n    sink(i, i)\n}\n', 'is cleaned up elsewhere': 'pub fn (i: own Item).NAME() u32 {\n    return i.n\n}\n',
}
DUO = '\npub struct Duo<T> implements std::Equality if T: std::Equality {\n    pub a: T,\n    pub b: u32,\n}\n\npub type Nick = Item\n'

# Declarations without a body that hold the type or one that holds it.
HEADS = {
    'a constant': 'pub const ONE_NAME: Nick = Nick{ .. }\n', 'an array in a constant': 'pub const ONE_NAME: [2]Nick = [Nick{ .. }, Nick{ n: 2, .. }]\n', 'a default': 'pub struct HasNAME {\n    pub it: Nick = Nick{ .. },\n}\n',
    'equality': 'pub struct HasNAME implements std::Equality {\n    pub it: ?Nick,\n}\n', 'hash': 'pub struct HasNAME implements std::Equality, std::Hash {\n    pub it: List<Nick>,\n}\n', 'equality of a holder': 'pub struct HasNAME implements std::Equality {\n    pub it: Duo<Nick>,\n}\n',
    'an enum with equality': 'pub enum HasNAME implements std::Equality {\n    None,\n    Some {\n        it: Nick,\n    },\n}\n', 'a key': 'pub struct HasNAME {\n    pub it: Map<Nick, u32>,\n}\n', 'a heap': 'pub struct HasNAME {\n    pub it: std::MinHeap<Nick>,\n}\n',
    '`own` in an interface': 'pub interface HasNAME {\n    fn (x: Self).put(i: own Nick) u32\n}\n', '`own` in a function type': 'pub type HasNAME = fn(own Nick) u32\n', '`own` in a field': 'pub struct HasNAME {\n    pub f: fn(own Holder) u32,\n}\n',
    'a view in an interface': 'pub interface HasNAME {\n    fn (x: Self).get() Nick in x\n}\n', 'threads': 'pub struct HasNAME implements std::AnyThread {\n    pub it: Nick,\n    pub p: Ptr<u8>,\n}\n', 'threads by an interface': 'pub interface CrossNAME extends std::AnyThread {\n    fn (x: Self).go() u32\n}\n\npub struct HasNAME implements CrossNAME {\n    pub it: Holder,\n}\n\npub fn (_: HasNAME).go() u32 {\n    return 1\n}\n',
    'serialized': 'pub struct HasNAME implements serde::Serialize {\n    it: Nick #key("it"),\n}\n', 'serialized or not': 'pub struct HasNAME implements serde::Serialize {\n    it: ?Nick = null #key("it", omit_null),\n}\n', 'a constraint': 'pub struct BoxNAME<T: std::Equality> {\n    pub it: T,\n}\n\npub struct HasNAME {\n    pub b: BoxNAME<Nick>,\n}\n', 'a constraint of clones': 'pub struct BoxNAME<T: std::Clone> {\n    pub it: T,\n}\n\npub struct HasNAME {\n    pub b: BoxNAME<Holder>,\n}\n',
    'a constraint of threads': 'pub struct BoxNAME<T: std::AnyThread> {\n    pub it: T,\n}\n\npub type HasNAME = BoxNAME<Holder>\n', 'an error': 'pub enum HasNAME implements std::Error {\n    Bad {\n        it: Nick,\n    },\n}\n', 'a result': 'pub interface HasNAME {\n    fn (x: Self).get() u32!Nick\n}\n', 'a ring': 'pub struct HasNAME {\n    pub it: ?Nick,\n    pub all: List<HasNAME>,\n}\n',
    'a lock': 'pub struct HasNAME {\n    pub it: std::Mutex<Nick>,\n}\n', 'a channel': 'pub struct HasNAME {\n    pub it: std::Sender<Nick>,\n}\n', 'a pointer': 'pub struct HasNAME {\n    pub it: ?Ptr<Nick>,\n}\n', 'a function with a constraint': 'pub fn hasNAME(b: BoxNAME<Nick>) u32 {\n    return b.n\n}\n\npub struct BoxNAME<T: std::Hash> {\n    pub it: T,\n    pub n: u32,\n}\n',
    'an iterator': 'pub iterator hasNAME(xs: []Nick) Nick in xs {\n    for x in xs {\n        yield x\n    }\n}\n', 'an iterator that gives': 'pub iterator hasNAME(xs: []Nick) Nick {\n    for x in xs {\n        yield x\n    }\n}\n', 'a slice of its own': 'pub fn hasNAME(xs: own []Nick) List<Nick> {\n    return List<Nick>.from(own xs)\n}\n', 'an indirect one': 'pub struct HasNAME {\n    pub it: indirect Nick,\n}\n',
    'an optional of it': 'pub struct HasNAME {\n    pub it: ?Nick,\n}\n', 'a function that may give it': 'pub fn hasNAME(xs: mut List<Nick>) ?Nick {\n    return xs->pop()\n}\n', 'one that gives it or fails': 'pub fn hasNAME(xs: mut List<Nick>) ?Nick!Oops {\n    return xs->pop()\n}\n', 'a function type that gives it': 'pub type HasNAME = fn(u32) ?Nick\n',
    'a result of it': 'pub interface HasNAME {\n    fn (x: Self).get() Nick!Oops\n}\n', 'one written by others': 'pub interface HasNAME {\n    fn (x: Self).fill(out: mut Nick)\n}\n', 'many of it': 'pub interface HasNAME {\n    fn (x: Self).fill(out: []Nick) u32\n}\n', 'an own text of a holder': 'pub struct HasNAME implements std::Format {\n    pub it: Nick,\n}\n\npub fn (h: HasNAME).format(out: mut String) {\n    out->append("${h.it}")\n}\n',
    'an order of a holder': 'pub struct HasNAME implements std::Order {\n    pub it: Nick,\n}\n\npub fn (a: HasNAME) < (b: HasNAME) bool {\n    return a.it.n < b.it.n\n}\n', 'a clone of a holder': 'pub struct HasNAME implements std::Clone {\n    pub it: Nick,\n    pub all: List<u32>,\n}\n\npub fn (a: HasNAME).clone() HasNAME {\n    return HasNAME{ it: a.it.clone(), all: List<u32>.new() }\n}\n',
    'a function that a clone needs': 'pub struct BoxNAME<T> implements std::Equality if T: std::Equality {\n    pub it: T,\n}\n\npub struct HasNAME implements std::Equality {\n    pub b: BoxNAME<Nick>,\n}\n', 'an alias of an optional': 'pub type HasNAME = ?Nick\n', 'an array of a length': 'pub struct HasNAME {\n    pub all: [MANY_OF]Nick,\n}\n', 'an export': 'pub export c fn app_NAME(i: Nick) u32 {\n    return i.n\n}\n', 'an export that takes': 'pub export c fn app_NAME(i: own Nick) u32 {\n    return i.n\n}\n', 'an export of a struct': 'pub export c struct AppNAME {\n    n: Nick,\n}\n',
}


def imports(text):
    known = {'std': 'std', 'mem': 'std::mem', 'ptr': 'std::ptr', 'json': 'std::json', 'serde': 'std::serde', 'testing': 'std::testing'}
    found = sorted(known[m] for m in set(re.findall(r'\b(\w+)::', text)) if m in known)
    return ''.join(f'import {m}\n' for m in found) + ('\n' if found else '')


def use(name, at, way, inner=None):
    """The file of one use by one way, or None if it can't be written so."""
    _, wrap, read, write = WAYS[way]
    text = SIGNED.get(name) or USES.get(name) or CORED[name].replace('C', INNER[inner][2] or 'C')
    if name in CORED and INNER[inner][2] is None:
        return None
    if re.search(r'\bW\b', text) and write is None:
        return None
    function = f'use_{at}'
    rest = ', '.join([*(['src: Source'] if 'src.' in read else []), *(['io: std::Io'] if re.search(r'\bio\b', text + wrap) else [])])

    def fill(text):
        return re.sub(r'\bW\b', lambda _: write or '', re.sub(r'\bE\b', lambda _: read, text))
    if name in SIGNED:
        if 'WRAP' in text:
            text = text.replace('WRAP', wrap.format('return E'))
            if wrap == '{}' or wrap.endswith('\n{}'):
                text = text.replace('    return Nick.make()\n', '')
        body = fill(text).replace('NAME', function).replace('REST', rest)
        if '->' in read:
            body = body.replace('(p: Holder).', '(p: mut Holder)->')
    else:
        writes = write and re.search(r'\bW\b', text) and way != 'a lock that writes' or '->' in read + wrap or 'in mut p.' in wrap
        takes = re.search(r'\bown E\b', text) and write == read and 'x' != read
        head = f'(p: own Holder).{function}' if takes else f'(p: mut Holder)->{function}' if writes else f'(p: Holder).{function}'
        if not re.search(r'\bp\b', fill(wrap.format(text))):
            head = function
        result = ' !Oops' if 'try ' in text else ''
        body = f'pub fn {head}({rest}){result} {{\n{fill(wrap.format(text))}\n}}\n'
    return imports(body) + body


def program(leaf, way, inner=None):
    """The files with every use, where many of them may be refused."""
    mid = WAYS[way][0].removeprefix('import std\n\n') + DUO
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n', HELP: HELPERS, LEAF: LEAVES[leaf].text(), MID: imports(mid) + mid}
    if inner:
        files |= {LEAF: as_core(files[LEAF]), ITEM: item_with(inner)}
    for at, name in enumerate(USES | (CORED if inner else {})):
        text = use(name, at, way, inner)
        if text is not None:
            files[f'src/use_{at}.kova'] = text
    return files


def heads(leaf, way, inner=None):
    """The same with the heads alone: a message in one ends a check before the bodies."""
    files = {path: text for path, text in program(leaf, way, inner).items() if 'use_' not in path}
    return files | {f'src/head_{at}.kova': imports(text) + text.replace('ONE_NAME', f'ONE_OF_{at}').replace('hasNAME', f'has_{at}').replace('NAME', str(at))
                    for at, text in enumerate(HEADS.values())}


def programs():
    """(name, what makes its files and its edits) of each: a kind of type, maybe in another one, and a way to come by it."""
    out = []
    for name, leaf in LEAVES.items():
        for inner in (None, *(INNER if leaf.whole is None else ())):
            for way in WAYS:
                for what, of in (('uses', program), ('heads', heads)):
                    out.append((f'{name}{f" in {inner}" if inner else ""}, by {way}, {what}', partial(made_of, of, name, way, inner)))
    return out


def made_of(of, leaf, way, inner):
    return of(leaf, way, inner), [(what, {LEAF: as_core(text) if inner else text}) for what, text in edits(LEAVES[leaf])]

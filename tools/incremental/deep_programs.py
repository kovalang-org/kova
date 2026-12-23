"""Small programs for reuse.py: types that hold each other two to four levels deep, with parameters, and declarations
that name only the outermost one. An edit is of what a type further in holds: a lock, a clock, a sender, a pointer, an
owner. Whoever must hear of it names nothing that changed."""
import re

from index_programs import public

# What a type can hold, and whether it needs an import: the file has it before the edit too.
HELD = ('u32', 'bool', 'String', 'List<u32>', '[2]u32', 'std::Mutex<u32>', 'std::Sender<u8>', 'std::Sender<u32>', 'std::Receiver<u8>',
        'std::Instant', 'Ptr<u8>', 'Guard', 'Tag', '?u32', 'Twin', 'Loose', 'fn(u32) u32', 'List<fn(u32) u32>', 'List<Ptr<u8>>', 'Map<u32, u32>')
# Those that differ in one thing alone: a cleanup of items, a `clone`, a tie to a thread, an address, a channel's end.
NEAR = (('List<u32>', 'Map<u32, u32>'), ('Guard', 'Twin'), ('Ptr<u8>', 'Loose'), ('List<Ptr<u8>>', 'List<fn(u32) u32>'),
        ('List<u32>', 'List<fn(u32) u32>'), ('Twin', 'std::Sender<u8>'), ('std::Sender<u8>', 'std::Sender<u32>'), ('bool', 'Tag'))
# A field's default, for those that have one: a constant or another default can then leave the field out.
DEFAULTS = {'u32': 'COUNT', 'bool': 'false', 'String': '"a"', 'List<u32>': 'List<u32>.new()', '[2]u32': '[1, 2]', 'Tag': 'Tag.One', '?u32': 'null'}
WAYS = ('{}', '{}', '{}', '?{}', 'List<{}>', '[2]{}')  # how a type holds the next one
ALWAYS = """import std
import std::ptr

pub struct Guard implements std::Cleanup {
    n: u32,
}

pub fn (g: mut Guard)->cleanup() {
    g.n = 0
}

pub struct Twin implements std::Cleanup, std::Clone {
    n: u32,
}

pub fn (t: mut Twin)->cleanup() {
    t.n = 0
}

pub fn (t: Twin).clone() Twin {
    return Twin{ n: t.n }
}

pub struct Loose implements std::AnyThread {
    p: Ptr<u8>,
}

pub enum Tag {
    One,
    Two,
}

pub fn first(p: Ptr<u8>) u8 {
    return ptr::read(p)
}

"""
# Each in a file of its own. `TOP` is the outermost type; `NAME` the number that keeps the names apart.
USES = {
    'a member read': 'pub fn readNAME(_: u32, t: TOP) FIRST {\n    return t.f0\n}\n',
    'a member of the same name': 'pub fn sideNAME(_: u32, s: SideNAME) u32 {\n    return s.f0\n}\n\nstruct SideNAME {\n    f0: u32 = COUNT,\n    it: ?TOP = null,\n}\n',
    'a constant': 'const ONE_NAME: TOP = VALUE\n',
    'an array in a constant': 'const TWO_NAME: [2]TOP = [VALUE, VALUE]\n',
    "a field's default": 'struct HasNAME {\n    it: TOP = VALUE,\n}\n',
    "a default's default": 'struct HasNAME {\n    it: TOP = VALUE,\n}\n\nstruct TwiceNAME {\n    it: HasNAME = HasNAME{ .. },\n}\n',
    'moved out': 'struct AtNAME {\n    it: TOP,\n}\n\nfn (a: AtNAME).out() TOP {\n    return a.it\n}\n',
    'given back': 'fn backNAME(_: u32, t: TOP) TOP {\n    return t\n}\n',
    'cloned': 'fn twinNAME(_: u32, t: TOP) TOP {\n    return t.clone()\n}\n',
    'items cloned': 'fn twinsNAME(all: []TOP) List<TOP> {\n    return all.clone()\n}\n',
    'shown': 'fn shownNAME(_: u32, t: TOP) String {\n    return "${t}"\n}\n',
    'kept': 'fn keepNAME(all: mut List<TOP>, t: own TOP) {\n    all->push(own t)\n}\n',
    'copied in': 'fn copyNAME(all: mut List<TOP>, t: TOP) {\n    all->push(t)\n}\n',
    'an own parameter': 'fn ownNAME(n: u32, t: own TOP) ?TOP {\n    if n == 0 {\n        return null\n    }\n    return t\n}\n',
    'own in an alias': 'type RunNAME = fn(own TOP) u32\n',
    'own in an interface': 'interface SinkNAME {\n    fn (s: Self).put(t: own TOP) u32\n}\n',
    'in a task': 'import std\n\nstruct TaskNAME {\n    it: TOP,\n}\n\nfn (_: TaskNAME).one() u32 {\n    return 1\n}\n\nfn (t: TaskNAME).go(io: std::Io) u32 {\n'
                 '    let n: u32\n    taskgroup (io) {\n        n = spawn t.one()\n    }\n    return n\n}\n',
    'for any thread': 'import std\n\ninterface StepNAME extends std::AnyThread {\n    fn (s: Self).step() u32\n}\n\nstruct WorkNAME implements StepNAME {\n    it: TOP,\n}\n\n'
                      'fn (_: WorkNAME).step() u32 {\n    return 1\n}\n',
    'bound by Clone': 'import std\n\nstruct BoxNAME<T: std::Clone> {\n    it: T,\n}\n\nstruct InNAME {\n    box: BoxNAME<TOP>,\n}\n',
    'bound by AnyThread': 'import std\n\nstruct BoxNAME<T: std::AnyThread> {\n    it: T,\n}\n\nfn takeNAME(_: BoxNAME<TOP>) u32 {\n    return 1\n}\n',
    'by a function with parameters': 'import std\n\nfn goNAME(_: u32, t: TOP) TOP {\n    return anyNAME(t)\n}\n\nfn anyNAME<T: std::Clone>(x: T) T {\n    return x.clone()\n}\n',
    'received beside it': 'import std\n\nfn drainNAME(_: u32, t: TOP, cpu: std::Cpu) u32 {\n    let ch = std::Channel<u32>.new(1)\n    (own ch.sender).close()\n    var n: u32 = 0\n'
                          '    for let x = ch.receiver.receive(cpu) {\n        n += x\n        lookNAME(1, t)\n    }\n    return n\n}\n\nfn lookNAME(_: u32, _: TOP) {}\n',
}


def random_program(rng):
    """A description: each level holds the one before it, in some way, with what else it holds."""
    # Plain data to begin with in every other one: a constant can hold it, and it is copied without a word.
    plain = rng.random() < 0.5
    ways, held = (('{}', '{}', '?{}'), ('u32', 'bool', '[2]u32', 'Tag')) if plain else (WAYS, ('u32', 'String', 'List<u32>', 'Twin', 'Guard', 'Ptr<u8>', 'Loose', 'List<Ptr<u8>>', 'std::Sender<u8>'))
    levels = [{'way': rng.choice(ways), 'holds': [rng.choice(held)], 'enum': rng.random() < 0.2, 'parameter': rng.random() < 0.3}
              for _ in range(rng.randint(2, 4))]
    # Few uses in many: where one of them has a message, the heads of all others are checked again. `first` is what the
    # outermost type's first member is before any edit.
    return {'levels': levels, 'first': levels[-1]['holds'][0], 'count': 'u32 = 1', 'module': rng.random() < 0.5,
            'argument': 'u32' if plain else rng.choice(('u32', 'String', 'List<u32>')), 'uses': rng.sample(list(USES), rng.randint(1, 10))}


def random_change(rng, d):
    """What changes, and the changed description: one level, seldom the outermost, which the others name."""
    if rng.random() < 0.1:
        return 'the number', d | {'count': rng.choice([one for one in ('u32 = 1', 'u32 = 2', 'u64 = 1') if one != d['count']])}
    levels = [dict(one, holds=list(one['holds'])) for one in d['levels']]
    i = min(rng.randrange(len(levels)), rng.randrange(len(levels)))
    how = rng.choice(('holds', 'holds', 'holds', 'more', 'way'))
    one = levels[i]
    if how == 'way' and i:
        one['way'] = rng.choice([way for way in WAYS if way != one['way']])
    elif how == 'more':
        one['holds'].append(rng.choice(HELD))
    else:
        k = rng.randrange(len(one['holds']))
        was = one['holds'][k]
        near = [other for pair in NEAR if was in pair for other in pair if other != was]
        one['holds'][k] = rng.choice(near if near and rng.random() < 0.5 else [held for held in HELD if held != was])
    return f'level {i} of {len(levels)}: {how}: {levels[i]["way"]} {levels[i]["holds"]}', d | {'levels': levels}


def random_changes(rng, d, n):
    """`n` changes at once."""
    whats = []
    for _ in range(n):
        what, d = random_change(rng, d)
        whats.append(what)
    return '; '.join(whats), d


def named(d, i, argument):
    return f'L{i}<{argument}>' if d['levels'][i]['parameter'] else f'L{i}'


def value(d, i, name):
    """What makes one of level `i` from defaults alone, None if nothing does. What an enum's variant holds has none."""
    one = d['levels'][i]
    if one['enum']:
        return f'{name}.None'
    given = not one['parameter'] and all(held in DEFAULTS for held in one['holds']) and (not i or default(d, i, one['way']))
    return f'{name}{{ .. }}' if given else None


def default(d, i, way):
    """The default of the field in which level `i` holds the next one."""
    held = way.format(named(d, i - 1, d['argument']))
    return {'{}': value(d, i - 1, held), '?{}': 'null', 'List<{}>': f'{held}.new()'}.get(way)


def sources(d):
    """The program's files by path, before the formatter."""
    place, prefix = ('src/low/', 'low::') if d['module'] else ('src/', '')
    files = {'kova.toml': 'name = "app"\nversion = "0.1.0"\n'}
    for i, one in enumerate(d['levels']):
        inner = 'T' if one['parameter'] else d['argument']
        # A constant of its own module, in a default, can't be found from another's constant.
        given = DEFAULTS | ({'u32': '1'} if d['module'] else {})
        fields = [f'f{k}: {held}' + (f' = {given[held]}' if held in DEFAULTS and not one['enum'] else '') for k, held in enumerate(one['holds'])]
        fields += ['p: T'] * one['parameter']
        if i:
            held = one['way'].format(named(d, i - 1, inner))
            made = None if one['enum'] or one['parameter'] else default(d, i, one['way'])
            fields.append(f'in_it: {held}' + (f' = {made}' if made else ''))
        head = f'L{i}<T>' if one['parameter'] else f'L{i}'
        if one['enum']:
            text = f'pub enum {head} {{\n    None,\n    Full {{\n' + ''.join(f'        {f},\n' for f in fields) + '    },\n}\n'
        else:
            text = f'pub struct {head} {{\n' + ''.join(f'    pub {f},\n' for f in fields) + '}\n'
        # What is always there, for each level's file by its own names.
        own = re.sub(r'\b(Guard|Twin|Loose|Tag|first)\b', rf'\g<1>{i}', ALWAYS)
        files[f'{place}l{i}.kova'] = own + re.sub(r'\b(Guard|Twin|Loose|Tag)\b', rf'\g<1>{i}', text) + \
            f'\npub fn lent{i}(m: own std::Mutex<u32>) std::Mutex<u32> {{\n    return m\n}}\n'
    files[f'{place}count.kova'] = f'pub const COUNT: {d["count"]}\n'
    top = prefix + named(d, len(d['levels']) - 1, d['argument'])
    first = re.sub(r'\b(Guard|Twin|Loose|Tag)\b', rf'{prefix}\g<1>{len(d["levels"]) - 1}', d['first'])
    for k, use in enumerate(d['uses']):
        text = USES[use].replace('VALUE', top + ('.None' if d['levels'][-1]['enum'] else '{ .. }')).replace('TOP', top).replace('FIRST', first).replace('COUNT', prefix + 'COUNT').replace('NAME', str(k))
        text = public(text)  # else there would be messages before the edit
        if d['module']:
            text = f'import app::low\n{text}' if text.startswith('import') else f'import app::low\n\n{text}'
        files[f'src/use{k}.kova'] = text
    return files

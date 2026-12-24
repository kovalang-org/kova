"""Programs for reuse.py with a type that much of the program holds, and edits of that type.

Where such a type changes, a build has to make much code again, though few of those bodies can say anything new. It first
looks at the program without them, and has them only once that look found no error. So each program here has a fifth to two
thirds of its text in functions that hold `low::Item`, none of which names what is edited. An edit of the type may bring an
error along, in any place, or make the marks of C calls wrong, which only what a function holds can tell; a small edit follows."""
from copy import deepcopy

FIELDS = ('u8', 'i32', 'i64', 'bool', '?u32', '[3]u64', 'String', 'List<u32>')
GIVEN = {'u8': '7', 'i32': '-3', 'i64': '9', 'bool': 'true', '?u32': 'null', '[3]u64': '[1, 2, 3]', 'String': '"some"', 'List<u32>': 'List<u32>.from([1, 2])'}
HOLDS = (  # what a function does with values of the type
    ('    var item = low::Item.new(n)\n    item->add(2)\n', 'item.value()'),
    ('    var items = List<low::Item>.new()\n    items->push(low::Item.new(n))\n    items->push(low::Item.new(n + 1))\n    var all: i32 = 0\n    for item in items {\n        all += item.value()\n    }\n', 'all'),
    ('    let deep = low::Deep.new(n)\n', 'deep.item.value() + deep.k'),
    ('    let one: ?low::Item = low::pick(n)\n    let had: i32\n    if one != null {\n        had = one.value()\n    } else {\n        had = 0\n    }\n', 'had'),
    ('    let item = low::through(low::Item.new(n))\n', 'item.value()'),
    ('    let one = low::Pack<low::Item>{ it: low::Item.new(n), k: n }\n', 'one.it.value() + one.k'))
WRONG = ('other', 'holder', 'low', 'mark missing', 'mark needless', 'mark word', 'syntax', 'name')


def new_state(rng):
    holders = rng.randint(8, 24)
    c = rng.random() < 0.7
    return {'holders': holders, 'others': max(4, round(holders * rng.uniform(0.9, 4))), 'per file': rng.randint(1, 6), 'fields': [], 'next': 0,
            'cleanup': 'c' if c else rng.choice((None, 'plain')), 'marked': [i for i in range(holders) if c and rng.random() < 0.6], 'kind': 'never_blocks',
            'add': 1, 'edited': {}, 'wrong': None, 'at': 0, 'limit': 3, 'kinds': [rng.randrange(len(HOLDS)) for _ in range(holders)]}


def low(s):
    has_c, wrong = s['cleanup'] == 'c', s['wrong']
    fields = ''.join(f'    {name}: {kind} = {GIVEN[kind]},\n' for name, kind in s['fields'] if not kind.startswith('List'))
    lists = [(name, kind) for name, kind in s['fields'] if kind.startswith('List')]
    fields += ''.join(f'    {name}: {kind},\n' for name, kind in lists)
    made = ''.join(f', {name}: {GIVEN[kind]}' for name, kind in lists)
    text = ('import std\n' if s['cleanup'] else '') + ('import c\n' if has_c else '') + ('\n' if s['cleanup'] else '')
    text += f'pub struct Item{" implements std::Cleanup" if s["cleanup"] else ""} {{\n    pub n: i32 = 1,\n{fields}}}\n\n'
    text += f'pub fn Item.new(n: i32) Item {{\n    return Item{{ n: n{made}{', ..' if len(lists) < len(s['fields']) else ''} }}\n}}\n\n'
    text += f'pub fn (item: Item).value() i32 {{\n    return {chr(34) + "no" + chr(34) if wrong == "low" else "item.n"}\n}}\n\npub fn (item: mut Item)->add(k: i32) {{\n    item.n += k * {s["add"]}\n}}\n'
    if s['cleanup']:
        text += '\n' + (f'#c({s["kind"]})\n' if has_c else '') + f'fn (item: mut Item)->cleanup() {{\n    item.n = {"c::noted(item.n)" if has_c else "0"}\n}}\n'
    text += ('\npub struct Deep {\n    pub item: Item,\n    pub k: i32,\n}\n\npub fn Deep.new(n: i32) Deep {\n    return Deep{ item: Item.new(n), k: 2 }\n}\n\n'
             'pub struct Pack<T> {\n    pub it: T,\n    pub k: i32,\n}\n\npub fn pick(n: i32) ?Item {\n    if n % 2 == 0 {\n        return null\n    }\n    return Item.new(n)\n}\n\n'
             'pub fn through<T>(it: own T) T {\n    return it\n}\n')
    return text


def body(s, name, n, first, last, mark=''):
    plus = s['edited'].get(name, 0)
    lines = ''.join(f'    if n == {i + 40} {{\n        return n + {n + i}\n    }}\n' for i in range(24))
    return f'{mark}pub fn {name}(n: i32) i32 {{\n{first}{lines}    return {last} + {plus}\n}}\n'


def files(s):
    wrong, at = s['wrong'], s['at']
    out = {'app/kova.toml': 'name = "app"\nversion = "0.1.0"\n', 'app/src/low/low.kova': low(s),
           'app/c.h': f'#include <stdint.h>\n#define LIMIT {s["limit"]}\nstatic inline int32_t noted(int32_t n) {{ return n; }}\nstatic inline int32_t asked(int32_t n) {{ return n + 1; }}\n'}
    names = []
    for i in range(s['holders']):
        first, last = HOLDS[s['kinds'][i]]
        if wrong == 'holder' and i == at % s['holders']:
            last = '"no"'
        names.append((f'holder{i}', body(s, f'holder{i}', 10 * i, first, last, '#c(never_blocks)\n' if i in s['marked'] else ''), 'import app::low\n', 'holds'))
    for i in range(s['others']):
        mark, last, first, uses = '', 'n', '', ''
        if i % 5 == 0:  # it calls C itself, so it must have a mark
            mark, last, uses = '#c(never_blocks)\n', 'c::asked(n)', 'import c\n'
        if i == at % 5 * 5 % s['others']:
            mark = {'mark missing': '', 'mark word': '#c(blocks)\n#c(blocks)\n'}.get(wrong, mark)
        if i == at % s['others']:
            last = {'other': '"no"', 'name': 'none(n)', 'syntax': '+'}.get(wrong, last)
        if wrong == 'mark needless' and i == 1:
            mark = '#c(never_blocks)\n'
        names.append((f'other{i}', body(s, f'other{i}', 100 * i, first, last, mark), uses, 'others'))
    for kind in ('holds', 'others'):
        of = [one for one in names if one[3] == kind]
        for k in range(0, len(of), s['per file']):
            part = of[k:k + s['per file']]
            uses = ''.join(sorted({one[2] for one in part}))
            out[f'app/src/{kind}_{k // s["per file"]}.kova'] = uses + '\n' * bool(uses) + '\n'.join(one[1] for one in part)
    held, others = ([one[0] for one in names if one[3] == kind] for kind in ('holds', 'others'))
    calls = ''.join(f'    sum = sum *% 7 +% {name}({i % 9})\n' for i, name in enumerate(held + others))
    out['app/src/every.kova'] = f'pub fn every() i32 {{\n    var sum: i32 = 0\n{calls}    return sum\n}}\n'
    out['app/src/main.kova'] = 'import std\nimport std::stdout\n\nfn main(io: std::Io) !std::IoError {\n    try stdout::print("${every()}\\n", io)\n}\n'
    mark = '#c(never_blocks)\n' if s['cleanup'] == 'c' and s['marked'] else ''
    out['app/src/all.test.kova'] = (f'import app::low\nimport std::testing\n\n{mark}test "holds" {{\n    let item = low::Item.new(3)\n    testing::expect(item.value() + {held[0]}(1) != 0)\n}}\n\n'
                                    f'test "others" {{\n    testing::expect({others[1]}(1) != -1)\n}}\n\ntest "every" {{\n    testing::expect(every() != 12345)\n}}\n')
    return out


def change_type(rng, s):
    """What the holders' code depends on, and none of them says."""
    how = rng.choice(('add', 'add', 'add', 'drop', 'retype', 'move', 'cleanup', 'cleanup', 'kind'))
    if how in ('drop', 'retype', 'move') and not s['fields']:
        how = 'add'
    if how == 'add':
        s['fields'].insert(rng.randint(0, len(s['fields'])), (f'more{s["next"]}', rng.choice(FIELDS)))
        s['next'] += 1
    elif how == 'drop':
        s['fields'].pop(rng.randrange(len(s['fields'])))
    elif how == 'retype':
        i = rng.randrange(len(s['fields']))
        s['fields'][i] = (s['fields'][i][0], rng.choice(FIELDS))
    elif how == 'move':
        rng.shuffle(s['fields'])
    elif how == 'cleanup':
        s['cleanup'] = rng.choice([one for one in (None, 'plain', 'c') if one != s['cleanup']])
        if s['cleanup'] != 'c' and rng.random() < 0.5:  # else the marks are left behind, and wrong
            s['marked'] = []
    elif s['cleanup'] == 'c':
        s['kind'] = rng.choice(('never_blocks', 'blocks', 'thread_bound'))
    return 'the type: ' + how


def change_small(rng, s):
    how = rng.choice(('other', 'other', 'holder', 'mark', 'value', 'limit'))
    if how in ('other', 'holder'):
        name = f'{how}{rng.randrange(s[how + "s"])}'
        s['edited'][name] = s['edited'].get(name, 0) + 1
        return name
    if how == 'mark':
        i = rng.randrange(s['holders'])
        s['marked'].remove(i) if i in s['marked'] else s['marked'].append(i)
        return f'the mark of holder{i}'
    s['add' if how == 'value' else 'limit'] += 1
    return how


def change(rng, state, big):
    """What the edit is, and the state after it. An error there may stay, be mended, or come."""
    s = deepcopy(state)
    what = (change_type if big else change_small)(rng, s)
    if s['wrong'] and rng.random() < 0.6:
        s['wrong'] = None
        what += ', mended'
    elif rng.random() < (0.35 if big else 0.1):
        s['wrong'], s['at'] = rng.choice(WRONG), rng.randrange(20)
        what += f', wrong: {s["wrong"]}'
    if s['cleanup'] != 'c' and s['marked'] and rng.random() < 0.4:
        s['marked'] = []
        what += ', no marks'
    return what, s

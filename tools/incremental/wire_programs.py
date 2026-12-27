"""Edits to independent serialized types. Most readers and writers can stay linked after each edit."""
import random


COUNT = 8
WIRE = 'implements serde::Serialize, serde::Deserialize'


def sources(state):
    # The file that needs to spell the target of Same imports only names, not leaf.
    module = 'other::leaf' if 'module' in state else 'leaf'
    target = 'Second' if 'alias' in state else 'Item'
    extra = '    pub more: ?String = null #key("more"),\n' if 'field' in state else ''
    files = {
        'kova.toml': 'name = "app"\nversion = "0.1.0"\n',
        'src/names/names.kova': f'import app::{module}\n\npub type Same = leaf::{target}\n',
        'src/index/index.kova': 'pub fn far() u32 {\n    return 1\n}\n',
    }
    for path, number in [('leaf', 1), ('other/leaf', 2)]:
        files[f'src/{path}/leaf.kova'] = f'''import std::serde

pub struct Item {WIRE} {{
    pub a: u32 = {number} #key("a"),
{extra if path == 'leaf' else ''}}}

pub struct Second {WIRE} {{
    pub b: u32 = 3 #key("b"),
}}
'''
    for i in range(COUNT):
        # The first half share the leaf, the rest don't depend on either module.
        shared = i < COUNT // 2
        generic = i >= 6
        item = 'names::Same' if shared else 'T' if generic else 'u32'
        value = '{}' if shared else '4'
        name = f'W{i}'
        record = name + ('<T>' if generic else '')
        use = f'w{i}::{name}' + ('<u32>' if generic else '')
        interfaces = 'implements serde::Serialize if T: serde::Serialize, serde::Deserialize if T: serde::Deserialize' if generic else WIRE
        if i % 2:
            item, value = f'List<{item}>', f'[{value}]'
        key = 'm' if f'key{i}' in state else 'n'
        imports = 'import app::names\n' if shared else ''
        far = ''
        if f'import{i}' in state:
            imports = 'import app::index\n' + imports
            far = '\npub fn far() u32 {\n    return index::far()\n}\n'
        files[f'src/w{i}/w{i}.kova'] = f'''{imports}import std::serde

pub struct {record} {interfaces} {{
    pub x: ?{item} #key("x"),
    pub n: u32 = 5 #key("{key}"),
}}
{far}'''
        if f'local{i}' in state:
            files[f'src/w{i}/names.kova'] = 'pub fn seen() u32 {\n    return 1\n}\n'
        # Leave the declaration untouched. The other method still needs the field marks.
        if f'read{i}' in state:
            reader = name + ('<T: serde::Deserialize>' if generic else '')
            files[f'src/w{i}/manual.kova'] = f'''import std::serde

pub fn {reader}.deserialize(d: mut serde::Deserializer) {record}!serde::DeserializeError {{
    try d->skip()
    return {record}{{ x: null, n: 500 }}
}}
'''
        elif f'write{i}' in state:
            writer = name + ('<T: serde::Serialize>' if generic else '')
            files[f'src/w{i}/manual.kova'] = f'''import std::serde

pub fn (x: {writer}).serialize(s: mut serde::Serializer) !serde::SerializeError {{
    try s->write_text("w${{x.n}}")
}}
'''
        files[f'src/show{i}.kova'] = f'''import app::w{i}
import std::json
import std::serde

fn show{i}() String {{
    let r: {use}!serde::DocumentError = json::deserialize<{use}>("{{\\"x\\":{value},\\"n\\":6}}")
    if r.error != null {{
        return "bad"
    }}
    let text: String!serde::SerializeError = json::serialize(r)
    if text.error != null {{
        return "unwritten"
    }}
    return "${{text}} ${{r.n}}"
}}
'''
    calls = ' '.join(f'${{show{i}()}}' for i in range(COUNT))
    files['src/main.kova'] = f'''import std
import std::stdout

fn all() String {{
    return "{calls}"
}}

fn main(io: std::Io) !std::IoError {{
    try stdout::print("${{all()}}\\n", io)
}}
'''
    files['src/main.test.kova'] = 'test "all" {\n    debug_print(all())\n}\n'
    return files


def edits(seed, chain):
    # Change each dependency alone in both directions, then combine edits without resetting the store.
    if chain == 0:
        for key in ('import4', 'read5', 'write0', 'alias', 'module', 'field'):
            yield key, sources({key})
            yield 'undo ' + key, sources(set())
    rng = random.Random(f'{seed} {chain}')
    state = set()
    keys = ['alias', 'module', 'field']
    for i in range(COUNT):
        # Keep one method generated so the field marks always apply.
        keys.extend(f'{key}{i}' for key in ('import', 'local', 'key', rng.choice(('read', 'write'))))
    for _ in range(40):
        change = rng.sample(keys, rng.choice((1, 2, 3)))
        state.symmetric_difference_update(change)
        yield ', '.join(change), sources(state)

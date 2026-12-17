"""Cold std demands outside the body slice, specified by fixture input.

Resolve declaration spans from the std sources, not the checked recording.
The fixtures doing stdout output demand byte slice equality through std.
Other named demands are from each fixture's list and slice operations and
from their std helpers. These are refusals, not compared specialization rows.
"""

TEMPLATES = {
    'slice_eq': ('slice', b'fn (a: Slice<T: std::Equality>) == (b: Slice<T>) bool {'),
    'slice_len': ('slice', b'fn (xs: Slice<T>).len() usize {'),
    'slice_clone': ('slice', b'fn (xs: Slice<T: std::Clone>).clone() List<T> {'),
    'new': ('list', b'fn List<T>.new() List<T> {'),
    'from': ('list', b'fn List<T>.from(items: own []T) List<T> {'),
    'tail_room': ('list', b'fn (xs: List<T>).tail_room() usize {'),
    'allocation': ('list', b'fn (xs: List<T>).allocation() Ptr<T> {'),
    'grown_room': ('list', b'fn (xs: List<T>).grown_room(least: usize) usize {'),
    'move_allocation': ('list', b'fn (xs: mut List<T>)->move_allocation(room: usize, gap: usize) {'),
    'reserve': ('list', b'fn (xs: mut List<T>)->reserve(n: usize) {'),
    'make_tail_room': ('list', b'fn (xs: mut List<T>)->make_tail_room(n: usize) {'),
    'push': ('list', b'fn (xs: mut List<T>)->push(x: own T) {'),
    'append': ('list', b'fn (xs: mut List<T>)->append(items: own []T) {'),
    'append_copies': ('list', b'fn (xs: mut List<T>)->append_copies(items: []T) {'),
    'clear': ('list', b'fn (xs: mut List<T>)->clear() {'),
    'cleanup': ('list', b'fn (xs: mut List<T>)->cleanup() {'),
    'clone': ('list', b'fn (xs: List<T: std::Clone>).clone() List<T> {'),
    'list_eq': ('list', b'fn (a: List<T: std::Equality>) == (b: List<T>) bool {'),
}

BYTE_EQUALITY = set('''
accept array-runs borrows calls choices enums exprs field-places in-results items loop-chunks loops
match-optional match-optional-wide match-payload members moves operators
ordered-runs parameter-flow parameter-modes pointers run-item-views scalar-iterators small
statements strings tasks typed-locals view-locals views
'''.split())

LIST_STORAGE = '''new tail_room allocation grown_room move_allocation reserve make_tail_room
clear cleanup'''.split()
LIST_VALUES = 'push append_copies clone list_eq slice_eq slice_clone'.split()

EXTRA = {
    'array-runs': {'u64': ['slice_eq']},
    'in-results': {'u8': ['slice_len']},
    'items': {'u64': ['slice_eq'], 'bool': ['slice_eq']},
    'list-chunk-type': {'i16': LIST_STORAGE + LIST_VALUES},
    'nested-loop-passes': {'i16': ['slice_eq']},
    'loop-chunks': {'u64': LIST_STORAGE + LIST_VALUES + ['from', 'append']},
    'ordered-runs': {t: LIST_STORAGE + LIST_VALUES + ['from', 'append'] for t in ('u64', 'bool')},
    'run-item-views': {'Res': LIST_STORAGE + ['from', 'append']},
}


def declaration_keys(std):
    keys = {}
    for name, (module, header) in TEMPLATES.items():
        path = f'{module}.kova'
        source = (std / path).read_bytes()
        start = source.index(header + b'\n')
        end = source.index(b'\n}', start) + 2
        keys[name] = f'737464\t{path.encode().hex()}\t{start}\t{end}\tfunction\tconcrete'
    return keys


def expected_keys(fixture, keys):
    required = [keys['slice_eq'] + b'1:B2:u8'.hex()] if fixture in BYTE_EQUALITY else []
    for typ, templates in EXTRA.get(fixture, {}).items():
        arg = f'1:B{len(typ)}:{typ}' if typ != 'Res' else f'1:NA0:L{len(typ)}:{typ}0:'
        required.extend(keys[t] + arg.encode().hex() for t in templates)
    if len(set(required)) != len(required):
        raise ValueError(f'{fixture}: duplicate expected std demand')
    return required

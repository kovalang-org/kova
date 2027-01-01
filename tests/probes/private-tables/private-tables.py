"""The compiler with functions that read its tables directly: each must be refused as a private field."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
READS = r'src/(?:core|checked)/(?![^/]*\.test\.kova$)[^/]+\.kova$'

PART = ('fn read_{0}(c: Rules, i: u32) bool {{\n    let parts: ?tables::RowParts = c.input.types.row(i).parts\n'
        '    if parts == null {{\n        return false\n    }}\n    let _ = parts.{0}\n    return true\n}}')

# (the field, a function that reads it)
FIELD_READS = [
    ('rows', 'fn read_rows(c: Rules) usize {\n    return c.input.types.rows.len()\n}'),
    ('prefix_rows', 'fn read_prefix_rows(c: Rules) usize {\n    return c.input.types.prefix_rows.len()\n}'),
    ('fields', PART.format('fields')),
    ('variants', PART.format('variants')),
    ('held', PART.format('held')),
    ('thread', PART.format('thread')),
    ('records', 'fn read_records(b: BodyInput) usize {\n    return b.types.records.len()\n}'),
    ('homes', 'fn read_homes(c: Rules) usize {\n    return c.input.types.homes.len()\n}'),
    ('units', 'fn read_units(b: BodyInput) usize {\n    return b.files.units.len()\n}'),
    ('modules', 'fn read_modules(b: BodyInput) bool {\n    let _ = b.types.modules\n    return true\n}'),
    ('names', 'fn read_names(b: BodyInput) bool {\n    let _ = b.types.names\n    return true\n}'),
    ('constants', 'fn read_constants(b: BodyInput) bool {\n    let _ = b.types.constants\n    return true\n}'),
    ('defaults', 'fn read_defaults(b: BodyInput) bool {\n    let _ = b.types.defaults\n    return true\n}'),
    ('file_functions', 'fn read_file_functions(b: BodyInput) bool {\n    let _ = b.types.file_functions\n    return true\n}'),
    ('operators', 'fn read_operators(b: BodyInput) bool {\n    let _ = b.types.operators\n    return true\n}'),
    ('rejected', 'fn read_rejected(b: BodyInput) bool {\n    let _ = b.types.rejected\n    return true\n}'),
    ('exports', 'fn read_exports(b: BodyInput) bool {\n    let _ = b.types.exports\n    return true\n}'),
    ('scopes', 'fn read_scopes(b: BodyInput) usize {\n    return b.files.scopes.len()\n}'),
    ('imports', 'fn read_imports(b: BodyInput) bool {\n    let _ = b.scope.imports\n    return true\n}'),
    ('active', 'fn read_headers(b: BodyInput) bool {\n    return b.headers.active == null\n}'),
    ('live', 'fn read_library(p: tables::Prefix) usize {\n    return p.live.len()\n}'),
]

# Inside `src/tables`, what keeps a table's items gives none out but by a function that notes the question.
KEPT = {
    'Column': 's.operators', 'Grown': 's.rows', 'Numbered': 's.field_sites', 'Index': 's.rejected',
    'Pieces': 's.constants.values.parts', 'Part': 's.packages',
}
INSIDE = {name: f'fn read_{name.lower()}(s: TypeStore) bool {{\n    let _ = {table}.{"item" if name == "Part" else "items"}\n    return true\n}}'
          for name, table in KEPT.items()}

# Code generation: a field of the checked program or of the plan that keeps items, read from another module,
# and what it keeps them in, read from the module that has it.
CHECKED = ['functions', 'prefix_functions', 'tests', 'types', 'prefix_types', 'type_slots', 'headers', 'files', 'fields',
           'variants', 'func_params', 'tables', 'optional_slots', 'thunks', 'fn_entries', 'constants', 'callbacks']
PLAN = ['entries', 'index', 'calls', 'referenced', 'partial_index', 'partial_ops', 'test_inputs', 'constants', 'foreign',
        'closures', 'extents', 'outlines', 'pass_of', 'witnesses', 'tasks', 'transport', 'clones', 'keys', 'recipe_walk',
        'visits', 'visit_of', 'runners', 'loop_text']
IN_PLAN = ['entries', 'index', 'calls', 'referenced', 'partial_index', 'partial_ops', 'test_inputs', 'constants.index',
           'constants.rows', 'foreign.by_name', 'foreign.declarations', 'foreign.imports', 'foreign.exports',
           'foreign.inbound', 'foreign.public_entries', 'foreign.callbacks', 'foreign.addresses', 'foreign.bridges',
           'foreign.lanes', 'closures.rows', 'closures.admitted', 'closures.lexical', 'closures.dynamic', 'closures.named',
           'closures.thunks', 'closures.prototypes', 'closures.formals', 'extents.members', 'extents.local',
           'extents.sparse', 'outlines', 'pass_of', 'witnesses.index', 'witnesses.tables', 'witnesses.methods',
           'tasks.records', 'tasks.arguments', 'tasks.bindings', 'tasks.slots', 'tasks.detached', 'tasks.of',
           'transport.by_shape', 'transport.homes', 'clones.known.ops', 'clones.recipes', 'keys.known.ops', 'keys.recipes',
           'recipe_walk.nodes', 'visits', 'visit_of', 'runners', 'loop_text.of', 'loop_text.rows', 'cleanup.full',
           'cleanup.jobs', 'cleanup.steps', 'cleanup.parts', 'cleanup.arms', 'display.index', 'display.entries',
           'display.children', 'display.walk.nodes', 'cleanup.discovered', 'display.discovered', 'keys.known.discovered',
           'clones.known.discovered']


def reader(name, owner, path):
    return f'fn read_{name.replace(".", "_")}(x: {owner}) bool {{\n    return direct_read(x.{path}, x.{path})\n}}'


# What a function hands a table to.
SEEN = 'fn direct_read<T>(_: T, _: T) bool {\n    return true\n}'

# (a file to add, the imports it needs, its functions)
CODE = [
    ('src/core/direct_reads.kova', 'import kova_compiler::checked\n\n',
     [reader('checked.' + field, 'checked::Module', field) for field in CHECKED]
     + [reader(path, 'Plan', path + '.items') for path in IN_PLAN]),
    ('src/direct_reads.kova', 'import kova_compiler::core\n\n', [reader(field, 'core::Plan', field) for field in PLAN]),
    ('src/checked/direct_reads.kova', '', [reader(field, 'Module', field + '.items') for field in CHECKED]),
]

# A plain list, map or set in the plan or in the checked program notes nothing, so one that a body fills and a later
# body reads goes unseen: what a table may not be has to be named here, with the reason.
ONE = 'one body\'s own, empty again when it ends'
WORK = 'emptied by the planning of one recipe before it ends'
REPORT = 'only a report or the refusal of the whole image reads it'
PIECE = 'reached only by a number that stands in a row already asked for'
PLAIN = {
    'src/core': {
        'Plan': {'roots': 'the roots, before any body is planned', 'edges': 'summed when every body is planned',
                 'gaps': REPORT, 'discovery': REPORT, 'work': ONE, 'text_pieces': ONE,
                 'raw_pointers': 'read when every body is planned, to choose the tests whose pass is kept'},
        'DropBook': {'open': WORK, 'marks': WORK}, 'DisplayBook': {'pending': WORK, 'open': WORK},
        'RecipeWalk': {'edges': PIECE, 'work': WORK, 'component': WORK}, 'RecipeIndex': {'unresolved': REPORT},
        'PlanConstants': {'bytes': PIECE, 'texts': PIECE}, 'ForeignPlans': {'unresolved': REPORT},
        'ClosurePlans': {'adapters': REPORT}, 'LoopTexts': {'bytes': 'each names its body, and only that one looks'},
        'KeyPlans': {}, 'ClonePlans': {}, 'PlanTasks': {}, 'PlanWitnesses': {}, 'TransportPlans': {}, 'Extents': {},
        'CallTargets': {}, 'Types': {'known': 'an entry counts only within the body whose reads filled it'},
    },
    'src/checked': {'Module': {'pack_recipes': 'read when a pack of `std` is made, before any body',
                               'asked': 'filled by the check, and read with the roots, before any body is planned',
                               'type_origins': 'filled by the check, and read when all code is made, to keep it'}},
}


def plain():
    """The plain lists, maps and sets that aren't named in `PLAIN`, and the names there that are none."""
    wrong = []
    for folder, records in PLAIN.items():
        text = '\n'.join(f.read_text() for f in sorted((ROOT / folder).glob('*.kova')) if not f.name.endswith('.test.kova'))
        for record, known in records.items():
            body = re.search(rf'^(?:pub )?struct {record}(?:<[^\n]*>)? {{\n(.*?)^}}', text, re.M | re.S)
            found = set(re.findall(r'^    (?:pub )?(\w+): \??(?:List|Map|Set)<', body[1], re.M)) if body else {'the record itself'}
            wrong += [f'{record}.{field}, plain or named for nothing' for field in sorted(found ^ set(known))]
    return wrong


# A write of a declaration table, from a function that wasn't given the right to declare.
WRITE = 'fn write_operators(b: mut BodyInput) {\n    b.types->declare_operators(List<tables::DeclaredOperator>.new())\n}'
# Who makes that right: the check of a package, the search for a type's methods, the writer of `std`'s file, and
# the record of a check, which answers what bodies asked when all of them are checked.
DECLARE = {'src/prefix_write.kova', 'src/checker/check_package.kova', 'src/checker/written_methods.kova',
           'src/checker/reads.kova'}

# A top-level function and its name. Formatted source has its last brace alone in the first column.
FUNCTION = re.compile(r'^(?:pub |export )*fn (?:\([^\n]*?\)(?:\.|->))?(\w+).*?^\}\n', re.M | re.S)
CALLED = {'row', 'declare_operators', 'new'}


def main():
    if sys.argv[1:] == ['--plain']:
        if wrong := plain():
            sys.exit(f'private-tables: {", ".join(wrong)}')
        return

    sys.path.insert(0, str(ROOT / 'tools'))
    import compiler_package
    kova = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory() as folder:
        package = Path(folder) / 'compiler'
        compiler_package.copy(ROOT, package)
        # Which field is refused follows from the declarations. Without the functions, but those that the reads call,
        # the probe takes a fifth of the time.
        for source in package.rglob('*.kova'):
            if source.name.endswith('.test.kova'):
                source.unlink()
            else:
                source.write_text(FUNCTION.sub(lambda f: f[0] if f[1] in CALLED else '', source.read_text()))
        added = package / 'src/checker/direct_reads.kova'
        added.write_text('import kova_compiler::tables\n\n' + '\n\n'.join([text for _, text in FIELD_READS] + [WRITE]) + '\n')
        (package / 'src/tables/direct_reads.kova').write_text('\n\n'.join(INSIDE.values()) + '\n')
        for name, imports, functions in CODE:
            (package / name).write_text(imports + '\n\n'.join(functions + [SEEN]) + '\n')
        run = subprocess.run([kova, 'check'], cwd=package, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    said = run.stdout + run.stderr
    refused = re.findall(r'src/checker/direct_reads\.kova:\d+:\d+: (?:error|warning)\[private-field\]: `(\w+)`', said)
    missing = [field for field, _ in FIELD_READS if field not in refused]
    inside = re.findall(r'src/tables/direct_reads\.kova:\d+:\d+: (?:error|warning)\[private-field\]: `items?` is a field of `cells::(\w+)<', said)
    missing += [name for name in KEPT if name not in inside]
    for name, _, functions in CODE:
        lines = set(re.findall(rf'(?m)^{re.escape(name)}:(\d+):\d+: (?:error|warning)\[private-field\]', said))
        if len(lines) != len(functions):
            missing.append(f'{len(functions) - len(lines)} of {name}')
    if not re.search(r'direct_reads\.kova:\S+ (?:error|warning)\[argument-count\]', said):
        missing.append('a write without the right to declare')
    makers = {str(f.relative_to(ROOT)) for f in (ROOT / 'src').rglob('*.kova')
              if not f.name.endswith('.test.kova') and 'cells::Declarations.new' in f.read_text()}
    missing += sorted(makers - DECLARE)
    missing += plain()
    # Two tables with one question would pass an item of one for an item of the other.
    tables = {}
    for f in (ROOT / 'src').rglob('*.kova'):
        if not f.name.endswith('.test.kova'):
            for kept, asks in re.findall(r'(\w+<[^\n]*>)\.(?:new|of)\(cells::Question\.(\w+)', f.read_text()):
                tables.setdefault(asks, set()).add(kept)
    missing += [f'the question {asks} of two tables' for asks, kept in sorted(tables.items()) if len(kept) > 1]
    if run.returncode == 0 or missing:
        print(said[-4000:])
        sys.exit(f'private-tables: a table is open: {", ".join(missing) or "all"}')
    print(f'private-tables: {len(FIELD_READS) + len(KEPT) + sum(len(functions) for _, _, functions in CODE)} direct reads and a write refused')


main()

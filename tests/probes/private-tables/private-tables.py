"""The checker with functions that read its tables directly: each must be refused as a private field."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'tools'))
import compiler_package  # noqa: E402

PART = ('fn read_{0}(c: Rules, i: u32) bool {{\n    let parts: ?tables::RowParts = c.input.types.row(i).parts\n'
        '    if parts == null {{\n        return false\n    }}\n    let _ = parts.{0}\n    return true\n}}')

# (the field, a function that reads it)
READS = [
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
    'Memo': 's.type_spellings', 'Pieces': 's.constants.values.parts', 'Members': 's.row(0).own_parts().fields',
    'Part': 's.row(0).own_parts().held',
}
INSIDE = {name: f'fn read_{name.lower()}(s: TypeStore) bool {{\n    let _ = {table}.{"item" if name == "Part" else "items"}\n    return true\n}}'
          for name, table in KEPT.items()}

# A write of a declaration table, from a function that wasn't given the right to declare.
WRITE = 'fn write_operators(b: mut BodyInput) {\n    b.types->declare_operators(List<tables::DeclaredOperator>.new())\n}'
# Who makes that right: the check of a package, the search for a type's methods, and the writer of `std`'s file.
DECLARE = {'src/prefix_write.kova', 'src/checker/check_package.kova', 'src/checker/written_methods.kova'}


def main():
    kova = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory() as folder:
        package = Path(folder) / 'compiler'
        compiler_package.copy(ROOT, package)
        added = package / 'src/checker/direct_reads.kova'
        added.write_text('import kova_compiler::tables\n\n' + '\n\n'.join([text for _, text in READS] + [WRITE]) + '\n')
        (package / 'src/tables/direct_reads.kova').write_text('\n\n'.join(INSIDE.values()) + '\n')
        run = subprocess.run([kova, 'check'], cwd=package, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    said = run.stdout + run.stderr
    refused = re.findall(r'src/checker/direct_reads\.kova:\d+:\d+: (?:error|warning)\[private-field\]: `(\w+)`', said)
    missing = [field for field, _ in READS if field not in refused]
    inside = re.findall(r'src/tables/direct_reads\.kova:\d+:\d+: (?:error|warning)\[private-field\]: `items?` is a field of `cells::(\w+)<', said)
    missing += [name for name in KEPT if name not in inside]
    if not re.search(r'direct_reads\.kova:\S+ (?:error|warning)\[argument-count\]', said):
        missing.append('a write without the right to declare')
    makers = {str(f.relative_to(ROOT)) for f in (ROOT / 'src').rglob('*.kova')
              if not f.name.endswith('.test.kova') and 'cells::Declarations.new' in f.read_text()}
    missing += sorted(makers - DECLARE)
    if run.returncode == 0 or missing:
        print(said[-4000:])
        sys.exit(f'private-tables: a table is open: {", ".join(missing) or "all"}')
    print(f'private-tables: {len(READS) + len(KEPT)} direct reads and a write refused')


main()

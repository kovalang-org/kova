"""The checker with functions that read its tables directly: each must be refused as a private field."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'tools'))
import compiler_package  # noqa: E402

# (the field, a function that reads it)
READS = [
    ('rows', 'fn read_rows(c: Rules) usize {\n    return c.input.types.rows.len()\n}'),
    ('prefix_rows', 'fn read_prefix_rows(c: Rules) usize {\n    return c.input.types.prefix_rows.len()\n}'),
    ('fields', 'fn read_fields(c: Rules, i: u32) usize {\n    return c.input.types.row(i).parts.fields.len()\n}'),
    ('variants', 'fn read_variants(c: Rules, i: u32) bool {\n    return c.input.types.row(i).parts.variants == null\n}'),
    ('held', 'fn read_held(c: Rules, i: u32) tables::HeldState {\n    return c.input.types.row(i).parts.held\n}'),
    ('thread', 'fn read_thread(c: Rules, i: u32) tables::ThreadState {\n    return c.input.types.row(i).parts.thread\n}'),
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
    ('live', 'fn read_library(p: tables::Prefix) usize {\n    return p.live.len()\n}'),
]


def main():
    kova = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory() as folder:
        package = Path(folder) / 'compiler'
        compiler_package.copy(ROOT, package)
        added = package / 'src/checker/direct_reads.kova'
        added.write_text('import kova_compiler::tables\n\n' + '\n\n'.join(text for _, text in READS) + '\n')
        run = subprocess.run([kova, 'check'], cwd=package, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    said = run.stdout + run.stderr
    refused = re.findall(r'src/checker/direct_reads\.kova:\d+:\d+: (?:error|warning)\[private-field\]: `(\w+)`', said)
    missing = [field for field, _ in READS if field not in refused]
    if run.returncode == 0 or missing:
        print(said[-4000:])
        sys.exit(f'private-tables: a direct read compiles: {", ".join(missing) or "all"}')
    print(f'private-tables: {len(READS)} direct reads refused')


main()

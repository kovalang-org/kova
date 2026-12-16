#!/usr/bin/env python3
"""Write the slice's packages, one per directory of fixtures/.

  generate.py OUT [--depth N] [--fast]

A fixture directory holds its program, either `NAME.kova` (copied as it is) or `NAME.kova.py` (a module whose
`source(depth)` returns it; modules directly in fixtures/ are shared by such generators), a README.md saying what it
checks, and optionally a `fixture.toml`:

  flags = ["--invalid"]   # seam_fixtures.py's flags for recording it; default none
  fast = false            # leave it out of `tools/test.py fast`'s receipt; default in

Each program is written to OUT/<fixture>/NAME.kova, with `--fast` only those of fast's receipt. OUT/record.toml
declares their recordings for tools/selfhost/receipts.py, and each is printed as a line `FIXTURE PROGRAM FLAGS...`
for recording by hand."""

import argparse
import importlib.util
import json
from pathlib import Path
import sys
import tomllib

FIXTURES = Path(__file__).resolve().parent / 'fixtures'


def program(fixture, depth):
    """The program's file name and text."""
    sources = sorted(fixture.glob('*.kova')) + sorted(fixture.glob('*.kova.py'))
    if len(sources) != 1:
        sys.exit(f'{fixture}: expected one NAME.kova or NAME.kova.py, found {[s.name for s in sources]}')
    source = sources[0]
    if source.suffix == '.kova':
        return source.name, source.read_text(encoding='utf-8')
    spec = importlib.util.spec_from_file_location(f'{fixture.name}_source', source)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return source.stem, module.source(depth)


def main():
    cli = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    cli.add_argument('out', type=Path)
    cli.add_argument('--depth', type=int, default=32_768)
    cli.add_argument('--fast', action='store_true')
    args = cli.parse_args()
    if args.depth < 1:
        cli.error('--depth must be positive')
    sys.path.insert(0, str(FIXTURES))
    out = args.out.resolve()
    records = []
    for fixture in sorted(p for p in FIXTURES.iterdir() if p.is_dir() and p.name != '__pycache__'):
        declared = fixture / 'fixture.toml'
        spec = tomllib.loads(declared.read_text()) if declared.exists() else {}
        if set(spec) - {'flags', 'fast'}:
            sys.exit(f'{declared}: unknown keys {sorted(set(spec) - {"flags", "fast"})}')
        if args.fast and not spec.get('fast', True):
            continue
        name, text = program(fixture, args.depth)
        path = out / fixture.name / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding='utf-8')
        flags = spec.get('flags', [])
        records.append(f'{json.dumps(fixture.name)} = {{ source = {json.dumps(str(path))}, flags = {json.dumps(flags)} }}\n')
        print(fixture.name, path, *flags)
    (out / 'record.toml').write_text(''.join(records), encoding='utf-8')


if __name__ == '__main__':
    main()

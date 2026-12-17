#!/usr/bin/env python3
"""Write the slice's packages, one per directory of fixtures/.

  generate.py OUT [--depth N] [--fast]

A fixture directory holds its program, a `NAME.kova` file (copied as it is), a `program/` package (only its root file can have bodies), or `NAME.kova.py` (a module whose
`source(depth)` returns it; modules directly in fixtures/ are shared by such generators), a README.md saying what it
checks, and optionally a `fixture.toml`:

  flags = ["--invalid"]   # seam_fixtures.py's flags for recording it; default none
  fast = false            # leave it out of `tools/test.py fast`'s receipt; default in

  body_targets = ["func"] # function rows that must compare equal in the checked image
  fact_targets = ["func"] # the same, but also require a fully compared facts packet
  constraint_sites = 8   # require this many concrete calls resolved through constraints
  independent = true     # no recorded body inputs, reach flags or fact ordinals
  source_graph_gaps = true # every unlowered graph key must have a source-backed refusal
  parse_refusal = true   # compare parser diagnostics only, with no body replay
  [fact_refusals]         # first fact gap required for named checked bodies
  unsealed = "a reason"

  [std_skips]             # unported concrete std demands, by type argument and template name
  u8 = ["slice_eq"]      # byte slice equality, also demanded by stdout output

  [diagnostic_exclusions] # bodies whose recorded diagnostics may be skipped, and why
  func = "outside the slice: …"

Each program is written to OUT/<fixture>/NAME.kova and its exclusions and targets to text files beside it,
with `--fast` only those of fast's receipt. OUT/record.toml
declares their recordings for tools/selfhost/receipts.py, and each is printed as a line `FIXTURE PROGRAM FLAGS...`
for recording by hand."""

import argparse
import importlib.util
import json
import shutil
from pathlib import Path
import sys
import tomllib

import standard_skips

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
    cli.add_argument('--std-dir', type=Path, default=Path(__file__).resolve().parents[3] / 'lib/std')
    args = cli.parse_args()
    if args.depth < 1:
        cli.error('--depth must be positive')
    sys.path.insert(0, str(FIXTURES))
    out = args.out.resolve()
    records = []
    std_keys = standard_skips.declaration_keys(args.std_dir)
    for fixture in sorted(p for p in FIXTURES.iterdir() if p.is_dir() and p.name != '__pycache__'):
        declared = fixture / 'fixture.toml'
        spec = tomllib.loads(declared.read_text()) if declared.exists() else {}
        unknown = set(spec) - {
            'flags', 'fast', 'body_targets', 'fact_targets', 'diagnostic_exclusions', 'fact_refusals',
            'independent', 'parse_refusal', 'std_skips', 'source_graph_gaps', 'constraint_sites',
        }
        if unknown:
            sys.exit(f'{declared}: unknown keys {sorted(unknown)}')
        if args.fast and not spec.get('fast', True):
            continue
        config = out / fixture.name
        config.mkdir(parents=True, exist_ok=True)
        package = fixture / 'program'
        if package.is_dir():
            path = config / 'program'
            shutil.copytree(package, path)
        else:
            name, text = program(fixture, args.depth)
            path = config / name
            path.write_text(text, encoding='utf-8')
        for field, filename in (('diagnostic_exclusions', 'exclusions.tsv'), ('fact_refusals', 'fact_refusals.tsv')):
            reasons = spec.get(field, {})
            if not isinstance(reasons, dict) or any(
                not isinstance(reason, str) or not body or not reason
                or any(c in body or c in reason for c in '\t\r\n')
                for body, reason in reasons.items()
            ):
                sys.exit(f'{declared}: {field} must map body names to single-line reasons')
            (config / filename).write_text(
                ''.join(f'{body}\t{reason}\n' for body, reason in reasons.items()), encoding='utf-8')
        (config / 'std_skips.tsv').write_text(
            ''.join(f'{key}\n' for key in standard_skips.expected_keys(fixture.name, spec.get('std_skips', {}), std_keys)),
            encoding='utf-8')
        targets = {}
        for kind, marker in (('body_targets', ''), ('fact_targets', '+')):
            entries = spec.get(kind, [])
            if not isinstance(entries, list):
                sys.exit(f'{declared}: {kind} must be a list')
            for body in entries:
                if (not isinstance(body, str) or not body or body.startswith('+')
                        or any(c in body for c in '\t\r\n') or body in targets):
                    sys.exit(f'{declared}: body_targets and fact_targets must list distinct single-line body names')
                targets[body] = marker
        (config / 'body_targets.txt').write_text(
            ''.join(f'{marker}{body}\n' for body, marker in targets.items()), encoding='utf-8')
        if 'constraint_sites' in spec:
            count = spec['constraint_sites']
            if type(count) is not int or count <= 0 or not spec.get('independent', False):
                sys.exit(f'{declared}: constraint_sites requires a positive count and independent replay')
            (config / 'constraint_sites').write_text(str(count), encoding='utf-8')
        if spec.get('independent', False):
            (config / 'independent').touch()
        if spec.get('source_graph_gaps', False):
            if not spec.get('independent', False):
                sys.exit(f'{declared}: source_graph_gaps requires independent checking')
            (config / 'source_graph_gaps').touch()
        flags = spec.get('flags', [])
        if spec.get('parse_refusal', False):
            if '--invalid' not in flags or package.is_dir() or any(spec.get(key) for key in (
                'body_targets', 'fact_targets', 'diagnostic_exclusions', 'fact_refusals', 'independent', 'std_skips',
            )):
                sys.exit(f'{declared}: parse_refusal requires one invalid source and no body expectations')
            (config / 'parse_refusal').touch()
        records.append(f'{json.dumps(fixture.name)} = {{ source = {json.dumps(str(path))}, flags = {json.dumps(flags)} }}\n')
        print(fixture.name, path, *flags)
    (out / 'record.toml').write_text(''.join(records), encoding='utf-8')


if __name__ == '__main__':
    main()

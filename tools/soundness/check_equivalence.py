#!/usr/bin/env python3
"""Scoped verdict isolation check against the ordinary one-process-per-row CLI."""

import argparse
from collections import Counter
from itertools import batched
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True

from driver import KOVA, Stop, batch_check, single_check
from packed import CHECK_CHUNK
from source_layout import source_target

SLICES = {
    'views': 'v-string-local-slice',
    'moves': 'm-string-local-let-again-loop',
    'drops': 'd-string-literal-loop',
    'same-call': 'route',
}


def relative_headers(work):
    # The same c.h in three packages must see each package's own search paths.
    # The middle one lacks an include; neither good neighbor can supply it.
    for name, number in (('header-before', 42), ('header-missing', None), ('header-after', 43)):
        row = work / name
        (row / 'src/headers').mkdir(parents=True)
        (row / 'kova.toml').write_text('name = "header_order"\nversion = "0.1.0"\n')
        (row / 'src/system_headers').mkdir()
        (row / 'c.h').write_text('''#include <order_first.h>
#include <order_second.h>
#include <src/order_third.h>
#if ORDER_NUMBER != FIRST + SECOND
#error read from the wrong package
#endif
''')
        (row / 'src/headers/order_first.h').write_text(f'#define FIRST {number or 0}\n')
        (row / 'src/system_headers/order_second.h').write_text('#define SECOND 1\n')
        if number is not None:
            (row / 'src/order_third.h').write_text(f'#define ORDER_NUMBER {number + 1}\n')
        (row / 'src/p.test.kova').write_text('''import c
import std::testing

test "relative headers" {
    testing::expect(i32(c::ORDER_NUMBER) > 0)
}
''')
        yield name, ('relative headers', row)


def sources(pkg):
    return {p.relative_to(pkg): p.read_bytes() for p in pkg.rglob('*.kova')}


def verify(kova, work):
    rows = {}
    for family, only in SLICES.items():
        directory = work / family
        subprocess.run([sys.executable, Path(__file__).with_name('gen.py'), directory,
                        '--matrix', family, '--only', only], check=True)
        for row in sorted(directory.iterdir()):
            rows[row.name] = (family, row)
        if all(of != family for of, _ in rows.values()):
            raise ValueError(f'{family}: gen.py writes no row for {only}')

    clean = next(row for _, row in rows.values() if (row / 'expect').read_text().startswith('accept '))
    for name in ('clean-before', 'planted-error', 'clean-after'):
        rows[name] = ('planted', shutil.copytree(clean, work / name))
    # Force a real rewrite even if the generator already emits canonical text.
    with (rows['clean-before'][1] / 'p.test.kova').open('a') as f:
        f.write('\n\n')
    bad = rows['planted-error'][1] / 'p.test.kova'
    with bad.open('a') as f:
        f.write('\ntest "planted" {\n    missing_batch_symbol()\n}\n')

    # A writable-only error invalidates the pair even without a call to its twin.
    twin = work / 'itertwin_resume_view'
    twin.mkdir()
    shutil.copyfile(Path(__file__).with_name('probes') / (twin.name + '.kova'), twin / 'p.test.kova')
    rows[twin.name] = ('iterator twin', twin)
    rows.update(relative_headers(work))
    timeout = 120
    stop = Stop(560)
    env = dict(os.environ, TMPDIR=str(work), CPATH='src/headers:', C_INCLUDE_PATH='src/system_headers',
               XDG_CACHE_HOME='cache')
    alone = {}
    rewritten = {}
    for name, (_, row) in rows.items():
        pkg = shutil.copytree(row, work / 'alone' / row.name)
        checked = single_check(kova, pkg, env, timeout, stop)
        if checked is None or checked[0] not in (0, 1) or (checked[0] == 1 and not checked[1]):
            raise ValueError(f'{name}: did not get an ordinary verdict: {checked}')
        alone[name] = checked
        rewritten[name] = sources(pkg)
    if rewritten['clean-before'] == sources(rows['clean-before'][1]):
        raise ValueError('clean-before: expected a formatting rewrite')
    for name, want in (('clean-before', (0, set())), ('planted-error', (1, {'unknown-function'})),
                       ('clean-after', (0, set())), (twin.name, (1, {'borrowed'})),
                       ('header-before', (0, set())),
                       ('header-after', (0, set()))):
        if alone[name][:2] != want:
            raise ValueError(f'{name}: expected {want}, got {alone[name]}')

    if alone['header-missing'][0] != 1 or 'c-header' not in alone['header-missing'][1]:
        raise ValueError(f"header-missing: expected c-header, got {alone['header-missing']}")

    # An enabled standalone census must not accumulate across rows or add
    # a process-wide stderr trailer to the batch protocol.
    batch_env = dict(env, KOVA_INTERNAL_INSTANCE_CENSUS='1')
    for names in (list(rows), list(reversed(rows))):
        with tempfile.TemporaryDirectory(dir=work) as scratch:
            paths = [shutil.copytree(rows[name][1], Path(scratch) / name) for name in names]
            for chunk in batched(paths, CHECK_CHUNK):
                targets = [source_target(path) for path in chunk]
                records, recovery = batch_check(kova, targets, scratch, batch_env, timeout, stop)
                if recovery is not None or len(records) != len(chunk):
                    raise ValueError(f'check batch ended after {len(records)}/{len(chunk)} records: {recovery}')
                for path, record in zip(chunk, records, strict=True):
                    name = path.name
                    if record != alone[name]:
                        raise ValueError(f'{name}: alone {alone[name]}, batch {record}')
                    if sources(path) != rewritten[name]:
                        raise ValueError(f'{name}: batch and standalone rewrites differ')
    for family, count in Counter(family for family, _ in rows.values()).items():
        print(f'{family}: {count} identical standalone/batch verdicts (forward and reverse)')


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--kova', type=Path, default=KOVA)
    args = ap.parse_args()
    with tempfile.TemporaryDirectory(prefix='kova-check-equivalence-', dir='/var/tmp') as tmp:
        verify(args.kova.resolve(strict=True), Path(tmp))

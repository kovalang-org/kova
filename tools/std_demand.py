#!/usr/bin/env python3
"""Regenerate std's development code pack roots from source builds.

    python3 tools/std_demand.py kova-out/compiler/bin/kova   # tools/dev_compiler.py's

Count each program once per image form. Plain functions are implicit. The
compiler resolves the remaining hints against embedded std alone, so stale
or unrecognised identities can only reduce coverage.
"""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
# body_identity: package / anonymous namespace after a declaration tag.
PACKAGE = re.compile(r'[A-Z][PA]\d+:')


def symbols(lines):
    for line in lines:
        if not line.startswith('frag\t'):
            continue
        _, form, name, _ = line.split('\t', 3)
        if form not in ('hosted', 'written') or PACKAGE.search(name):
            continue
        if name.startswith(('kova|I', 'core ')):
            yield form, name


def collect(kova, work, job):
    package, command = job
    with tempfile.TemporaryDirectory(dir=work) as tmp:
        dest = Path(tmp) / 'pkg'
        shutil.copytree(package, dest, ignore=shutil.ignore_patterns('kova-out'))
        dump = Path(tmp) / 'results'
        env = dict(os.environ, XDG_CACHE_HOME=str(work / 'cache'), KOVA_CACHE='0',
                   KOVA_INTERNAL_NO_STD_PACK='1', KOVA_INTERNAL_RESULT_HASHES=str(dump),
                   KOVA_INTERNAL_RESULT_HASHES_ONLY='1')
        # Negative cases and packages without this entry point contribute nothing.
        result = subprocess.run([kova, command, dest], cwd=tmp, env=env,
                                capture_output=True, timeout=120)
        if result.returncode < 0:
            raise SystemExit(f'{package}: {command} died by signal {-result.returncode}')
        if result.returncode or not dump.exists():
            return set()
        with dump.open() as f:
            return set(symbols(f))


def write(text, root=ROOT):
    (root / 'compiler/std_demand.txt').write_text(text)
    # The frozen Zig compiler embeds its own copy.
    frozen = root / 'src/std_demand.txt'
    if frozen.exists():
        frozen.write_text(text)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova', type=Path)
    parser.add_argument('-j', type=int, default=3)
    args = parser.parse_args()
    packages = sorted({p.parent for pattern in ('bench/*/kova/kova.toml', 'tests/cases/*/*/kova.toml')
                       for p in ROOT.glob(pattern)})
    counts = Counter()
    kova = args.kova.resolve()
    with tempfile.TemporaryDirectory() as tmp, ThreadPoolExecutor(args.j) as pool:
        jobs = [(p, cmd) for p in packages for cmd in ('build', 'test')]
        for names in pool.map(lambda job: collect(kova, Path(tmp), job), jobs):
            counts.update(names)
    roots = sorted({name for (_, name), count in counts.items() if count >= 2})
    if not roots:
        raise SystemExit('no demand found')
    write(''.join(name + '\n' for name in roots))


if __name__ == '__main__':
    main()

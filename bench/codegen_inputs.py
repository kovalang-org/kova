#!/usr/bin/env python3
"""Prepare the pinned public inputs for codegen.py."""
import argparse
import gzip
import json
from pathlib import Path
import shutil
import subprocess as sp
import zipfile

from build_vs_run import builds, checks
from codegen import APPS, FIXTURES, verify
import pinned


def prepare(root):
    fixtures = root / 'fixtures'
    fixtures.mkdir(parents=True)
    for name, revision in APPS.items():
        dest = root / 'apps' / name
        sp.run(['git', 'clone', '-q', '--depth=1', '--branch=v0.2.0',
                f'https://github.com/kovalang-org/{name}', dest], check=True)
        sp.run(['git', 'cat-file', '-e', revision], cwd=dest, check=True)
    for name in FIXTURES:
        if name.endswith('.jq'):
            shutil.copyfile(root / 'apps/kjq/tools/filters' / name, fixtures / name)
    checks.markdown_checks(fixtures, {})
    for key, spec in json.loads((builds.HERE / 'vtebench.json').read_text()).items():
        if key + '.bin' in FIXTURES:
            folder = builds.source('vtebench') / 'benchmarks' / key
            setup, body = checks.generate(folder / 'setup'), checks.generate(folder / 'benchmark')
            (fixtures / (key + '.bin')).write_bytes(setup + body * spec['repeats'])
    # Use the archived raw stream, independent of the host zlib version.
    path = pinned.fetch('https://raw.githubusercontent.com/MiloszKrajewski/SilesiaCorpus/'
                        '3f3fa2cdbbb3795c903b74e774acb309e1360337/dickens.zip',
                        'b0fcae3adb0334b5b3b73b1d1d06edfc5839c0bb7561255e0c490ab4682b46cc', root / 'dickens.zip')
    with zipfile.ZipFile(path) as archive:
        member = archive.getinfo('dickens')
        with archive.open(member):
            start = archive.fp.tell()
        (fixtures / 'dickens.deflate').write_bytes(path.read_bytes()[start:start + member.compress_size])
    events = root / 'events.gz'
    sp.run(['curl', '-fsSL', 'https://data.gharchive.org/2015-01-01-15.json.gz', '-o', events], check=True)
    with gzip.open(events) as stream, (fixtures / 'events.ndjson').open('wb') as out:
        shutil.copyfileobj(stream, out)
    verify(fixtures)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('dir', type=Path)
    prepare(parser.parse_args().dir)

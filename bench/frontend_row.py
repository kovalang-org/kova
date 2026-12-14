"""Frozen inputs and phase detail for the front-end scoreboard program."""

import re
from statistics import median
import tarfile

from common import ROOT, table

ROW = 'frontend'
SNAPSHOT = ROOT / 'bench/frontend/snapshot.tar.xz'
SHA256 = '0e0ad4fcc27e52f01605fa6d92a9fb4039c7a66993406546b481e0a90bb1be9c'
PHASES = ('lex', 'parse', 'format', 'whole')
TIMINGS = re.compile(rb'wall_ns' + b''.join(b' ' + name.encode() + rb'=([0-9]+)' for name in PHASES) + rb'\n')


def fixture(out):
    """Return the extracted snapshot and the corpus manifest (sorted, relative, NUL-terminated paths)."""
    root = out / 'inputs/frontend'
    return root / 'snapshot', root / 'paths'


def extract(out):
    snapshot, manifest = fixture(out)
    snapshot.mkdir(parents=True)
    with tarfile.open(SNAPSHOT, 'r:xz') as archive:
        archive.extractall(snapshot, filter='data')
    paths = sorted(p.relative_to(snapshot).as_posix().encode() for p in snapshot.rglob('*.kova'))
    manifest.write_bytes(b'\0'.join(paths) + b'\0')


def phase_ns(output):
    _, _, detail = output.partition(b'\n')
    match = TIMINGS.fullmatch(detail)
    if not match:
        raise ValueError(f'invalid front-end phase timings: {detail[:160]!r}')
    times = dict(zip(PHASES, map(int, match.groups()), strict=True))
    if times['whole'] < sum(times[p] for p in PHASES[:-1]):
        raise ValueError('front-end phases exceed whole-loop elapsed time')
    return times


def phase_medians(samples):
    times = [s['phase_ns'] for s in samples if 'phase_ns' in s]
    return {p: median(t[p] for t in times) for p in PHASES} if times else {}


def phase_table(series):
    rows = [(lane, *(f'{times[p] / 1e6:.2f}' for p in PHASES))
            for lane, samples in series.items() if (times := phase_medians(samples))]
    if not rows:
        return []
    return ['Front-end elapsed time in ms (excludes input preloading; not the CPU time used for the score):',
            table('Lane,Lex,Parse,Format,Whole loop', rows)]

#!/usr/bin/env python3
"""Random programs in the ordinary mode. `check` alone doesn't write what the lowering needs of a body (its facts), so a body that
`kova check` accepts can still be given up on by `kova test`, `build` and `run`, and no run of state_fuzz.py shows it.

    ordinary.py --kova KOVA --out DIR [--count N] [--seed N] [-j N]    N valid programs, checked by `check` and by `build`

A program is valid when the old engine accepts it without a warning. `build` checks a library's bodies and its tests as `test` does,
but has nothing to build. So all that it accepts are then built and run by `test --sanitize` with the new checker alone. A build that
ends in a panic or an error that is no report on the program (`BadFacts`) is an INTERNAL ERROR and never "given up".
In DIR: ordinary.txt, one reduced program for each stop."""
import argparse
import collections
import concurrent.futures as cf
import os
import re
import shutil
import sys
import tempfile
from pathlib import Path

import state_fuzz as sf


class Ordinary:
    """In it `sf.compare` runs `kova build`, one package at a time."""
    def __enter__(self):
        self.run = run = sf.subprocess.run

        def tested(command, **kw):
            if command[1:] == ['check', '.']:
                command = [command[0], 'build', '.']
            return run(command, **kw)
        sf.subprocess.run = tested

    def __exit__(self, *_):
        sf.subprocess.run = self.run


def batch(job):
    kova, number, size = job
    kept, compare = [], sf.compare

    def noted(kova, package, funcs, want=None):
        got = compare(kova, package, funcs, want)
        kept.extend((f, got.verdict.get(i), got.reason.get(i)) for i, f in enumerate(funcs) if not got.codes.get(i) and not got.warned.get(i))
        return got
    sf.compare = noted
    try:
        sf.batch((kova, number, size, 1, 2, 0, ()))
    finally:
        sf.compare = compare
    kept = list({sf.key_of(f): (f, v, r) for f, v, r in kept}.values())
    count, stops, odd, accepted = collections.Counter(), collections.defaultdict(list), [], []
    scratch = Path(tempfile.mkdtemp(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')))
    try:
        for at in range(0, len(kept), 60):
            some = kept[at:at + 60]
            with Ordinary():
                got = sf.compare(kova, scratch / 'p', [f for f, _, _ in some])
            for i, (f, checked, _) in enumerate(some):
                now = got.verdict.get(i)
                count['programs'] += 1
                count[f'check {checked}, build {now}'] += 1
                if now in ('crash', 'hang'):
                    count['INTERNAL ERROR'] += 1
                if now == 'accept':
                    accepted.append(f.packed())
                if now == 'decline':
                    stops[got.reason[i], checked != 'decline'].append(f.packed())
                elif now != 'accept':
                    odd.append((str(now), sf.text_of(f, 'walk0', test=False)))
            for i, kind, detail, _ in got.finds:
                if kind == 'output' and i is not None and sf.BESIDE.search(sf.text_of(some[i][0], 'walk', test=False)):
                    count['write beside a view, lost by the older engine'] += 1  # as in state_fuzz.py
                    continue
                if kind in ('unsafe', 'verdict', 'output', 'crash', 'hang') and i is not None and detail != 'ordered warnings: lacks ; adds ':
                    count['find: ' + kind] += 1
                    odd.append((kind + ' ' + detail, sf.text_of(some[i][0], 'walk0', test=False)))
    finally:
        shutil.rmtree(scratch)
    if accepted:
        _, did, finds = sf.execute((kova, number, accepted, 'cut'))
        count.update({'run: ' + k: n for k, n in did.items() if k != 'not built'})
        for f in finds:
            kind = f['kind']
            if kind in ('build', 'given up in build'):
                errors = set(re.findall(r'error\[([\w-]+)\]', f['text']))
                internal = 'panic: ' in f['text'] or not errors
                kind = 'INTERNAL ERROR' if internal else 'run: not built, ' + ', '.join(sorted(errors))
            elif kind == 'sanitizer':
                kind = 'SANITIZER REPORT'
            count[kind] += 1
            if kind != 'stuck':
                said = next((l.strip() for l in f['text'].splitlines() if re.search('panic: |error|SUMMARY', l)), f['text'][-200:])
                odd.append((f'{kind}: {said}', f['program']))
    return number, count, {k: (len(v), min(v, key=lambda t: len(str(t)))) for k, v in stops.items()}, odd


def reduced(job):
    kova, (stop, only), tree = job
    with Ordinary():
        return stop, only, sf.reduce_decline((kova, stop, tree))[2]


def ordinary(args):
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    total, stops, odd, number = collections.Counter(), collections.defaultdict(list), [], args.seed
    with cf.ProcessPoolExecutor(args.jobs) as pool:
        going = collections.deque()
        while going or total['programs'] < args.count:
            while total['programs'] < args.count and len(going) < args.jobs + 1:
                going.append(pool.submit(batch, (args.kova, number, 60)))
                number += 1
            _, count, some, strange = going.popleft().result()
            total.update(count)
            odd += strange
            for key, found in some.items():
                stops[key].append(found)
        order = sorted(stops, key=lambda k: -sum(n for n, _ in stops[k]))
        jobs = [(args.kova, key, min((t for _, t in stops[key]), key=lambda t: len(str(t)))) for key in order]
        texts = {(stop, only): text for stop, only, text in pool.map(reduced, jobs)}
    given_up = sum(n for some in stops.values() for n, _ in some)
    alone = sum(n for (_, only), some in stops.items() if only for n, _ in some)
    text = [f'{total["programs"]} valid programs without a warning; `build` gives up on {given_up} ({100 * given_up / max(1, total["programs"]):.2f} %), on {alone} of them alone, as `check` decides those '
            f'({100 * alone / max(1, total["programs"]):.2f} %); batches {args.seed}..{number - 1}, generator {sf.STAMP}', str(dict(total))]
    text += [f'  {total["INTERNAL ERROR"]:6} INTERNAL ERRORS, {total["SANITIZER REPORT"]} sanitizer reports, in {total["run: ran"]} that ran']
    text += [f'  {sum(n for n, _ in stops[k]):6} at stop {k[0]}{", only in `build`" if k[1] else ""}' for k in order]
    print('\n'.join(text))
    for kind, program in odd[:10]:
        print(f'##### {kind}\n{program}')
    (out / 'ordinary.txt').write_text('\n'.join(text + [f'\n##### stop {k[0]}{", only in `build`" if k[1] else ""}\n{texts[k]}' for k in order] + [f'\n##### {k}\n{t}' for k, t in odd]) + '\n')
    return any(k != 'decline' for k, _ in odd)


def main():
    sf.no_core_dumps()
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--kova', required=True)
    p.add_argument('--out', required=True)
    p.add_argument('--count', type=int, default=20000)
    p.add_argument('--seed', type=int, default=0)
    p.add_argument('-j', '--jobs', type=int, default=3)
    args = p.parse_args()
    args.kova = str(Path(args.kova).resolve(strict=True))
    sys.exit(ordinary(args))


if __name__ == '__main__':
    main()

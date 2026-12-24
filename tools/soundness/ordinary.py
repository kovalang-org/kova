#!/usr/bin/env python3
"""Random programs that `kova check` accepts and `kova test`, `build` and `run` refuse. `check` doesn't make what the lowering reads of a
body (its facts), so it can accept a body that a build then gives up on (`cannot-check`), and no run of state_fuzz.py shows it.

    ordinary.py --kova KOVA --out DIR [--against KOVA] [--count N] [--seed N] [-j N]    N valid programs, by `check` and by `check` with facts

With KOVA_INTERNAL_FACTS_CENSUS `check` makes and verifies the facts too, and says what a build would, without one. (A `build` of the
package would compare nothing: the programs stand in test files, which it doesn't read.) Then all programs it accepts are built and run
by `test --sanitize`. A program is valid when `check` accepts it without a warning; with `--against`, when that other compiler does. A
check that ends in a panic or an error that is no report on the program (`BadFacts`) is an INTERNAL ERROR and never "given up".

Exit status 1: a program that only the facts refuse, any other find, or a run that compared fewer programs than asked for or ran none.
A check that made no facts of its programs' bodies stops the run. In DIR: ordinary.txt, with the smallest of those given up on, reduced."""
import argparse
import collections
import concurrent.futures as cf
import json
import os
import re
import shutil
import sys
import tempfile
from pathlib import Path

import state_fuzz as sf
import state_gen

IDLE = 20  # batches in a row without a program to compare: no more will come
BODIES = 2  # of each program, at least: its function and its test


class Ordinary:
    """In it `sf.check` makes the facts too, and fails if it made none of its programs."""
    def __init__(self, kova):
        self.kova, self.kit = kova, 0

    def __enter__(self):
        self.run = run = sf.subprocess.run

        def tested(command, **kw):
            if command[1:] != ['check', '.']:
                return run(command, **kw)
            package = Path(kw['cwd'])
            (package / 'facts').mkdir()
            ran = run(command, **{**kw, 'env': {**kw['env'], 'KOVA_INTERNAL_FACTS_CENSUS': str(package / 'facts')}})
            if ran.returncode == 0:  # every accepted program is in such a check: beside an error it is asked again
                self.bodies = max((json.loads(r.read_text())['counts']['checked']['validated'] for r in (package / 'facts').glob('*.json')), default=0)
                programs = sum(len(re.findall('(?m)^test "walk', f.read_text())) for f in package.glob('src/m*.test.kova'))
                if self.bodies < max(1, self.kit + BODIES * programs):
                    sys.exit(f'ordinary: compared nothing: a check of {programs} programs made the facts of {self.bodies} bodies, {self.kit} of them the kit\'s')
            return ran
        sf.subprocess.run = tested
        try:
            with tempfile.TemporaryDirectory(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')) as scratch:
                status, out, err, _ = sf.check(self.kova, Path(scratch) / 'p', [])
            if status != 0:
                sys.exit(f'ordinary: the kit itself is not accepted:\n{out}{err}')
        except BaseException:
            self.__exit__()
            raise
        self.kit = self.bodies

    def __exit__(self, *_):
        sf.subprocess.run = self.run


class Pointers:
    """In it the programs write through raw pointers too, and their files import `std::ptr`."""
    def __enter__(self):
        self.write = write = sf.write

        def imported(package, funcs, tests=None):
            files = write(package, funcs, tests)
            for m, lines in enumerate(files):
                if any('ptr::' in text for text, _, _ in lines):
                    at = next(i for i, (text, _, _) in enumerate(lines) if text not in ('import std', 'import std::mem'))
                    lines.insert(at, ('import std::ptr', None, None))
                    (package / f'src/m{m}.test.kova').write_text('\n'.join(text for text, _, _ in lines))
            return files
        sf.write, state_gen.Gen.pointers = imported, True

    def __exit__(self, *_):
        sf.write, state_gen.Gen.pointers = self.write, False


def stands_at(kova, func, package):
    """The first word of the statement a check with facts can't check: it tells causes apart. Within `Ordinary`."""
    _, out, _, _ = sf.check(kova, package, [func])
    at = re.search(r'm0\.test\.kova:(\d+):\d+: error\[cannot-check\]', out)
    line = (package / 'src/m0.test.kova').read_text().split('\n')[int(at[1]) - 1] if at else ''
    return re.sub(r'\d+$', '', (re.findall(r'\w[\w:]*', line) or ['another'])[0])


def batch(job):
    with Pointers():
        return compared(*job)


def compared(kova, number, size):
    kept, compare = [], sf.compare

    def noted(kova, package, funcs, want=None):
        got = compare(kova, package, funcs, want)
        kept.extend((f, got.verdict.get(i)) for i, f in enumerate(funcs) if not got.codes.get(i) and not got.warned.get(i))
        return got
    sf.compare = noted
    try:
        sf.batch((kova, number, size, 1, 2, 0, ()))
    finally:
        sf.compare = compare
    kept = list({sf.key_of(f): (f, v) for f, v in kept}.values())
    count, stops, odd, accepted = collections.Counter(), collections.defaultdict(list), [], []
    scratch = Path(tempfile.mkdtemp(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')))
    try:
        for at in range(0, len(kept), 60):
            some = kept[at:at + 60]
            with Ordinary(kova[0]):
                got = sf.compare((kova[0], kova[0]), scratch / 'p', [f for f, _ in some])
                for i, (f, checked) in enumerate(some):
                    now = got.verdict.get(i)
                    count['programs'] += 1
                    count['compared'] += now in ('accept', 'decline')
                    count[f'check {checked}, with facts {now}'] += 1
                    if now in ('crash', 'hang'):
                        count['INTERNAL ERROR'] += 1
                    if now == 'accept':
                        accepted.append(f.packed())
                    if now == 'decline':
                        stops[(checked != 'decline') and stands_at(kova[0], f, scratch / 'p')].append(f.packed())
                    elif now != 'accept':
                        odd.append((str(now), sf.text_of(f, 'walk0', test=False)))
    finally:
        shutil.rmtree(scratch)
    if accepted:
        _, did, finds = sf.execute((kova[0], number, accepted))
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
    """The smallest function that is still given up on, at the same kind of statement: else one cause would turn into a commoner one."""
    kova, key, tree = job
    compare = sf.compare
    with tempfile.TemporaryDirectory(prefix='state-', dir=os.environ.get('TMPDIR', '/var/tmp')) as scratch:
        def here(kova, package, funcs, want=None):
            class Verdicts(dict):
                def get(self, i, other=None):  # asked only of those it looks at
                    said = super().get(i, other)
                    return 'elsewhere' if said == 'decline' and stands_at(kova[0], funcs[i], Path(scratch) / 'p') != key else said
            got = compare(kova, package, funcs, want)
            got.verdict = Verdicts(got.verdict)
            return got
        try:
            sf.compare = here if key else compare
            with Pointers(), Ordinary(kova):
                return key, sf.reduce_decline(((kova, kova), tree))[1]
        finally:
            sf.compare = compare


def ordinary(args):
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    total, stops, odd, number, idle = collections.Counter(), collections.defaultdict(list), [], args.seed, 0
    with cf.ProcessPoolExecutor(args.jobs) as pool:
        going = collections.deque()
        while going or total['compared'] < args.count and idle < IDLE:
            while total['compared'] < args.count and idle < IDLE and len(going) < args.jobs + 1:
                going.append(pool.submit(batch, ((args.kova, args.against or args.kova), number, 60)))
                number += 1
            _, count, some, strange = going.popleft().result()
            total.update(count)
            idle = 0 if count['compared'] else idle + 1
            odd += strange
            for key, found in some.items():
                stops[key].append(found)
        order = sorted(stops, key=lambda k: -sum(n for n, _ in stops[k]))
        jobs = [(args.kova, key, min((t for _, t in stops[key]), key=lambda t: len(str(t)))) for key in order]
        texts = dict(pool.map(reduced, jobs))
    given_up = sum(n for some in stops.values() for n, _ in some)
    alone = sum(n for only, some in stops.items() if only for n, _ in some)
    share = lambda n: f'{n} ({100 * n / max(1, total["compared"]):.2f} %)'
    text = [f'ordinary: compared {total["compared"]} valid programs, {total["run: ran"]} of their tests run: with facts `check` gives up on {share(given_up)}, on {share(alone)} of them '
            f'alone, as a plain `check` accepts those; batches {args.seed}..{number - 1}, generator {sf.STAMP}', str(dict(total))]
    if short := total['compared'] < max(1, args.count) or not total['run: ran']:
        text.insert(0, f'ordinary: FAILED: compared {total["compared"]} programs of {args.count} asked for, ran {total["run: ran"]} tests')
    text += [f'  {total["INTERNAL ERROR"]:6} INTERNAL ERRORS, {total["SANITIZER REPORT"]} sanitizer reports, in {total["run: ran"]} that ran']
    print('\n'.join(text))
    for key in filter(None, order):
        print(f'##### only with facts, {sum(n for n, _ in stops[key])} at `{key}`, the smallest reduced\n{texts[key]}')
    for kind, program in odd[:10]:
        print(f'##### {kind}\n{program}')
    (out / 'ordinary.txt').write_text('\n'.join(text + [f'\n##### not checked{f", only with facts, at `{k}`" if k else ""}\n{texts[k]}' for k in order] + [f'\n##### {k}\n{t}' for k, t in odd]) + '\n')
    return bool(short or alone or odd)


def main():
    sf.no_core_dumps()
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('--kova', required=True)
    p.add_argument('--against', metavar='KOVA', help='another compiler, which says what is valid')
    p.add_argument('--out', required=True)
    p.add_argument('--count', type=int, default=20000)
    p.add_argument('--seed', type=int, default=0)
    p.add_argument('-j', '--jobs', type=int, default=3)
    args = p.parse_args()
    args.kova = str(Path(args.kova).resolve(strict=True))
    args.against = args.against and sf.another(args.kova, args.against)
    sys.exit(ordinary(args))


if __name__ == '__main__':
    main()

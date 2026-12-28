#!/usr/bin/env python3
"""Random valid functions in which language features meet, each run against a model that knows its values.

    mixed.py run --kova KOVA [--out DIR] [--seed N] [-j N] [--area A[,A]] [--count N] [--start N] [--modes 'test,test --release']
    mixed.py reduce AREA N --kova KOVA --seed N [--mode 'test --release']     run function N alone, and make it small
    mixed.py show AREA N --seed N                                                       print function N

The other tools look at one feature at a time. These write a function out of many: a view of an item that an iterator of the function's own
yields, lent to a task, stored through a call. The areas, and what each compares:

  sync        changes of nested structs, optionals, arrays, lists and a map, lent in every way, under `lock`, `hold`, `taskgroup` and `spawn`
              (mixed_statements.py); also with the thread sanitizer
  calls       the same with anonymous functions, iterators and functions of its own
  lets        every kind of `let` from every kind of source, and what is done with it (mixed_lets.py); all of it, whatever the seed
  operands    an operand kept while a later one changes the place it named (mixed_operands.py)
  drops       loop bodies that move parts of an iterator's item on some paths, beside the same body with a `let` (mixed_drops.py)

A program that `check` refuses proves nothing: it is taken out and counted. A find is one of
  CRASH          `check` ends in a panic
  NOT BUILT      `check` accepts it and a mode refuses it
  WRONG          a wrong value, a leak, a report of a sanitizer, a hang, a test that didn't run, or a build that crashes
  ONLY TOGETHER  a batch fails, and no half of it does
A find of a shape in KNOWN is counted, not reported. OUT/finds.txt has every find with its function, and how to replay it.
Exit status 1: a find that isn't known, an area where `check` accepts under half of the functions, or a mode that ran under nine
tenths of those.

Numbers hold for one version of these files. Before you blame the compiler, ask whether the model is right."""
import argparse
import collections
import concurrent.futures as cf
import os
import re
import resource
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import mixed_drops
import mixed_lets
import mixed_operands
import mixed_statements

AREAS = {area.name: area for area in (*mixed_statements.AREAS, mixed_lets.AREA, mixed_operands.AREA, mixed_drops.AREA)}
# What a night asks of each: about 25 CPU-minutes.
NIGHT = {'sync': 1800, 'calls': 5000, 'lets': 10**6, 'operands': 3000, 'drops': 100}
# The shapes of open bugs: a name -> the error code a build gives up with. The generator writes the shape seldom and tags the function with the
# name (`self.tags.add`), and that error is then no find. Both go with the bug.
KNOWN = {}
MODES = ('test', 'test --release', 'test --sanitize')
ENOUGH = 40  # finds: the compiler is broken, and more of them say nothing new
TEST_SECONDS = 30  # for one test, which `kova` stops and names
TIMEOUT = 120  # for a package, which takes a few seconds: only a compiler that hangs gets here
MARK = '// # function '
SAID = re.compile(r'^(?:\S*/)?m\.test\.kova:(\d+):\d+: (error|warning)(?:\[([\w-]+)\])?: (.*)$', re.M)
PASSED = re.compile(r'^\s*pass\s+\S+ "\w*?(\d+)(?:_\w+)?"', re.M)
FAILED = re.compile(r'^\s*(?:FAIL|fail)\w*\s+\S+ "\w*?(\d+)(?:_\w+)?"', re.M)

Find = collections.namedtuple('Find', 'kind area number said text')


class Package:
    """A package in a directory of its own, with some functions of an area."""
    def __init__(self, kova, area, seed, directory):
        self.kova, self.area, self.seed, self.dir = kova, area, seed, Path(directory)
        self.have, self.formatted = None, False
        for name, text in {'kova.toml': 'name = "mixed"\nversion = "0.1.0"\n', **area.files}.items():
            (self.dir / name).parent.mkdir(parents=True, exist_ok=True)
            (self.dir / name).write_text(text)
        (self.dir / 'src').mkdir(exist_ok=True)

    def write(self, functions):
        if self.have == functions:
            return
        self.have, self.formatted = list(functions), False
        lines = [l for f in functions for l in (f'{MARK}{f.number}', *f.lines, '')]
        (self.dir / 'src/m.test.kova').write_text(self.area.prelude(functions) + '\n' + '\n'.join(lines))

    def kova_says(self, verb):
        """(exit status or None after a hang, output)"""
        words = verb.split()
        if words == ['check']:
            self.formatted = True  # a check lays the file out, as --release wants it
        elif '--release' in words and not self.formatted:
            self.kova_says('check')
        env = {**os.environ, 'HOME': str(self.dir), 'TMPDIR': str(self.dir)}
        try:
            limit = [f'--internal-test-timeout={TEST_SECONDS}'] if words[0] == 'test' else []
            ran = subprocess.run([self.kova, *words, *limit, 'src/m.test.kova'], cwd=self.dir, env=env, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=TIMEOUT)
        except subprocess.TimeoutExpired as hang:
            return None, (hang.stdout or b'').decode(errors='replace') + f'\nno end after {TIMEOUT} s'
        out = ran.stdout.decode(errors='replace')
        if ran.returncode == 0 and limit and (lost := {f.number for f in self.have} - set(map(int, PASSED.findall(out)))):
            return 1, f'{out}\nno test ran of {len(lost)} functions'
        return ran.returncode, out

    def owners(self):
        """Line -> function, as the file is now: a check formats it."""
        out, now = [None], None
        for line in (self.dir / 'src/m.test.kova').read_text().split('\n'):
            if line.startswith(MARK):
                now = int(line[len(MARK):])
            out.append(now)
        return out

    def settle(self, functions, verb):
        """Takes out what gets an error until nothing does: ({number: (code, message)}, the rest, (status, output) of a run that failed)."""
        gone = {}
        while functions:
            self.write(functions)
            status, out = self.kova_says(verb)
            owners, hits = self.owners(), {}
            for m in SAID.finditer(out):
                if m[2] == 'warning' and '--release' not in verb:
                    continue
                number = owners[min(int(m[1]), len(owners) - 1)]
                if number is None:
                    raise SystemExit(f"mixed: an error in the kit of {self.area.name}, which the language may have outgrown: {m[0]}")
                hits.setdefault(number, (m[3] or m[2], m[4]))
            if not hits:
                return gone, functions, None if status == 0 else (status, out)
            gone |= hits
            functions = [f for f in functions if f.number not in hits]
        return gone, functions, None

    def fails(self, functions, verb):
        self.write(functions)
        return self.kova_says(verb)[0] != 0

    def alone(self, functions, verb, most=3):
        """Up to `most` of the functions that fail alone."""
        if len(functions) == 1:
            return functions
        half, out = len(functions) // 2, []
        for part in (functions[:half], functions[half:]):
            if len(out) < most and self.fails(part, verb):
                out += self.alone(part, verb, most - len(out))
        return out


def batch(kova, area, seed, start, size, modes):
    """(counts, finds) of `size` functions."""
    functions = [f for n in area.numbers(seed, start, size) if (f := area.made(seed, n))]
    count, finds = collections.Counter(asked=len(functions)), []
    if not functions:
        return count, finds
    text = {f.number: '\n'.join(f.lines) for f in functions}
    known = {f.number: {KNOWN[tag] for tag in f.tags} for f in functions}

    def find(kind, number, said):
        finds.append(Find(kind, area.name, number, said, text.get(number, '')))

    with tempfile.TemporaryDirectory(prefix='mixed-', dir=os.environ.get('TMPDIR', '/var/tmp'), ignore_cleanup_errors=True) as directory:
        package = Package(kova, area, seed, directory)
        gone, left, crash = package.settle(functions, 'check')
        if crash:
            some = package.alone(left, 'check')
            for f in some:
                package.write([f])
                find('CRASH check', f.number, str(package.kova_says('check')[1])[-1500:])
            if not some:
                find('ONLY TOGETHER check', start, crash[1][-1500:])
            return count, finds
        count.update(f'refused, {code}' for code, _ in gone.values())
        count['accepted'] = len(left)
        for mode in modes:
            refused, now, failed = package.settle(left, mode)
            for number, (code, said) in refused.items():
                # `--release` refuses what a build only warns of, and a generated function has some of that.
                if code == 'warning' or code.startswith(('never-', 'unused', 'unchanged', 'always')):
                    count[f'{mode}: {code}'] += 1
                elif code in known[number]:
                    count['known'] += 1
                else:
                    find(f'NOT BUILT {mode}', number, f'{code}: {said}')
                    left = [f for f in left if f.number != number]  # once is enough
            count[f'ran {mode}'] += len(now)
            if failed:
                # The tests that failed by name; after a crash of the build there is none, and halves tell.
                named = {int(n) for n in FAILED.findall(failed[1])}
                some = [f for f in now if f.number in named][:3] or package.alone(now, mode)
                for f in some:
                    package.write([f])
                    status, out = package.kova_says(mode)
                    find(f'WRONG {mode}', f.number, f'exit {status}: {out[-1200:]}' if status != 0 else f'only beside others: {failed[1][-1200:]}')
                if not some:
                    find(f'ONLY TOGETHER {mode}', start, failed[1][-1500:])
    return count, finds


def reason(said):
    """The line of an output that says most."""
    lines = [l.strip() for l in said.splitlines() if l.strip()]
    return next((l for l in lines if re.search(r'panic|unhandled|timed out|no end|no test ran|SUMMARY|LEAK|DROP|error', l)), lines[-1] if lines else '')[:200]


def command(args, *words):
    return shlex.join(['python3', 'tools/soundness/mixed.py', *map(str, words), '--kova', 'KOVA', '--seed', str(args.seed)])


def replay(args, find, size):
    kind, _, mode = find.kind.rpartition('test')
    mode = 'test' + mode if kind else 'check'
    if find.kind.startswith('ONLY TOGETHER'):
        return command(args, 'run', '--area', find.area, '--start', find.number, '--count', size)
    return command(args, 'reduce', find.area, find.number, '--mode', mode)


def run(args):
    began, out = time.monotonic(), Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    jobs, total, finds = [], collections.defaultdict(collections.Counter), []
    for name in args.area:
        area = AREAS[name]
        count = min(args.count or NIGHT[name], area.most or 10**6)
        modes = args.modes or (*MODES, *area.modes)
        jobs += [(name, start, min(area.size, args.start + count - start), modes) for start in range(args.start, args.start + count, area.size)]
    # A batch of each area in turn, so a run that is stopped has some of all.
    jobs.sort(key=lambda job: job[1] / (args.count or min(NIGHT[job[0]], AREAS[job[0]].most or 10**6)))
    print(f'mixed: seed {args.seed}, {", ".join(args.area)}', flush=True)
    skipped, seen = 0, collections.Counter()

    def one(job):
        name, start, size, modes = job
        return None if len(finds) >= ENOUGH else (name, *batch(args.kova, AREAS[name], args.seed, start, size, modes))

    with cf.ThreadPoolExecutor(args.jobs) as pool:
        for done in cf.as_completed([pool.submit(one, job) for job in jobs]):
            if done.result() is None:
                skipped += 1
                continue
            name, count, some = done.result()
            total[name].update(count)  # `+=` would drop a mode that ran none
            finds += some
            for f in some:  # as they come: a run that its caller stops has said them
                seen[f.kind, f.area] += 1
                if seen[f.kind, f.area] <= 3:
                    print(f'FAIL {f.kind}: {f.area} {f.number}: {replay(args, f, AREAS[f.area].size)} -- {reason(f.said)}', flush=True)
    finds.sort(key=lambda f: (f.kind, len(f.text)))
    (out / 'finds.txt').write_text('\n\n'.join(
        f'##### {f.kind}: {f.area} {f.number}, seed {args.seed}\n{replay(args, f, AREAS[f.area].size)}\n{f.text}\n--- {f.said}' for f in finds))
    short = []
    for name, count in total.items():
        print(f'  {name}: ' + ', '.join(f'{n} {what}' for what, n in sorted(count.items())))
        if count['accepted'] * 2 < count['asked'] and not skipped:
            short.append(f'FAIL {name}: `check` accepts {count["accepted"]} of {count["asked"]} functions, so the run proves little')
        # A warning stops a release build, and a night has it in 2 of 100 functions.
        short += [f'FAIL {name}: `{what[4:]}` ran {n} of the {count["accepted"]} functions that `check` accepts'
                  for what, n in sorted(count.items()) if what.startswith('ran ') and n < .9 * count['accepted'] and not skipped]
    if skipped:
        print(f'FAIL stopped after {len(finds)} finds, {skipped} of {len(jobs)} batches not run')
    print(*short, sep='\n', end='\n' if short else '')
    use = resource.getrusage(resource.RUSAGE_CHILDREN)
    accepted, known = (sum(c[what] for c in total.values()) for what in ('accepted', 'known'))
    print(f'mixed: seed {args.seed}: {accepted} functions run, {len(finds)} finds, {known} known; '
          f'{use.ru_utime + use.ru_stime:.0f} CPU-s, {time.monotonic() - began:.0f} s wall')
    return 1 if finds or short or not accepted else 0


def reduce(args):
    """Runs one function; while it is wrong in the same way, leaves out statements."""
    area = AREAS[args.name]
    directory = Path(args.out).absolute() / f'{area.name}-{args.number}'
    shutil.rmtree(directory, ignore_errors=True)
    package = Package(args.kova, area, args.seed, directory)

    def sort(status, out):
        words = ('timed out', 'unhandled', 'panic: f', 'BAD ', 'got ', 'DOUBLE DROP', 'LEAK', 'eak')
        code = SAID.search(out)
        return 'hang' if status is None else code[3] if code and code[2] == 'error' else next((w for w in words if w in out), 'other')

    def wrong(drop):
        try:
            function = area.made(args.seed, args.number, frozenset(drop))
        except (LookupError, TypeError, AttributeError, ValueError):  # the model needs a statement that is left out
            return None
        if not function:
            return None
        package.write([function])
        if args.mode != 'check' and package.kova_says('check')[0] != 0:
            return None
        status, out = package.kova_says(args.mode)
        return (function, sort(status, out), out) if status != 0 else None

    first = best = wrong(())
    if not first:
        package.write([area.made(args.seed, args.number)])
        status, out = package.kova_says('check')
        print(f'{area.name} {args.number}: ' + ('right' if status == 0 else f'refused by `check`: {reason(out)}'))
        return 0
    drop, going = set(), True
    while going:
        going = False
        for statement in range(1, area.statements + 1):
            if statement in drop or not (got := wrong(drop | {statement})) or got[1] != first[1] or got[0].lines == best[0].lines:
                continue
            drop.add(statement)
            best, going = got, True
    package.write([best[0]])
    package.kova_says('check')
    print('\n'.join(best[0].lines), '---', best[2][-1500:], f'The package is {directory}, to run with `kova {args.mode} src/m.test.kova`.', sep='\n')
    return 1


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    verbs = p.add_subparsers(dest='verb', required=True)
    for verb in ('run', 'reduce', 'show'):
        v = verbs.add_parser(verb)
        v.add_argument('--seed', type=int, default=1)
        if verb != 'run':
            v.add_argument('name', choices=AREAS)
            v.add_argument('number', type=int)
        if verb != 'show':
            v.add_argument('--kova', required=True, type=lambda k: str(Path(k).absolute()))
            v.add_argument('--out', default=Path(tempfile.gettempdir(), 'mixed'), help='default: %(default)s')
        if verb == 'reduce':
            v.add_argument('--mode', default='test')
        if verb == 'run':
            v.add_argument('--area', type=lambda t: t.split(','), default=list(AREAS))
            v.add_argument('--count', type=int, help='functions of each area')
            v.add_argument('--start', type=int, default=0)
            v.add_argument('--modes', type=lambda t: t.split(','))
            v.add_argument('-j', '--jobs', type=int, default=2)
    args = p.parse_args()
    if args.verb == 'show':
        print('\n'.join(AREAS[args.name].made(args.seed, args.number).lines))
        return 0
    if args.verb == 'run' and (unknown := set(args.area) - set(AREAS)):
        p.error(f'no area {", ".join(sorted(unknown))}')
    return {'run': run, 'reduce': reduce}[args.verb](args)


if __name__ == '__main__':
    sys.exit(main())

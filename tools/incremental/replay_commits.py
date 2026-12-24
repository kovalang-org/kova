#!/usr/bin/env python3
"""How often the edits that were really made to a program are checked by a part of it, and what that saves.

  python3 tools/incremental/replay_commits.py KOVA [--repo=DIR] [--package=PATH] [--parts=src,…] [--to=main] [--count=60]
      [--steps=1,5,20,files] [--ways=index,record] [--jobs=6] [--rows=FILE]

Takes the last commits that changed the program. For each step of so many of them at once, the program before it is
checked and leaves what a later check rests on, then the program after it is checked with that and, apart, clean. A line
per step and way says how it went; the end has the share of checks of everything by cause. Too many of one cause means
that its rule is too coarse. A step whose program has an error before it is left out, as no index is stored then.
`--rows` keeps a line per check in a file, with tabs between its columns.

In steps of `files` a commit's files change one after the other in the order of its diff, with a check after each, all
from one store, as when somebody works on the program. Many of those programs have errors, which are counted apart. An
automatic edit that a check makes isn't kept: the next one gets the commit's own text.

This measures, and compares messages and exit status too. Its instructions are user and kernel's on a Mac, the user's
alone on Linux: compare them only within a run.
"""
import argparse
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from dataclasses import astuple, dataclass, fields
import os
from pathlib import Path
import re
import shutil
from statistics import median
import subprocess
import sys
import tarfile
import tempfile

import reuse

ROOT = reuse.ROOT


def git(repo, *args):
    return subprocess.run(['git', *args], cwd=repo, check=True, capture_output=True, text=True).stdout


def counted(command, cwd, env):
    """What a command says, and its instructions."""
    with tempfile.TemporaryDirectory() as folder:
        if sys.platform == 'darwin':
            ran = subprocess.run(['/usr/bin/time', '-l', *command], cwd=cwd, env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
            found = re.search(r'^\s*(\d+)\s+instructions retired$', ran.stderr, re.M)
            err = re.sub(r'^\s+[\d.]+ real .*\Z', '', ran.stderr, flags=re.M | re.S)
        else:
            counts = Path(folder) / 'counts'
            ran = subprocess.run(['perf', 'stat', '-x;', '-o', str(counts), '-e', 'instructions:u', '--', *command], cwd=cwd, env=env,
                                 stdin=subprocess.DEVNULL, capture_output=True, text=True)
            found, err = re.search(r'^(\d+);', counts.read_text(), re.M), ran.stderr
    if not found:
        raise SystemExit(f'replay: no instructions were counted\n{ran.stderr}')
    return ran.returncode, ran.stdout + reuse.REPORT.sub('', err), ''.join(reuse.REPORT.findall(err)), int(found[1])


class Program:
    def __init__(self, repo, parts, package, kova, work):
        self.repo, self.parts, self.package, self.kova, self.work = repo, parts, package, kova, work

    def at(self, commit, then=None, files=()):
        """Its files at a commit, in a directory of their own, but `files` as they are at `then`."""
        root = self.work / 'program'
        shutil.rmtree(root, ignore_errors=True)
        root.mkdir()
        there = [part for part in self.parts if git(self.repo, 'ls-tree', '--name-only', commit, part)]
        packed = self.work / 'packed'
        with packed.open('wb') as out:
            subprocess.run(['git', 'archive', commit, *there], cwd=self.repo, check=True, stdout=out)
        with tarfile.open(packed) as archive:
            archive.extractall(root, filter='data')
        for name in files:
            text = subprocess.run(['git', 'show', f'{then}:{name}'], cwd=self.repo, capture_output=True)
            if text.returncode == 0:
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_bytes(text.stdout)
            else:
                (root / name).unlink()

    def check(self, way, *state):
        """The program at `state` by what `way` stored, or clean for None."""
        store = self.work / way if way else None
        if store:
            store.mkdir(exist_ok=True)
        self.at(*state)
        with tempfile.TemporaryDirectory(dir=self.work) as cache:
            env = {k: v for k, v in os.environ.items() if not k.startswith('KOVA_INTERNAL_')} | {'XDG_CACHE_HOME': cache}
            env |= reuse.switches(store, way or 'index')
            if store:
                env['KOVA_INTERNAL_REUSE_MIN'] = '1'  # 0 would check a slice however much was edited
            return counted([str(self.kova), 'check', self.package], self.work / 'program', env)

    def changed(self, before, after):
        return git(self.repo, 'diff', '--name-only', '--no-renames', before, after, '--', *self.parts).splitlines()


@dataclass
class Check:
    size: str
    way: str
    share: float  # of a clean check's instructions
    why: str
    errors: bool
    wrong: bool
    step: str
    file: str  # the last one changed, in steps of files
    clean: int  # instructions
    ran: int
    bodies: int
    kept: int
    read: str  # what the check says of files and declarations


def cause(report, way):
    """`slice`, or why that wasn't enough. Of a message only its code, as the places differ."""
    full = reuse.FULL.search(report)
    if full:
        return 'full: ' + re.match(r'said [\w-]+|.*', full[1])[0]
    return 'slice' if reuse.SLICE.search(report) else 'by the record' if way == 'record' else 'nothing said'


def replay(program, ways, size, before, after):
    """The lines and checks of one step."""
    name, lines, done = f'replay: {size}: {before[:9]}..{after[:9]}', [], []
    for way in ways:
        code, said, _, _ = program.check(way, before)
        if code != 0 or not any(p.is_file() for p in (program.work / way).rglob('*')):
            why = next((line for line in said.splitlines() if 'error' in line), f'nothing was left for {way}')
            return [f'{name}: left out: {why[:120]}'], []
    if size == 'files':
        files = program.changed(before, after)
        states = [(files[k], (before, after, files[:k + 1])) for k in range(len(files))]
    else:
        states = [('', (after,))]
    for label, state in states:
        clean = program.check(None, *state)
        for way in ways:
            ran = program.check(way, *state)
            count = reuse.counted(ran[2])
            found = Check(size, way, ran[3] / clean[3], cause(ran[2], way), clean[0] != 0, clean[:2] != ran[:2],
                          f'{before[:9]}..{after[:9]}', label, clean[3], ran[3], count['checked'], count['kept'],
                          '; '.join(re.findall(r'^reuse: slice: (\d+ of \d+ files.*)$', ran[2], re.M)))
            done.append(found)
            for line in re.findall(r'^reuse: (?:wants|round) .*$', ran[2], re.M)[:40]:
                lines.append(f'{name}: {line}')
            lines.append(f'{name}: {label + ": " if label else ""}{way}: {"WRONG: " if found.wrong else ""}{found.why}; '
                         f'{count["checked"]} bodies checked, {found.share:.1%} of a clean check\'s instructions'
                         + ('; has errors' if found.errors else ''))
    return lines, done


def summary(title, checks):
    shares = sorted(c.share for c in checks)
    print(f'replay: {title}: {len(checks)} checks; instructions against a clean check: median {median(shares):.1%}, '
          f'nine of ten below {shares[(len(shares) * 9 + 9) // 10 - 1]:.1%}, '
          f'mean {sum(shares) / len(shares):.1%}, highest {max(shares):.1%}; {sum(s > 1 for s in shares)} above a clean one')
    paths = [(path, [c.share for c in checks if c.why.split(':')[0] == path]) for path in ('slice', 'full')]
    print('replay:   ' + '; '.join(f'{path} {len(s)}, median {median(s):.1%}, highest {max(s):.1%}' for path, s in paths if s))
    for why, n in Counter(c.why for c in checks).most_common():
        print(f'replay:   {n / len(checks):4.0%} {n:3} {why}')


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('kova', type=Path)
    parser.add_argument('--repo', type=Path, default=ROOT)
    parser.add_argument('--package', default='.', help='what to check, from the repository')
    parser.add_argument('--parts', help='what of the repository the program is; default: the compiler\'s parts, or all of another repository')
    parser.add_argument('--changed', default='src', help='only commits that change this')
    parser.add_argument('--count', type=int, default=60)
    parser.add_argument('--to', default='HEAD', help='the last commit to take')
    parser.add_argument('--steps', default='1,5,20')
    parser.add_argument('--ways', default='index', help='what a check rests on: index, record')
    parser.add_argument('--jobs', type=int, default=6)
    parser.add_argument('--rows', type=Path)
    args = parser.parse_args(argv)
    repo = args.repo.resolve()
    if args.parts:
        parts = args.parts.split(',')
    elif repo == ROOT:
        import compiler_package
        parts = list(compiler_package.PARTS)
    else:
        parts = ['.']
    commits = git(repo, 'log', '--first-parent', '--reverse', '--format=%H', f'-{args.count}', args.to, '--', args.changed).split()
    commits.insert(0, git(repo, 'rev-parse', commits[0] + '^').strip())
    ways = args.ways.split(',')
    steps = []
    for size in args.steps.split(','):
        by = 1 if size == 'files' else int(size)
        steps += [(size, commits[i], commits[min(i + by, len(commits) - 1)]) for i in range(0, len(commits) - 1, by)]
    with tempfile.TemporaryDirectory(prefix='kova-replay.', dir='/var/tmp') as work, ThreadPoolExecutor(args.jobs) as pool:
        def one(at):
            own = Path(work) / str(at)
            own.mkdir()
            lines, done = replay(Program(repo, parts, args.package, args.kova.resolve(), own), ways, *steps[at])
            shutil.rmtree(own)
            print('\n'.join(lines), flush=True)
            return done
        checks = [check for done in pool.map(one, range(len(steps))) for check in done]
    if args.rows:
        names = [f.name for f in fields(Check)]
        args.rows.write_text(''.join('\t'.join(map(str, row)) + '\n' for row in [names, *(astuple(c) for c in checks)]))
    for size in args.steps.split(','):
        for way in ways:
            for errors in (False, True):
                these = [c for c in checks if (c.size, c.way, c.errors) == (size, way, errors)]
                if these:
                    summary(f'steps of {size}, by the {way}, {"with" if errors else "without"} errors', these)
    wrong = sum(c.wrong for c in checks)
    print(f'replay: {wrong} wrong' if wrong else 'replay: every check was right' if checks else 'replay: nothing was checked')
    return int(wrong != 0 or not checks)


if __name__ == '__main__':
    sys.exit(main())

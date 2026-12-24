#!/usr/bin/env python3
"""Compare ordinary commands that reuse a warm cache with the same commands without one.

It sees only what a user sees (exit code, both streams, sources and executables), never a key or an internal
report, so it holds for any cache. `--break NAME --src DIR` removes a key from a scratch copy of the
compiler's sources; a compiler built from that copy must fail here (`--expect-stale`).
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import sys
import tempfile

import holes
import mutate

ROOT = Path(__file__).resolve().parents[2]
MAIN, OPS = 'pkg/src/main.kova', 'pkg/src/ops.kova'

CONTROLS = '''controls (--break):
  receipt     the receipt of a whole build leaves out the text of its sources: an edit keeps the old executable
'''

# What each control removes, and what replaces it. A control whose text has moved is an error, never a pass.
BREAKS = {
    'receipt': [('src/program_receipt.kova', '        hash->add(src.text)\n', '        hash->add("")\n'),
                ('src/program_receipt.kova', 'hash->add(try local.files[index].load(chosen.dir, io))', 'hash->add("")')],
}


def write(root, files):
    for path, text in files.items():
        dest = root / path
        dest.parent.mkdir(exist_ok=True, parents=True)
        if text is None:
            dest.unlink()
        else:
            dest.write_text(text)


def program(main, ops):
    return {'pkg/kova.toml': holes.TOML.format('shop'), MAIN: main, OPS: ops}


def operators():
    """An operator's body changes under callers that reach it through another operator, a generic or std."""
    order = '''import std

struct Rank implements std::Order {
    n: u8,
}

fn (a: Rank) < (b: Rank) bool {
    return a.n < b.n
}
'''
    outer = order + '''
struct Outer implements std::Order {
    r: Rank,
}

fn (a: Outer) < (b: Outer) bool {
    return a.r < b.r
}
'''
    equal = '''import std

struct Rank implements std::Equality {
    n: u8,
}

fn (a: Rank) == (b: Rank) bool {
    return a.n == b.n
}
'''
    plus = '''struct Rank {
    n: u8,
}

fn (a: Rank) + (b: Rank) Rank {
    return Rank{ n: a.n + b.n }
}
'''
    more, tens = ('a.n < b.n', 'a.n > b.n'), ('a.n == b.n', 'a.n % 10 == b.n % 10')
    for name, main, ops, edit in (
            ('operator-nested', '''fn main() u8 {
    let a = Outer{ r: Rank{ n: 1 } }
    let b = Outer{ r: Rank{ n: 3 } }
    if a < b {
        return 1
    }
    return 2
}
''', outer, more),
            ('operator-nested-generic', '''import std

fn later<T: std::Order>(a: T, b: T) bool {
    return a >= b
}

fn main() u8 {
    if later(Outer{ r: Rank{ n: 1 } }, Outer{ r: Rank{ n: 3 } }) {
        return 1
    }
    return 2
}
''', outer, more),
            ('operator-sort', '''fn main() u8 {
    var xs: List<Rank> = List<Rank>.new()
    xs->push(Rank{ n: 5 })
    xs->push(Rank{ n: 3 })
    xs->push(Rank{ n: 9 })
    xs->sort()
    return xs[0].n
}
''', order, more),
            ('operator-contains', '''fn main() u8 {
    let xs: [2]Rank = [Rank{ n: 5 }, Rank{ n: 15 }]
    if xs.contains(Rank{ n: 25 }) {
        return 1
    }
    return 2
}
''', equal, tens),
            ('operator-plus', '''fn (a: Rank).total(b: Rank) Rank {
    return a + b
}

fn main() u8 {
    return Rank{ n: 2 }.total(Rank{ n: 7 }).n
}
''', plus, ('a.n + b.n', 'a.n * b.n'))):
        assert edit[0] in ops
        yield name, program(main, ops), program(main, ops.replace(*edit))


def version():
    """Only the manifest changes, whose version the program has in its code."""
    ops = 'import shop::kova_toml\n\nfn is_first() bool {\n    return kova_toml::VERSION == "0.1.0"\n}\n'
    before = program('fn main() u8 {\n    if is_first() {\n        return 1\n    }\n    return 2\n}\n', ops)
    yield 'package-version', before, before | {'pkg/kova.toml': before['pkg/kova.toml'].replace('0.1.0', '0.2.0')}


def digest(root):
    return {str(p.relative_to(root)): p.read_bytes() for p in sorted(root.rglob('*')) if p.is_file()}


class Session:
    """One checkout path and one cache: a second copy without a cache answers for each state."""

    def __init__(self, kova, folder):
        self.kova, self.folder = kova, folder
        (folder / 'cache').mkdir()

    def run(self, base, edits, command, cached):
        root, empty = self.folder / 'src', self.folder / 'empty'
        for path in (root, empty):
            shutil.rmtree(path, ignore_errors=True)
            path.mkdir()
        if base:
            shutil.copytree(base, root, dirs_exist_ok=True)
        write(root, edits)
        # An unchanged program is reused where it stands, so the warm side finds what its last build left.
        kept, products = self.folder / 'kept', root / 'pkg/kova-out'
        if cached and kept.exists():
            kept.rename(products)
        # KOVA_CACHE=0 leaves the record of passed tests on: give the reference an empty cache as well.
        env = dict(os.environ, KOVA_CACHE=str(int(cached)), XDG_CACHE_HOME=str(self.folder / 'cache' if cached else empty))
        p = subprocess.run([self.kova, command, '.'], cwd=root / 'pkg', env=env, capture_output=True, timeout=300)
        out = re.sub(rb', \d+ cached', b'', p.stdout.replace(b'cached  ', b'pass  '))
        if cached and products.exists() and (command != 'build' or p.returncode):
            products.rename(kept)  # it is an earlier build's, as a failed build leaves it: no result of this step
        result = {'exit': p.returncode, 'stdout': out, 'stderr': p.stderr, **digest(root)}
        if cached and products.exists():
            products.rename(kept)
        return result

    def differs(self, base, edits, command):
        warm, cold = (self.run(base, edits, command, cached) for cached in (True, False))
        return sorted(k for k in warm.keys() | cold.keys() if warm.get(k) != cold.get(k))


def pairs(kova):
    """Each fixed tree pair, there and back from either side, by every command it names and by `check`."""
    jobs = [(name, before, after, dict.fromkeys([*forms, 'check'])) for name, (before, after, forms) in holes.holes().items()]
    jobs += [(name, before, after, ('build', 'check')) for name, before, after in (*operators(), *version())]
    for name, *trees, commands in jobs:
        for command in commands:
            for direction in ((*trees, trees[0]), (*trees[::-1], trees[1])):
                with tempfile.TemporaryDirectory() as tmp:
                    session = Session(kova, Path(tmp))
                    for step, tree in enumerate(direction):
                        yield f'{name}/{command} step {step}', session.differs(None, tree, command)


def body_edits(base, rng, n):
    """Change one number or operator inside a function's body: declarations are mutate.py's."""
    swaps = {' < ': ' > ', ' + ': ' - ', ' == ': ' != ', ' && ': ' || '}
    spots = []
    for path in sorted((base / 'pkg/src').rglob('*.kova')):
        text = path.read_text()
        for m in re.finditer(r'(?<=[ (])\d+(?=[ ),\n])| (?:<|\+|==|&&) ', text):
            if text.rfind('\n    ', 0, m.start()) == text.rfind('\n', 0, m.start()):
                spots.append((path, text, m))
    for path, text, m in rng.sample(spots, min(n, len(spots))):
        new = swaps.get(m[0]) or str(int(m[0]) + 1)
        line = text.count('\n', 0, m.start()) + 1
        rel = str(path.relative_to(base))
        yield 'body', f'{rel}:{line} {m[0].strip()} -> {new.strip()}', {rel: text[:m.start()] + new + text[m.end():]}


def session(kova, package, seed, n):
    """One cache through a run of edits, each made to the original tree, as branches of one checkout are."""
    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp) / 'base'
        shutil.copytree(package, base / 'pkg', ignore=shutil.ignore_patterns('.git', 'kova-out', 'target', 'zig-out'))
        rng = random.Random(seed)
        edits = [*body_edits(base, rng, n - n // 2), *mutate.pick(mutate.Tree(base, 'pkg', tests=False), rng, n // 2)]
        rng.shuffle(edits)
        work = Path(tmp) / 'work'
        work.mkdir()
        one = Session(kova, work)
        yield f'{package.name} original', one.differs(base, {}, 'build')
        for i, (kind, what, files) in enumerate(edits):
            yield f'{package.name} {kind} {what}', one.differs(base, files, ('build', 'check')[i % 4 == 3])


def main():
    parser = argparse.ArgumentParser(description=__doc__, epilog=CONTROLS,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--kova', type=Path)
    parser.add_argument('--pkg', type=Path, action='append', help='packages to edit (default: bench/lox/kova)')
    parser.add_argument('--n', type=int, default=60, help='edits per package')
    parser.add_argument('--seed', type=int, default=1)
    parser.add_argument('--workers', type=int, default=3)
    parser.add_argument('--expect-stale', action='store_true', help='pass only if a stale result is found')
    parser.add_argument('--break', dest='broken', choices=BREAKS, help='edit --src for a control compiler, then stop')
    parser.add_argument('--src', type=Path)
    args = parser.parse_args()
    if args.broken:
        if not args.src or args.src.resolve() == ROOT:
            parser.error('--break needs --src, a scratch copy of the repository')
        for rel, old, new in BREAKS[args.broken]:
            path = args.src / rel
            text = path.read_text()
            if text.count(old) != 1:
                raise RuntimeError(f'{args.broken}: update this control, {rel} has changed')
            path.write_text(text.replace(old, new))
        return 0
    if not args.kova:
        parser.error('--kova is required')
    kova = args.kova.resolve()
    packages = args.pkg or [ROOT / 'bench/lox/kova']
    work = [lambda: list(pairs(kova))] + [lambda p=p, k=k: list(session(kova, p.resolve(), args.seed + k, args.n // 2))
                                          for p in packages for k in range(2)]
    steps = stale = 0
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        for results in pool.map(lambda job: job(), work):
            for name, wrong in results:
                steps += 1
                if wrong:
                    stale += 1
                    print(f'{name}: {", ".join(wrong)}', flush=True)
    print(f'cached builds: {steps} steps, {stale} stale')
    return int(not steps or bool(stale) != args.expect_stale)


if __name__ == '__main__':
    sys.exit(main())

"""Rename two used declarations per kind in each tree using only name rows.

Run from the repository root with a compiler path and optional seed. This tests
identity, not whether a rename preserves a public API or a wire format. A
seed can also find a prohibited edit (a collision, a fixed name like io).
"""
from collections import Counter, defaultdict
import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import compiler_package


def rows(path):
    with path.open('rb') as f:
        for line in f:
            head = line.partition(b' : ')[0].split()
            if len(head) > 2:
                file, span = head[0].rsplit(b':', 1)
                start, end = map(int, span.split(b'-'))
                yield head[-1], head[1], head[2], file.decode(), start, end


def probe(compiler, root, std, rng):
    def check(dump=None):
        args = [f'--std={root}'] if std else []
        env = os.environ | {'KOVA_INTERNAL_TIDY': '0'}
        if dump:
            env['KOVA_INTERNAL_NAMES'] = str(dump)
        subprocess.run([compiler, 'check', '--no-cache', *args, root], env=env, check=True)

    before, after = root.parent / 'before', root.parent / 'after'
    check(before)
    base = root.parent if std else root
    uses = Counter()
    candidates = defaultdict(list)
    for d, role, kind, file, start, end in rows(before):
        if role == b'uses':
            uses[d] += 1
            continue
        # Only explicit aliases can change without rewriting the import path.
        if kind == b'module' and (base / file).read_bytes()[start - 4:start] != b' as ':
            continue
        candidates[kind].append(d)
    changes = {d: None for group in candidates.values() for d in rng.sample([d for d in group if uses[d]], 2)}
    assert len(changes) == (14 if std else 16), candidates.keys()
    edits = defaultdict(list)
    for d, role, kind, file, start, end in rows(before):
        if d in changes:
            edits[base / file].append((start, end, d, kind))
    # Equal widths keep every source range comparable, even in other files.
    for file, sites in edits.items():
        text = bytearray(file.read_bytes())
        for start, end, d, kind in sites:
            old = bytes(text[start:end])
            if not changes[d]:
                new = bytes(rng.choice(b'jqxz') for _ in old)
                if old.isupper():
                    new = new.upper()
                elif old[:1].isupper():
                    new = new.capitalize()
                assert old != new
                print(d, kind, old, new, uses[d])
                changes[d] = old, new
            original, new = changes[d]
            assert old == original, (d, old, original)
            text[start:end] = new
        file.write_bytes(text)
    check()
    check(after)
    with before.open('rb') as left, after.open('rb') as right:
        for a, b in zip(left, right, strict=True):
            if a != b:
                words = rb'(\b[A-Za-z_]\w*\b)'
                for x, y in zip(re.split(words, a), re.split(words, b), strict=True):
                    assert x == y or (x, y) in changes.values(), (a, b)
    print(root.name, len(changes), 'renames, all rows agree')


if __name__ == '__main__':
    rng = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 7294)
    with TemporaryDirectory() as tmp:
        base = Path(tmp).resolve()
        compiler_package.copy(Path.cwd(), base / 'compiler')
        shutil.copytree('lib/std', base / 'std')
        for tree in ('compiler', 'std'):
            probe(Path(sys.argv[1]).resolve(), base / tree, tree == 'std', rng)

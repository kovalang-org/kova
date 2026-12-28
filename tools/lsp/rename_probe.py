"""Rename two used declarations per kind in each tree using only name rows.

Run from the repository root with a compiler path and optional seed. This tests
identity, not whether a rename preserves a public API or a wire format. A
seed can also find a prohibited edit (a collision, a fixed name like io).
With --worker, try one name per kind through the server's worker, compare its
edits with the direct rows and check the accepted edits together.
"""
from collections import Counter, defaultdict
import json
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


def point(data, offset):
    line = data.count(b'\n', 0, offset)
    head = data[data.rfind(b'\n', 0, offset) + 1:offset]
    return [line, len(head.decode().encode('utf-16-le')) // 2]


def worker_changes(compiler, root, std, edits, changes):
    from names_test import places

    base = root.parent if std else root
    destination = places(compiler).parents[2] if std else root
    expected = defaultdict(set)
    jobs = {}
    for file, sites in edits.items():
        data = file.read_bytes()
        path = str(destination / file.relative_to(base))
        for start, end, d, kind in sites:
            if data[start:end] == b'Self':
                continue
            place = point(data, start) + point(data, end)
            expected[d].add((path, tuple(place)))
            if d not in jobs:
                jobs[d] = dict(job='rename', target=str(destination.parent if std else root),
                               query=changes[d][1].decode(), at=dict(path=path, range=place[:2]),
                               open=[dict(path=path, text=data.decode())])
    for d, job in jobs.items():
        out = subprocess.check_output([compiler, '--internal-lsp-worker'], input=json.dumps(job).encode())
        result = json.loads(out)
        print(root.name, d.decode(), len(result['hits']), result['reason'], flush=True)
        assert not result['changed']
        if not result['complete']:
            assert not result['hits'] and result['reason']
            del changes[d]
            continue
        assert not std
        actual = {(h['path'], tuple(h['range'])) for h in result['hits'] if h['name'] == job['query']}
        assert len(actual) == len(result['hits']) and actual == expected[d], list(actual ^ expected[d])[:5]
    assert std or changes, root


def probe(compiler, root, std, rng, worker):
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
    changes = {}
    for group in candidates.values():
        used = [d for d in group if uses[d]]
        if used:
            for d in rng.sample(used, 1 if worker else 2):
                changes[d] = None
    if root.name in ('std', 'compiler'):
        assert len(changes) == (7 if std else 8) * (1 if worker else 2), candidates.keys()
    edits = defaultdict(list)
    for d, role, kind, file, start, end in rows(before):
        if d in changes:
            edits[base / file].append((start, end, d, kind))
    # Equal widths keep every source range comparable, even in other files.
    for file, sites in edits.items():
        text = bytearray(file.read_bytes())
        for start, end, d, kind in sites:
            old = bytes(text[start:end])
            if old == b'Self':
                continue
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
    if worker:
        worker_changes(compiler, root, std, edits, changes)
    for file, sites in edits.items():
        text = bytearray(file.read_bytes())
        for start, end, d, kind in sites:
            if d in changes and text[start:end] != b'Self':
                text[start:end] = changes[d][1]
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
    worker = '--worker' in sys.argv
    if worker:
        sys.argv.remove('--worker')
    rng = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 7294)
    with TemporaryDirectory() as tmp:
        base = Path(tmp).resolve()
        compiler_package.copy(Path.cwd(), base / 'compiler')
        shutil.copytree('lib/std', base / 'std')
        trees = ['compiler', 'std']
        if worker:
            for case in ('wordfreq', 'calc', 'kvserver'):
                shutil.copytree(Path('tests/cases/programs') / case, base / case)
                trees.append(case)
        for tree in trees:
            probe(Path(sys.argv[1]).resolve(), base / tree, tree == 'std', rng, worker)

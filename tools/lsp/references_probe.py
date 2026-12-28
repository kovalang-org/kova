"""Compare reference queries against whole, unindexed checks with every name enabled."""
from collections import defaultdict
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

from names_test import places
from rename_probe import compiler_package, rows


def point(data, offset):
    line = data.count(b'\n', 0, offset)
    head = data[data.rfind(b'\n', 0, offset) + 1:offset]
    return [line, len(head.decode().encode('utf-16-le')) // 2]


def compare(exe, root, cache, rng):
    std = root.name == 'std'
    dump = root.parent / 'rows'
    args = [f'--std={root}'] if std else []
    subprocess.run([exe, 'check', '--no-cache', *args, root], check=True,
                   env=dict(os.environ, KOVA_INTERNAL_TIDY='0', KOVA_INTERNAL_NAMES=str(dump)))
    declarations = defaultdict(list)
    used = set()
    for d, role, kind, file, start, end in rows(dump):
        if role == b'declares':
            declarations[kind].append(d)
        elif role == b'uses':
            used.add(d)
    picks = {rng.choice([d for d in group if d in used]): kind for kind, group in declarations.items()
             if any(d in used for d in group)}
    assert len(picks) >= (7 if std else 8), picks
    expected = defaultdict(set)
    inputs = {}
    base = root.parent if std else root
    destination = cache if std else root
    for d, role, kind, file, start, end in rows(dump):
        if d not in picks:
            continue
        text = (base / file).read_bytes()
        path = str(destination / file)
        place = point(text, start) + point(text, end)
        expected[d].add((path, tuple(place), role == b'declares'))
        if role == b'declares':
            inputs[d] = dict(job='references', target=str(cache.parent if std else root),
                             open=[dict(path=path, text=text.decode())], at=dict(path=path, range=place[:2]))
    for d, kind in picks.items():
        data = subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(inputs[d]).encode())
        result = json.loads(data)
        got = {(h['path'], tuple(h['range']), h['declaration']) for h in result['hits']}
        print(root.name, kind.decode(), d.decode(), len(got), result['reason'], flush=True)
        assert len(got) == len(result['hits']) and got == expected[d], list(got ^ expected[d])[:10]
        assert result['complete'], result['reason']


def main():
    exe = Path(sys.argv[1]).resolve()
    rng = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 7294)
    with TemporaryDirectory() as work:
        base = Path(work).resolve()
        cache = places(exe).parents[2]
        root = base / 'compiler'
        compiler_package.copy(Path.cwd(), root)
        shutil.copytree('lib/std', base / 'std')
        compare(exe, base / 'std', cache, rng)
        compare(exe, root, cache, rng)
        # Change offsets, paths and membership without changing what compiles.
        files = rng.sample(sorted((root / 'src').rglob('*.kova')), 12)
        for f in files:
            f.write_bytes(b'// shifted\n' * rng.randrange(1, 10) + f.read_bytes())
        files[0].rename(files[0].with_name('moved_' + files[0].name))
        added = root / 'src/added.kova'
        added.write_text('fn reference_probe_added() {}\n')
        compare(exe, root, cache, rng)
        added.unlink()
        compare(exe, root, cache, rng)


if __name__ == '__main__':
    main()

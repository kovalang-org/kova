"""Checks a small program again and again, and looks at what lies in the directory that KOVA_INTERNAL_REUSE_DIR names."""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

MAIN = """import std
import std::testing

struct Pair<T> {
    a: T,
    b: T,
}

fn (p: Pair<T>).other(first: bool) T in p {
    if first {
        return p.b
    }
    return p.a
}

fn twice(x: i64) i64 {
    return x * 2
}

test "a pair" {
    let p = Pair<i64>{ a: twice(1), b: 3 }
    testing::expect(p.other(true) == 3)
}
"""


def package(at, text=MAIN):
    (at / 'src').mkdir(parents=True, exist_ok=True)
    (at / 'kova.toml').write_text('name = "pairs"\nversion = "0.1.0"\n')
    (at / 'src/pairs.test.kova').write_text(text)
    return at


def main(kova, top):
    store = top / 'store'

    def check(at, *args, **env):
        """Its exit code and output, and what the report says of an earlier check."""
        env = os.environ | {'KOVA_INTERNAL_REUSE_DIR': str(store), 'KOVA_INTERNAL_REUSE_MIN': '0',
                            'KOVA_INTERNAL_REUSE_REPORT': '1', 'XDG_CACHE_HOME': str(top / 'cache')} | env
        env = {name: value for name, value in env.items() if value is not None}
        ran = subprocess.run([kova, 'check', *args, at], env=env, capture_output=True, text=True, timeout=300)
        stale = re.findall(r'^reuse: (\d+) of (\d+) stale$', ran.stderr, re.M)
        said = re.sub(r'^reuse: .*\n', '', ran.stderr, flags=re.M)
        return (ran.returncode, ran.stdout, said), [tuple(map(int, pair)) for pair in stale]

    def files():
        return {path.name: path.read_bytes() for path in store.iterdir()} if store.is_dir() else {}

    one = package(top / 'one')
    clean, _ = check(one, KOVA_INTERNAL_REUSE='off')
    assert clean[0] == 0, clean
    for args, env in ((), {'KOVA_INTERNAL_REUSE_DIR': None}), ((), {'KOVA_INTERNAL_REUSE_MIN': None}), (('--release',), {}):
        assert check(one, *args, **env)[1] == [] and not files(), (args, env)
    check(one / 'src/pairs.test.kova')
    assert not files(), 'a check of a part of the program left a file'

    # The first check fills, the second uses, and neither says anything else than a clean one.
    assert check(one) == (clean, [])
    kept = files()
    assert len(kept) == 1, kept.keys()
    result, [(stale, units)] = check(one)
    assert result == clean and stale == 0 and units >= 4, (result, stale, units)
    # An edit finds what it changes, and writes nothing.
    package(one, MAIN.replace('x * 2', 'x + x'))
    _, [(stale, units)] = check(one)
    assert 0 < stale < units and files() == kept, (stale, units)
    package(one)

    # Damaged: gone after the check that sees it, and the same again after the next.
    name, whole = next(iter(kept.items()))
    for at in (0, 60, len(whole) // 2, len(whole) - 1):
        (store / name).write_bytes(whole[:at] + bytes([whole[at] ^ 1]) + whole[at + 1:])
        assert check(one) == (clean, []), at
        if files() != kept:
            assert not files() and check(one) == (clean, []) and files() == kept, at
    (store / name).write_bytes(whole[:len(whole) // 2])
    assert check(one) == (clean, []) and files() == kept

    # A program with an error leaves nothing, not even for the next to wait for.
    shutil.rmtree(store)
    package(one, MAIN.replace('x * 2', 'y'))
    assert check(one)[0][0] == 1 and not files()
    package(one)

    # The worktrees of a repository share a file, a clone has its own, and both say the same.
    main_tree, tree, clone = (package(top / name) for name in ('main', 'tree', 'clone'))
    (clone / '.git').mkdir()
    own = main_tree / '.git/worktrees/tree'
    own.mkdir(parents=True)
    (own / 'commondir').write_text('../..\n')
    (tree / '.git').write_text(f'gitdir: {own}\n')
    assert check(main_tree)[1] == []
    assert check(tree)[1] == [(0, units)] and len(files()) == 1
    assert check(clone)[1] == [] and len(files()) == 2
    # Behind the format's name and the key.
    assert len({data[40:-12] for data in files().values()}) == 1, 'two directories, two records'

    # Nowhere to keep it.
    shutil.rmtree(store)
    store.write_text('')
    assert check(one) == (clean, [])


with tempfile.TemporaryDirectory() as made:
    main(sys.argv[1], Path(made).resolve())

"""Checks a small program again and again, and looks at what lies in the directory that KOVA_INTERNAL_REUSE_DIR names."""
import fcntl
import os
from pathlib import Path
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time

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


def crc32c(data):
    crc = 0xffffffff
    for byte in data:
        crc ^= byte
        for _ in range(8):
            crc = crc >> 1 ^ (0x82f63b78 if crc & 1 else 0)
    return crc ^ 0xffffffff


def item_of(whole, item):
    """Where an item of the file `whole` is, and its row in the index, which has for each its end and its checksum, four
    bytes each. The record is the first item, and the shape of each source follows."""
    row = int.from_bytes(whole[-12:-8], 'little') + 8 * item
    return int.from_bytes(whole[row - 8:row - 4], 'little') if item else 40, int.from_bytes(whole[row:row + 4], 'little'), row


def with_item(whole, item, put):
    """The file `whole` with another item of the same length, and right checksums."""
    start, end, row = item_of(whole, item)
    assert len(put) == end - start
    changed = whole[:start] + put + whole[end:row + 4] + crc32c(put).to_bytes(4, 'little') + whole[row + 8:-4]
    index = int.from_bytes(whole[-12:-8], 'little')
    return changed + crc32c(changed[:40] + changed[index:]).to_bytes(4, 'little')


def questions_at(record):
    """Where the questions begin, and how many there are: after the digest of the declarations, one for each file, and a
    number for each body. All counts are below 128 here, so each is a byte."""
    at = 16
    at += 1 + 16 * record[at]
    at += 1 + record[at]
    assert record[at] < 128
    return at + 1, record[at]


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
    assert not (top / 'cache/kova/reuse').exists(), 'a check that no directory is named for left a file'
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
    # Much of an old file is stale: the next check writes another, but not after an error.
    old = time.time() - 7200
    much = MAIN.replace('x * 2', 'x + x').replace('p.b\n', 'p.a\n').replace('== 3', '== 2')
    for text, there in ((MAIN, True), (much.replace('x + x', 'y'), True), (much, False)):
        os.utime(store / next(iter(kept)), (old, old))
        package(one, text)
        check(one)
        assert bool(files()) == there, text
    assert check(one)[1] == [] and files() != kept
    shutil.rmtree(store)
    package(one)
    assert check(one)[1] == [] and files() == kept

    # Damaged: gone after the check that sees it, and the same again after the next.
    name, whole = next(iter(kept.items()))
    for at in (0, 60, len(whole) // 2, len(whole) - 1):
        (store / name).write_bytes(whole[:at] + bytes([whole[at] ^ 1]) + whole[at + 1:])
        assert check(one) == (clean, []), at
        if files() != kept:
            assert not files() and check(one) == (clean, []) and files() == kept, at
    (store / name).write_bytes(whole[:len(whole) // 2])
    assert check(one) == (clean, []) and files() == kept

    # Numbers that all lead to something, yet no check asks that: the questions, each a tag and what it is about in 17
    # of its 41 bytes, are all about one thing. They are asked where a declaration's text changed.
    start, end, _ = item_of(whole, 0)
    record = whole[start:end]
    first, count = questions_at(record)
    assert with_item(whole, 0, record) == whole
    asked = [record[at:at + 41] for at in range(first, first + 41 * count, 41)]
    package(one, MAIN + '// The end.\n')
    for about in sorted({question[1:17] for question in asked}):
        wrong = b''.join(question[:1] + about + question[17:] for question in asked)
        (store / name).write_bytes(with_item(whole, 0, record[:first] + wrong + record[first + len(wrong):]))
        result, stale = check(one)
        assert result == clean and len(stale) == 1, (about, result)
    # Any byte of the record or of a shape is another. Checksums keep that from a check, and what it says then isn't
    # known, but it ends as every check does.
    chance = random.Random(1)
    for item in 0, 1:
        start, end, _ = item_of(whole, item)
        kept_item = whole[start:end]
        for _ in range(60):
            at = chance.randrange(16, len(kept_item))
            value = chance.choice((0, 1, 2, 127, 128, 255, kept_item[at] ^ 1))
            for text in MAIN, MAIN.replace('x * 2', 'x + x'), MAIN + '// The end.\n':
                (store / name).write_bytes(with_item(whole, item, kept_item[:at] + bytes([value]) + kept_item[at + 1:]))
                package(one, text)
                result, _ = check(one)
                assert result[0] in (0, 1) and result[2] == clean[2], (item, at, value, text == MAIN, result)
    package(one)
    # A pipe is no file, and nobody waits for its writer.
    for place in (name, name + '.new'):
        shutil.rmtree(store)
        store.mkdir()
        os.mkfifo(store / place)
        assert check(one)[0] == clean, place

    # A program with an error leaves nothing, not even for the next to wait for.
    shutil.rmtree(store)
    package(one, MAIN.replace('x * 2', 'y'))
    assert check(one)[0][0] == 1 and not files()
    # Nor does a check wait for another that fills the file: that one may end with an error.
    with open(store / (name + '.new'), 'w') as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        begun = time.monotonic()
        assert check(one)[0][0] == 1
        package(one)
        assert check(one) == (clean, []) and time.monotonic() - begun < 60
    (store / (name + '.new')).unlink()

    # A check that writes the types of locals checks the program again with them, and that is the program it records. One
    # that uses the file sees only what the edit and its types changed, so an old file isn't taken for a stale one.
    shutil.rmtree(store)
    untyped = MAIN.replace('return x * 2', 'let y = twice(x)\n    return y')
    source = one / 'src/pairs.test.kova'
    package(one, untyped)
    # The second check looks at what the first recorded, and checks everything all the same.
    assert len(check(one)[1]) == 1 and 'let y: i64 = twice(x)' in source.read_text()
    (written,) = files().values()
    typed = source.read_text()
    _, twice = check(one)
    assert twice[0][0] == 0 and files() == {name: written}, twice
    shutil.rmtree(store)
    assert check(one)[1] == [] and check(one)[1] == twice, 'the second check left something out'
    (store / name).write_bytes(written)
    os.utime(store / name, (old, old))
    package(one, typed.replace('a: twice(1), b: 3 }', 'a: 1, b: 3 }\n    let z = twice(2)\n    testing::expect(z == z)'))
    _, seen = check(one)
    assert 'let z: i64 = twice(2)' in source.read_text() and len(seen) == 2, seen
    assert all(0 < stale <= units / 4 for stale, units in seen) and files() == {name: written}, seen
    package(one)
    shutil.rmtree(store)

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

    # A size has 64 bits on this machine and 32 in a browser. What a check for one says is never told for the other,
    # whichever is first: a check for another target than this machine's keeps nothing and uses nothing.
    browser = '--target=browser-wasm'
    far = MAIN + '\nfn far() usize {\n    return 5_000_000_000\n}\n\ntest "far" {\n    testing::expect(far() != 0)\n}\n'
    for order in ((), (browser,)), ((browser,), ()):
        shutil.rmtree(store, ignore_errors=True)
        package(one)
        here = 0
        for args in order + order:
            result, stale = check(one, *args)
            assert result == clean and len(stale) == (not args and here), (order, args, result, stale)
            here |= not args
            assert len(files()) == here, (order, args)
        package(one, far)
        for args in order + order:
            result, stale = check(one, *args)
            assert result[0] == len(args) and len(stale) == (not args), (order, args, result, stale)
            assert ("`5_000_000_000` doesn't fit in `usize`" in result[1]) == bool(args), (order, args, result)
    # So with what is kept of a `c.h`, whose types differ: a `long` is an `i64` here and an `i32` there.
    sized = package(top / 'sized', 'import c\nimport std::testing\n\n#c(never_blocks)\nfn wide() i64 {\n'
                    '    return c::widen(3)\n}\n\ntest "wide" {\n    testing::expect(wide() == 3)\n}\n')
    for n, order in enumerate((((), (browser,)), ((browser,), ()))):
        # A new header each time, which no earlier read is kept of.
        (sized / 'c.h').write_text(f'#include <stddef.h>\nstatic inline long widen(int x) {{ return x + {n} - {n}; }}\n')
        for args in order + order:
            result, _ = check(sized, *args)
            assert result[0] == len(args), (order, args, result)
            assert ('`c::widen(3)` is an `i32`, and an `i64` is wanted here' in result[1]) == bool(args), (order, args, result)
    # The `targets` line alone changes what this machine's check says of the same source.
    manifest = one / 'kova.toml'
    plain = manifest.read_text()
    for listed in True, False, True:
        manifest.write_text(plain + 'targets = ["linux-x86_64", "linux-arm64", "macos-arm64", "browser-wasm"]\n' * listed)
        result, _ = check(one)
        assert ("on `browser-wasm`, which the package's `targets` lists" in result[1]) == listed, (listed, result)
    package(one)

    # A library that isn't the installed one is told of once, and leaves no file.
    shutil.rmtree(store)
    library = shutil.copytree(Path(__file__).resolve().parents[3] / 'lib/std', top / 'std')
    with (library / 'ascii/ascii.kova').open('a') as out:
        out.write('// Changed.\n')
    result, _ = check(one, KOVA_SELFHOST_STD_SOURCE=str(library))
    assert result[0] == 0 and result[2].count('installed std does not match') == 1 and not files(), result

    # Nowhere to keep it.
    store.write_text('')
    assert check(one) == (clean, [])


with tempfile.TemporaryDirectory() as made:
    main(sys.argv[1], Path(made).resolve())

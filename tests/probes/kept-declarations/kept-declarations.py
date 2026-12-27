"""Builds a small program for other targets, and looks at what lies in the cache's `std-prefix`."""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import os
from pathlib import Path
import platform
import resource
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from executable import copy_executable  # noqa: E402

kova, work = str(Path(sys.argv[1]).absolute()), Path(sys.argv[2])

base = {name: value for name, value in os.environ.items() if not name.startswith('KOVA_INTERNAL_') and name != 'KOVA_CACHE_MIB'}
CACHE = work / 'cache'
STORE = CACHE / 'kova/std-prefix'
TARGETS = ('browser-wasm', 'linux-x86_64' if platform.machine() in ('aarch64', 'arm64') else 'linux-arm64')
IMAGE = 1 << 20  # More than an empty file has, and less than an image.
MAIN = '''import std
import std::json
import std::serde
import std::stdout

struct Point implements serde::Serialize {
    x: i64 #key("x"),
    y: ?String #key("y"),
}

fn main(io: std::Io) !std::IoError {
    let text: String!serde::SerializeError = json::serialize(Point{ x: 3, y: "four" })
    if text.error == null {
        try stdout::print("${text} ${usize.MAX}\\n", io)
    }
}
'''
source = work / 'main.kova'
turn = iter(range(1 << 30))


def crc32c(data):
    table = []
    for byte in range(256):
        for _ in range(8):
            byte = byte >> 1 ^ (0x82f63b78 if byte & 1 else 0)
        table.append(byte)
    crc = 0xffffffff
    for byte in data:
        crc = crc >> 8 ^ table[(crc ^ byte) & 0xff]
    return crc ^ 0xffffffff


def build(target, *flags, cache=CACHE, compiler=kova, **env):
    """What it says and makes, and the CPU seconds it took."""
    out = work / f'out-{next(turn)}'
    # Another compiler goes by the install beside it, not by one that this one is told of.
    given = {name: value for name, value in base.items() if compiler == kova or not name.startswith('KOVA_SELFHOST_')}
    before = resource.getrusage(resource.RUSAGE_CHILDREN)
    ran = subprocess.run([compiler, 'build', f'--target={target}', f'--out-dir={out.name}', *flags, source], cwd=work, capture_output=True, text=True,
                         env=given | {'XDG_CACHE_HOME': str(cache)} | env, timeout=300)
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    made = sorted((path.name, path.read_bytes()) for path in out.iterdir()) if out.is_dir() else []
    shutil.rmtree(out, ignore_errors=True)
    return (ran.returncode, ran.stdout.replace(out.name, 'OUT'), ran.stderr.replace(out.name, 'OUT'), made), after.ru_utime - before.ru_utime


def files():
    return {path.name: path.stat().st_size for path in STORE.iterdir()} if STORE.is_dir() else {}


def fresh():
    shutil.rmtree(CACHE, ignore_errors=True)


def image(target, want):
    """Has it written, and gives its path."""
    before = set(files())
    for _ in range(2):
        assert build(target)[0] == want
    name, = set(files()) - before
    assert files()[name] > IMAGE, files()
    return STORE / name


def turns():
    for target in TARGETS:
        fresh()
        want, cold = build(target, '--no-cache')
        assert want[0] == 0 and want[3] and files() == {}, want
        # The first leaves a word that it was there, the second the image, and the third reads it.
        assert build(target)[0] == want
        (name, size), = files().items()
        assert size < 100
        assert build(target)[0] == want
        assert list(files()) == [name] and files()[name] > IMAGE
        written = (STORE / name).stat().st_mtime_ns
        seen, warm = build(target)
        assert seen == want and (STORE / name).stat().st_mtime_ns == written
        assert warm < cold / 3, (target, cold, warm, 'the image was of no use')
        # What it says of an error is the same, near names of `std` too.
        source.write_text(MAIN.replace('json::serialize(', 'json::seralize(').replace('try stdout::print', 'try stdout::prnt'))
        assert build(target)[0] == build(target, '--no-cache')[0] != want
        source.write_text(MAIN)
        for flags in (['--release'], ['--internal-checked-heap'], []):
            assert build(target, *flags)[0] == build(target, *flags, '--no-cache')[0], flags
        assert (STORE / name).stat().st_mtime_ns == written


def checks():
    """`kova check` alone writes an image and reads it, for a target that nothing is built for too."""
    def check(target, *flags):
        before = resource.getrusage(resource.RUSAGE_CHILDREN).ru_utime
        ran = subprocess.run([kova, 'check', f'--target={target}', *flags, source], cwd=work, capture_output=True, text=True,
                             env=base | {'XDG_CACHE_HOME': str(CACHE)}, timeout=300)
        return (ran.returncode, ran.stdout, ran.stderr), resource.getrusage(resource.RUSAGE_CHILDREN).ru_utime - before

    for target in (*TARGETS, 'windows-x86_64'):
        fresh()
        want, cold = check(target, '--no-cache')
        assert want[0] == 0 and files() == {}, want
        assert check(target)[0] == want and max(files().values()) < 100
        assert check(target)[0] == want
        (name, size), = files().items()
        written = (STORE / name).stat().st_mtime_ns
        seen, warm = check(target)
        assert size > IMAGE and seen == want and (STORE / name).stat().st_mtime_ns == written
        assert warm < cold / 3, (target, cold, warm, 'the image was of no use')
        # Each error of a body is said, however `std` is read.
        source.write_text(MAIN + ''.join(f'\nfn wrong{i}(x: List<u32>) {{\n' + ''.join(f'    x.none{k}(1)\n' for k in range(4)) + '}\n' for i in range(2)))
        found = check(target)[0]
        assert found == check(target, '--no-cache')[0] and found[1].count('has no function `none') == 8, found
        source.write_text(MAIN)


def strangers(wants):
    """Files that are damaged, or were made for something else, are never used."""
    fresh()
    browser, other = (image(target, wants[target]) for target in TARGETS)
    whole, foreign = browser.read_bytes(), other.read_bytes()
    assert browser.name[:16] == other.name[:16], 'two targets of one compiler'
    index = int.from_bytes(whole[-12:-8], 'little')
    assert len(whole) - 12 - index == 12, 'one item, one part'
    middle = len(whole) // 2
    # Of another compiler, `std` or target, as the first 32 bytes of the image say, and with checksums that are right.
    stamp = bytes(byte ^ 1 for byte in whole[40:72])
    item = stamp + whole[72:index]
    stale = whole[:40] + item + whole[index:index + 4] + crc32c(item).to_bytes(4, 'little') + whole[index + 8:-4]
    stale += crc32c(stale[:40] + stale[index:]).to_bytes(4, 'little')
    for what, data in {'a byte': whole[:middle] + bytes([whole[middle] ^ 1]) + whole[middle + 1:], 'cut': whole[:middle], 'nothing': b'',
                       'the other target': foreign, 'another stamp': stale, 'another key': whole[:8] + bytes(32) + whole[40:]}.items():
        browser.write_bytes(data)
        for _ in range(4):
            assert build(TARGETS[0])[0] == wants[TARGETS[0]], what
        assert browser.read_bytes() == whole, (what, 'the image is written again')
    assert other.read_bytes() == foreign
    # Another compiler, as the number in it says, with the same install. A Mac runs no program that was changed.
    if sys.platform == 'linux':
        number = b'another compiler' * 2
        twin = work / 'twin/bin/kova'
        shutil.copytree(Path(kova).resolve().with_name('kova-runtime'), twin.with_name('kova-runtime'))
        pair, = twin.parent.glob('kova-runtime/**/snapshot/driver')
        pair.write_bytes(number + pair.read_bytes()[32:])
        # A development install's seal goes by its files' inodes and times, a release's by what they hold, which only
        # `verify` looks at.
        seal = pair.with_name('seal')
        if not seal.read_text().startswith('sha256:'):
            unsealed = 3  # The files that only a release seals.
            seal.write_text(','.join(['sha256:' + '0' * 64] * (len(seal.read_text().split(',')) + unsealed)))
        program = bytearray(Path(kova).read_bytes())
        tag = b'Kova:compiler:v1Kova:content-id:'
        slots = [at for at in range(0, len(program), 4096) if program.startswith(tag, at)]
        assert len(slots) == 1, slots
        program[slots[0] + len(tag):slots[0] + len(tag) + 64] = number * 2
        copy_executable(program, twin)
        for _ in range(2):
            assert build(TARGETS[0], compiler=twin)[0] == wants[TARGETS[0]]
        assert len(files()) == 3 and min(files().values()) > IMAGE and browser.read_bytes() == whole
    # Another `std`: the image is of the one that the install has, so it isn't read, and none is written.
    fresh()
    sources = shutil.copytree(Path(__file__).resolve().parents[3] / 'lib/std', work / 'std')
    with (sources / 'ascii/ascii.kova').open('a') as out:
        out.write('// Changed.\n')
    seen, _ = build(TARGETS[0], KOVA_SELFHOST_STD_SOURCE=str(sources))
    assert seen[0] == 0 and files() == {}, (seen, files())


def at_once(want):
    """Of many builds one writes. None waits for it, and each makes what it should."""
    target = TARGETS[0]
    fresh()
    for _ in range(3):
        with ThreadPoolExecutor(6) as pool:
            assert all(seen == want for seen, _ in pool.map(lambda _: build(target), range(6)))
    (name, size), = files().items()
    assert size > IMAGE, 'the lock of a writer stays'
    whole = (STORE / name).read_bytes()
    # A writer that is stopped, before there is a file, with an empty one and with half an image beside it.
    for there in (None, whole[:40]):
        fresh()
        if there is not None:
            assert build(target)[0] == want
            assert files()[name] < 100
        STORE.mkdir(parents=True, exist_ok=True)
        half = STORE / (name + '.new')
        with half.open('wb') as held:
            held.write(whole[:len(whole) // 2])
            held.flush()
            fcntl.flock(held, fcntl.LOCK_EX)
            begun = time.monotonic()
            assert build(target)[0] == want
            assert time.monotonic() - begun < 60
            assert files().get(name, 0) < 100 and half.stat().st_size == len(whole) // 2
        for _ in range(2):
            assert build(target)[0] == want
        assert (STORE / name).read_bytes() == whole and list(files()) == [name]


def nowhere(want):
    target = TARGETS[0]
    fresh()
    for env in ({'KOVA_CACHE': '0'}, {'KOVA_CACHE_MIB': '0'}, {'KOVA_CACHE_MIB': '100'}):
        for _ in range(2):
            assert build(target, **env)[0] == want and files() == {}, env
    file = work / 'file'
    file.write_text('')
    closed = work / 'closed'
    (closed / 'kova/std-prefix').mkdir(parents=True)
    (closed / 'kova/std-prefix').chmod(0o500)
    for cache in (file, closed):
        for _ in range(2):
            assert build(target, cache=cache)[0] == want, cache
    # An image that is there is read all the same.
    image(target, want)
    STORE.chmod(0o500)
    assert build(target)[0] == want
    STORE.chmod(0o700)
    (closed / 'kova/std-prefix').chmod(0o700)


source.write_text(MAIN)
turns()
checks()
wants = {target: build(target, '--no-cache')[0] for target in TARGETS}
strangers(wants)
at_once(wants[TARGETS[0]])
nowhere(wants[TARGETS[0]])

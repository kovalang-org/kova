"""Checks small programs where KOVA_INTERNAL_INDEX_DIR names a directory, and compares the index written there with the
sources on the disk and with that of the same program elsewhere."""
import hashlib
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools/incremental'))
from index_dump import DECLARATION, FILE, NONE, dump, parts, rows, used_row  # noqa: E402

LOW = """import std

pub interface Shape {
    fn (s: Self).area() u32
}

const LIMIT: u32 = 4

pub struct Square implements Shape {
    side: u32,
}

pub fn (s: Square).area() u32 {
    return s.side * LIMIT
}

pub struct Pair<T> {
    pub a: T,
    of: List<T>,
}

pub enum Any {
    One,
    Two {
        of: Pair<Square>,
        held: ?std::Mutex<u32>,
    },
}

pub fn Square.new(n: u32) Square {
    return Square{ side: n }
}

pub fn area_of(s: Shape) u32 {
    return s.area()
}

pub fn pair<T>(x: own T) Pair<T> {
    return Pair<T>{ a: own x, of: List<T>.new() }
}
"""
# No line of it is as `kova check` leaves it, and a local has no type.
TOP = """import c
import shapes::low

#c(never_blocks)
pub fn all() u32 {
        let s = low::Square.new( 3 )
    let two = low::pair( s )
    if c::twice(2) != 4 { return 0 }
    return low::area_of(s)+two.a.area()
}
"""
HEADER = '#include <limits.h>\nstatic inline int twice(int x) { return x * 2; }\n'


def package(at, top=TOP):
    for name, text in {'kova.toml': 'name = "shapes"\nversion = "0.1.0"\n', 'src/low/low.kova': LOW, 'src/top/top.kova': top,
                       'c.h': HEADER}.items():
        (at / name).parent.mkdir(parents=True, exist_ok=True)
        (at / name).write_text(text)
    return at


WORD = (1 << 64) - 1
SECRET = [0xa0761d6478bd642f, 0xe7037ed1a0b428db, 0x8ebc6af09c88c6e3, 0x589965cc75374cc3]


def mix(a, b):
    product = a * b
    return (product & WORD) ^ (product >> 64)


def digest(text):
    """Wyhash, final version 4.2, as src/image/names.kova has it."""
    def word(at, size=8):
        return int.from_bytes(text[at:at + size], 'little')

    size = len(text)
    state = mix(SECRET[0], SECRET[1])
    if size > 16:
        at = 0
        lanes = [state] * 3
        while size - at > 48:
            lanes = [mix(word(at + 16 * k) ^ SECRET[k + 1], word(at + 16 * k + 8) ^ lane) for k, lane in enumerate(lanes)]
            at += 48
        if at:
            state = lanes[0] ^ lanes[1] ^ lanes[2]
        while size - at > 16:
            state = mix(word(at) ^ SECRET[1], word(at + 8) ^ state)
            at += 16
        a, b = word(size - 16), word(size - 8)
    elif size >= 4:
        high = size >> 3 << 2
        a = word(0, 4) << 32 | word(high, 4)
        b = word(size - 4, 4) << 32 | word(size - 4 - high, 4)
    elif size:
        a, b = text[0] << 16 | text[size >> 1] << 8 | text[size - 1], 0
    else:
        a = b = 0
    product = (a ^ SECRET[1]) * (b ^ state)
    return mix((product & WORD) ^ SECRET[0] ^ size, (product >> 64) ^ SECRET[1])


def environment(top, store):
    # Some lanes set switches to verify lowered code or count facts, under which the compiler keeps nothing.
    return {k: v for k, v in os.environ.items() if not k.startswith('KOVA_INTERNAL_')} | {
        'KOVA_INTERNAL_INDEX_DIR': str(store), 'KOVA_INTERNAL_REUSE_MIN': '0',
        'KOVA_INTERNAL_REUSE_REPORT': '1', 'XDG_CACHE_HOME': str(top / 'cache')}


def main(kova, top):
    store = top / 'store'

    def check(at, **env):
        """Its exit code, what it says of the index, and the index if it left one."""
        shutil.rmtree(store, ignore_errors=True)
        env = environment(top, store) | env
        env = {name: value for name, value in env.items() if value is not None}
        ran = subprocess.run([kova, 'check', at], env=env, capture_output=True, text=True, timeout=300)
        said = [line for line in ran.stderr.splitlines() if line.startswith('reuse: index: ')]
        left = [path for path in store.iterdir() if path.suffix != '.new'] if store.is_dir() else []
        assert len(left) < 2, left
        return ran.returncode, said, parts(left[0]) if left else None, ran.stdout + ran.stderr

    one = package(top / 'one')
    for env in ({'KOVA_INTERNAL_REUSE': 'off'}, {'KOVA_INTERNAL_REUSE_MIN': None}):
        code, said, index, _ = check(package(one), **env)
        assert code == 0 and not said and index is None, (env, said)

    # The index is of what the check leaves on the disk: formatted, with the types written.
    code, said, index, output = check(package(one))
    assert code == 0 and said == ['reuse: index: written'] and index, output
    texts = [(one / name).read_bytes() for name in ('src/low/low.kova', 'src/top/top.kova')]
    assert b'let s = low::Square.new(3)\n    let two: low::Pair<low::Square> = low::pair(s)' in texts[1], texts[1]
    # Beside the files on the disk stands the module that the compiler makes of `kova.toml`.
    texts.append(b'// The `version` in `kova.toml`.\npub const VERSION: String = "0.1.0"\n')
    files, decls = rows(FILE, index['files']), rows(DECLARATION, index['decls'])
    assert files[0][3] == 0 and files[-1][3] == len(decls) - 1
    by_line = {}
    for text, file, after in zip(texts, files[:-1], files[1:], strict=True):
        _, size, _, first, _, _, _, sha = file
        assert size == len(text) and sha == hashlib.sha256(text).digest()
        # In these sources only imports, comments and whitespace lie outside declarations.
        at = 0
        assert first <= after[3]
        for k in range(first, after[3]):
            _, head, body, start, brace, end, *_ = decls[k]
            assert at <= start < brace <= end <= len(text)
            for line in text[at:start].splitlines():
                assert not line.strip() or line.startswith((b'import ', b'//')), line
            assert digest(text[start:brace]) == head and (digest(text[brace:end]) if brace < end else 0) == body
            by_line[text[start:].split(b'\n')[0].decode()] = k
            at = end
        assert not text[at:].strip(), text[at:]
    assert index['headers']

    # What each says of the others.
    lines = '\n'.join(dump(index))

    def row(begins):
        (k,) = [k for line, k in by_line.items() if line.startswith(begins)]
        return k

    uses = [x[0] for x in rows('I', index['uses'])]

    def used(begins):
        k = row(begins)
        return {used_row(u) for u in uses[decls[k][8]:decls[k + 1][8]]}

    assert used('#c(') == {row('pub fn Square.new'), row('pub fn pair'), row('pub fn area_of'),
                                  row('pub fn (s: Square).area')}, lines
    assert decls[row('pub fn (s: Square).area')][6] == row('pub struct Square') and decls[row('#c(')][6] == NONE
    stays = {k for k, d in enumerate(decls[:-1]) if d[7] >> 7 & 1}
    assert stays == {row('pub fn area_of'), row('pub fn pair'), row('pub struct Pair')}, lines
    types = rows('IIIIII', index['types'])
    held = {t[0]: set(x[0] for x in rows('I', index['holds'])[t[4]:after[4]]) for t, after in zip(types, types[1:])}
    assert held == {row('pub interface'): set(), row('pub struct Square'): set(), row('pub struct Pair'): set(),
                    row('pub enum Any'): {row('pub struct Pair') << 1 | 1, row('pub struct Square') << 1 | 1}}, lines
    # A digest of all facts of each type: what it's made of is for the later checks to test.
    assert len({t[1:3] for t in types[:-1]}) == 4, lines

    # The same of the same text: checked again, in another directory, and with the bodies checked last to first.
    two = package(top / 'elsewhere/two', texts[1].decode())
    assert check(one)[2] == index and check(two)[2] == index
    assert check(two, KOVA_INTERNAL_CHECK_BACKWARDS='1')[2] == index

    # Discovery spans belong to the formatted source, not the bytes that selected the module.
    app = top / 'selected'
    command = app / 'cmd/show'
    command.mkdir(parents=True)
    (app / 'kova.toml').write_text('name = "app"\nversion = "0.1.0"\n')
    (app / 'src').mkdir()
    (app / 'src/lib.kova').write_text('pub fn value() u8 {\n    return 2\n}\n')
    source = command / 'main.kova'
    source.write_text('import   app\n\nfn main() u8 {\n    return app::value()\n}\n')
    code, _, written, output = check(command)
    assert code == 0 and written and written['paths'], output
    assert source.read_text().startswith('import app\n')
    assert check(command)[2] == written

    # A body with an error is flagged, though nothing reaches it, and so is the program.
    code, said, index, output = check(package(one, TOP + '\nfn never() u32 {\n    return nothing\n}\n'))
    assert index is not None and said == ['reuse: index: written'], (code, output)


def commands(kova, top):
    root = top / 'pair'
    env = environment(top, top / 'indexes')
    clean_env = env.copy()
    del clean_env['KOVA_INTERNAL_REUSE_REPORT']

    def put(name, text):
        path = root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def compare(target, status=0, report=b''):
        # All sources are already formatted: neither check rewrites the other's input.
        args = [kova, 'check']
        clean = subprocess.run([*args, '--no-cache', root / target], env=clean_env, capture_output=True, timeout=30)
        ran = subprocess.run([*args, root / target], env=env, capture_output=True, timeout=30)
        err = b''.join(line for line in ran.stderr.splitlines(True) if not line.startswith(b'reuse: '))
        assert clean.returncode == status, (target, clean)
        assert (ran.returncode, ran.stdout, err) == (status, clean.stdout, clean.stderr), (target, clean, ran)
        assert report in ran.stderr, (target, ran)
        return ran.stdout + err

    manifest = 'name = "pair"\nversion = "0.1.0"\n'
    header = 'static inline unsigned char value(void) { return 1; }\n'
    lib = 'import c\n\n#c(never_blocks)\npub fn value() u8 {\n    return c::value()\n}\n'
    main = 'import pair\n\nfn main() u8 {\n    return pair::value()\n}\n'
    put('kova.toml', manifest)
    put('c.h', '#include "src/value.h"\n')
    put('src/value.h', header)
    put('src/lib.kova', lib)
    compare('.')
    put('src/lib.kova', lib.replace('c::value', 'c::bad'))
    assert b'warning[unknown-name]' in compare('.')
    put('src/lib.kova', lib)

    # Switch away and back. A file in a command selects the same program as the directory.
    put('cmd/one/main.kova', main)
    other = main.replace('pair::value()', 'pair::value() + only()')
    put('cmd/two/main.kova', other)
    helper = put('cmd/two/only.kova', 'fn only() u8 {\n    return 2\n}\n')
    for target in ('cmd/one', 'cmd/two', 'cmd'):
        compare(target, report=b'reuse: full: none')
    compare('src')
    compare('.')
    put('cmd/one/main.kova', main.replace('value()', 'value() + 1'))
    for target in ('cmd/one/main.kova', 'cmd/two', 'cmd/one'):
        compare(target, report=b'reuse: slice:')

    put('cmd/two/main.kova', main)
    warning = compare('cmd/two')
    assert b'unused-function' in warning
    compare('cmd/one')
    assert compare('cmd/two/main.kova', report=b'reuse: slice:') == warning
    put('cmd/two/main.kova', other)
    helper = helper.rename(helper.with_name('more.kova'))
    compare('cmd/two')
    helper.unlink()
    compare('cmd/one')
    compare('cmd/two', 1)
    compare('.', 1)
    put('cmd/two/main.kova', main)
    compare('cmd/two')

    for name, text, broken in [('src/lib.kova', lib, lib.replace('c::value', 'c::bad')),
                               ('src/value.h', header, header.replace('value', 'other')),
                               ('kova.toml', manifest, manifest.replace('pair', 'renamed'))]:
        put(name, broken)
        compare('cmd/one', 1)
        put(name, text)
        compare('cmd/one')

    # Both layout and body diagnostics, then the body alone.
    bad = root / 'cmd/one/Broken'
    bad.mkdir()
    put('cmd/one/main.kova', main.replace('value', 'absent'))
    compare('cmd/one', 1)
    compare('cmd/two')
    compare('cmd', 1)
    bad.rmdir()
    compare('cmd/one', 1)
    put('cmd/one/main.kova', main)
    compare('cmd/one')

    put('../dep/kova.toml', manifest.replace('pair', 'dep'))
    dep = 'pub fn value() u8 {\n    return 1\n}\n'
    put('../dep/src/lib.kova', dep)
    put('kova.toml', manifest + '\n[deps]\ndep = { path = "../dep" }\n')
    put('cmd/two/main.kova', main.replace('pair', 'dep'))
    compare('cmd/two')
    put('../dep/src/lib.kova', dep.replace('u8', 'bool').replace('1', 'true'))
    compare('cmd/two', 1)
    compare('cmd/one')
    put('../dep/src/lib.kova', dep)
    compare('cmd/two')

    (root / 'src/Broken').mkdir()
    compare('src', 1)
    compare('src/lib.kova')
    compare('cmd/one')
    compare('.', 1)


with tempfile.TemporaryDirectory() as made:
    main(sys.argv[1], Path(made).resolve())
    commands(sys.argv[1], Path(made).resolve())

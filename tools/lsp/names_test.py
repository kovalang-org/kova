#!/usr/bin/env python3
"""Compare seeded requests in the compiler with a direct names check: names_test.py KOVA."""
import json
import os
from pathlib import Path
from random import Random
import subprocess
import sys
from tempfile import TemporaryDirectory

from client import editor, path as uri_path


def span(r):
    return dict(start=dict(line=r[0], character=r[1]), end=dict(line=r[2], character=r[3]))


def unpack(table):
    sources, types = table['sources'], table['types']
    assert len({s['path'] for s in sources}) == len(sources)
    assert len(set(types)) == len(types)
    for d in table['declarations']:
        d.update(sources[d['source']] if d['source'] is not None else dict(path=None, digest=None))
    for f in table['files']:
        f['names'] = [dict(range=r[:4], role=['unresolved', 'declaration', 'use'][r[4]],
                           declaration=r[5] - 1 if r[5] else None, type=types[r[6] - 1] if r[6] else None)
                      for r in f['names']]
    return table


def modules(exe):
    with TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        (root / 'kova.toml').write_text('name = "sample"\nversion = "0.1.0"\n')
        (root / 'js.js').write_text('/** @returns {number} */\nexport function one() { return 1; }\n')
        file = root / 'src/main.kova'
        (root / 'src/math').mkdir(parents=True)
        (root / 'src/math/lib.kova').write_text('pub const LIMIT: u32 = 2\n')
        text = '''import js
import std::math
import sample::math

fn value() f64 {
    return math::min(js::one(), 2.0)
}
'''
        job = dict(job='check', target=str(root), open=[dict(path=str(file), text=text)], names=True)
        answer = json.loads(subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(job).encode()))
        assert any(e['name'] == 'import-alias' for e in answer['errors']), answer['errors']
        table = unpack(answer['names'])
        rows = {tuple(n['range'][:2]): n for n in table['files'][0]['names']}
        # Error recovery uses the first import, not the last one registered.
        qualifier = table['declarations'][rows[5, 11]['declaration']]
        assert qualifier['range'] == [1, 12, 1, 16], qualifier
        # The wrapper's offsets don't designate words in the JavaScript source.
        call = rows[5, 25]
        assert call['type'] == 'f64', call
        assert call['declaration'] is None or table['declarations'][call['declaration']]['path'] is None, table


def places(exe):
    with TemporaryDirectory() as folder:
        file = Path(folder).resolve() / 'main.kova'
        text = '''import std::math

fn main() {
    let x: u32 = 3
    if math::min(x, 2) == 0 {
        panic("oops 😀 ${x}")
    }
}
'''
        job = dict(job='check', target=str(file), open=[dict(path=str(file), text=text)], names=True)
        answer = json.loads(subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(job).encode()))
        assert not answer['errors'], answer['errors']
        table = unpack(answer['names'])
        rows = {tuple(n['range']): n for n in table['files'][0]['names']}
        x = rows[5, 25, 5, 26]
        assert x['type'] == 'u32'
        assert table['declarations'][x['declaration']]['range'] == [3, 8, 3, 9]
        call = table['declarations'][rows[4, 13, 4, 16]['declaration']]
        dest = Path(call['path'])
        if os.name == 'posix':
            assert not dest.stat().st_mode & 0o222, dest
        line, col, _, end = call['range']
        assert dest.read_text().splitlines()[line][col:end] == 'min'
        assert not file.exists()
        return dest


def compare(exe, path):
    root = Path(__file__).resolve().parents[2]
    file = root / path
    # Every name is a line away from its place on disk.
    text = '// Unsaved 😀\n' + file.read_text()
    job = dict(job='check', target=str(root), open=[dict(path=str(file), text=text)], names=True)
    answer = json.loads(subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(job).encode()))
    errors = [e for e in answer['errors'] if not e['warning']]
    assert answer['checked'] and not errors, errors[:1]
    table = unpack(answer['names'])
    rows = table['files'][0]['names']
    sample = Random(42).sample(rows, 200)
    with editor(exe, root, True) as client:
        client.notify('textDocument/didOpen', textDocument=dict(uri=file.as_uri(), version=1, text=text))
        compare_rows(client, root, table, file, sample)
    print(f'{path}: {len(sample)} hovers and definitions match')


def compare_rows(client, root, table, file, sample):
    for row in sample:
        at = span(row['range'])
        index = row['declaration']
        d = table['declarations'][index] if index is not None else {}
        hover, got = client.names(file, *row['range'][:2])
        shown = d.get('head') or row['type'] or d.get('doc')
        if shown:
            assert hover and hover['range'] == at and shown in hover['contents']['value'], (hover, row, d)
        else:
            assert hover is None, (hover, row)
        expected = None
        if d.get('path'):
            dest = Path(d['path'])
            if dest.is_relative_to(root):
                dest = client.root / dest.relative_to(root)
            expected = dict(uri=dest.as_uri(), range=span(d['range']))
        assert got == expected, (got, expected, row)


def copies(exe):
    from concurrent.futures import ThreadPoolExecutor

    # Independent processes publishing the same copy. Subsequent hits don't rewrite it.
    with ThreadPoolExecutor(2) as pool:
        a, b = pool.map(places, [exe, exe])
    assert a == b
    before = a.stat()
    source = a.read_bytes()
    assert places(exe).stat().st_ino == before.st_ino
    a.chmod(0o644)
    a.write_bytes(source[:20])
    assert places(exe).read_bytes() == source
    cache = a.parents[3]
    expired = cache / ('a' * 64)
    expired.mkdir()
    (expired / '.unpublished.draft').touch()
    os.utime(expired, (1, 1))
    os.utime(a.parents[2], (1, 1))
    places(exe)
    assert not expired.exists()


def navigation(exe, case):
    with TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        file = root / 'src/main.kova'
        file.parent.mkdir()
        (root / 'kova.toml').write_text('name = "sample"\nversion = "0.1.0"\n')
        lib = file.with_name('lib.kova')
        lib.write_text('pub fn value() u32 {\n    return 1\n}\n')
        text = '''import std::math

fn main() {
    let x: u32 = value()
    if math::min(x, 2) == 0 {
        panic("oops 😀 ${x}")
    }
}
'''
        with editor(exe, root, True) as c:
            def opened(f, source):
                c.notify('textDocument/didOpen', textDocument=dict(uri=f.as_uri(), version=1, text=source))

            opened(file, text)
            assert c.names(file, 3, 17)[1]['uri'] == lib.as_uri()
            if case == 'deleted':
                lib.unlink()  # The file event hasn't arrived yet.
                assert c.names(file, 3, 17) == (None, None)
                return
            for pos in [(2, 0), (3, 0), (3, 15), (4, 23), (5, 17)]:
                assert c.names(file, *pos) == (None, None), pos
            assert c.names(file, 5, 25)[0]['contents']['value'] == 'u32'
            hover, dest = c.names(file, 4, 13)
            assert hover['contents']['value'].startswith('pub fn min<T: std::Order>(a: own T, b: own T) T\n// Here: u32\n\nThe smaller of `a`')
            copy = uri_path(dest['uri'])
            source = copy.read_text()
            line = dest['range']['start']['line'] + 1
            if case == 'permissions':
                copy.chmod(0o644)
                c.notify('textDocument/didSave', textDocument=dict(uri=file.as_uri()))
                c.names(file, 4, 13)
                assert not copy.stat().st_mode & 0o222
                return
            opened(copy, source)
            if case == 'inside':
                col = source.splitlines()[line].index('b')
                hover, definition = c.names(copy, line, col)
                assert hover and hover['contents']['value'] == 'T', hover
                assert definition['uri'] == copy.as_uri() and definition['range']['start']['line'] == line - 1
                assert c.names(file, 4, 13)[1] == dest
            c.notify('textDocument/didChange', textDocument=dict(uri=copy.as_uri(), version=2),
                     contentChanges=[dict(text='\n' + source)])
            assert c.names(file, 4, 13) == (None, None)
            assert c.names(copy, line, 7) == (None, None)
            c.notify('textDocument/didClose', textDocument=dict(uri=copy.as_uri()))
            assert c.names(file, 4, 13)[1] == dest


def outline(exe):
    text = '''// One number.
pub struct Pair {
    // Its value.
    pub n: u32,
}

enum Choice {
    Some {
        data: Pair,
    },
    None,
}

interface Source {
    fn (s: Self).read() u32
}

// The number.
//
//     let n = pair.read()
fn (p: Pair).read() u32 {
    return p.n
}

test r#"a 😀 and "quotes""# {}

test """
    first
    second
    """ {}

fn last() {}
'''
    with TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        inactive = root / 'tool.windows.kova'
        inactive.write_text('fn main() {}\n')
        for job in ('check', 'symbols'):
            request = dict(job=job, target=str(inactive), platform='linux-x86_64', query='main', open=[])
            data = subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(request).encode())
            reply = json.loads(data)
            if job == 'check':
                assert not reply['checked'] and 'windows' in reply['reason'], reply
            else:
                assert not reply['hits'], reply
        inactive.unlink()
        main = root / 'main.kova'
        main.write_text('fn main() {}\n')
        file = root / 'main.test.kova'
        # Only the requested file is returned, not every documented name in an open tab.
        other = '// Not in this answer.\nfn main() {}\n'
        job = dict(job='check', target=str(main), names=True, names_of=[str(file)],
                   open=[dict(path=str(main), text=other), dict(path=str(file), text=text)])
        data = subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(job).encode())
        assert b'Not in this answer' not in data
        table = unpack(json.loads(data)['names'])
        only, = table['files']
        assert only['path'] == str(file)
        heads = {d['head']: d['doc'] for d in table['declarations']}
        assert heads['pub struct Pair'] == 'One number.'
        assert heads['pub n: u32'] == 'Its value.'
        assert heads['fn (p: Pair).read() u32'] == 'The number.\n\n    let n = pair.read()'
        assert heads['fn (s: Self).read() u32'] == heads['data: Pair'] == heads['fn last()'] == ''
        pair, choice, source, method = only['outline'][:4]
        assert pair['range'] == [1, 0, 4, 1] and pair['name_range'] == [1, 11, 1, 15]
        assert choice['children'][0]['children'][0]['name'] == 'data'
        assert source['children'][0]['name'] == 'read' and method['name'] == 'Pair.read'
        assert [i['name'] for i in only['outline'] if i['kind'] == 'test'] == ['a 😀 and "quotes"', 'first\nsecond']
        with editor(exe, root, True) as c:
            c.notify('textDocument/didOpen', textDocument=dict(uri=file.as_uri(), version=1, text=text))

            def symbols():
                request = c.request('textDocument/documentSymbol', textDocument=dict(uri=file.as_uri()))
                c.pump(60, lambda: request in c.answers)
                return c.answers.pop(request)['result']

            expected = [('Pair', 23), ('n', 8), ('Choice', 10), ('Some', 22), ('data', 8), ('None', 22),
                        ('Source', 11), ('read', 6), ('Pair.read', 6), ('test "a 😀 and "quotes""', 12),
                        ('test "first\nsecond"', 12), ('last', 12)]
            answer = symbols()
            assert [(s['name'], s['kind']) for s in answer] == expected, answer
            assert answer[9]['location']['range'] == span([24, 5, 24, 27])
            # A broken body cannot erase later tests or keep an obsolete outline.
            broken = text.replace('return p.n', 'let unfinished =').replace('last()', 'after()')
            c.notify('textDocument/didChange', textDocument=dict(uri=file.as_uri(), version=2),
                     contentChanges=[dict(text=broken)])
            assert [(s['name'], s['kind']) for s in symbols()] == expected[:-1] + [('after', 12)]
            # Now the error is outside a body, in the declarations themselves.
            broken = text.replace('enum Choice', '???\n\nenum Choice')
            c.notify('textDocument/didChange', textDocument=dict(uri=file.as_uri(), version=3),
                     contentChanges=[dict(text=broken)])
            assert [(s['name'], s['kind']) for s in symbols()] == expected


def recovered_variant(exe):
    with TemporaryDirectory() as folder:
        file = Path(folder).resolve() / 'main.kova'
        text = 'enum E { One(u32), Two, }\n// Still here.\nfn after() {}'
        job = dict(job='check', target=str(file), names=True, open=[dict(path=str(file), text=text)])
        answer = subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(job).encode())
        table = unpack(json.loads(answer)['names'])
        # Recovery gives the tuple item a synthetic name. It isn't in the text.
        one = table['files'][0]['outline'][0]['children'][0]
        assert not one['children'], one
        assert any(d['head'] == 'fn after()' and d['doc'] == 'Still here.' for d in table['declarations'])


def damaged_heads(exe):
    with TemporaryDirectory() as folder:
        file = Path(folder).resolve() / 'main.kova'
        text = '// A `tick` and x < y.\r\n//\r\n// - one\r\n// - two\r\npub struct Pair {\r\n    pub n: u32,\r\n}\r\n'
        for edit in ('fn half(', '???\r\n', 'fn unfinished() {'):
            job = dict(job='check', target=str(file), names=True,
                       open=[dict(path=str(file), text=text + edit + '\r\n// Last.\r\nfn last() {}\r\n')])
            answer = subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(job).encode())
            table = unpack(json.loads(answer)['names'])
            heads = {d['head']: d['doc'] for d in table['declarations']}
            assert heads.get('pub struct Pair') == 'A `tick` and x < y.\n\n- one\n- two', (edit, heads)
            if edit.startswith('?'):
                assert heads.get('fn last()') == 'Last.', heads
            pair = table['files'][0]['outline'][0]
            assert pair['range'] == [4, 0, 6, 1] and pair['children'][0]['range'] == [5, 4, 5, 14], pair

        with editor(exe, file.parent, True, hover=dict(contentFormat=['markdown'])) as c:
            source = text + '???\r\n// Example:\r\n//\r\n//     let n = 1\r\nfn last() {}\r\n'
            c.notify('textDocument/didOpen', textDocument=dict(uri=file.as_uri(), version=1, text=source))
            first, _ = c.names(file, 4, 11)
            last, _ = c.names(file, 11, 3)
            assert first['contents'] == dict(kind='markdown', value=(
                '```kova\npub struct Pair\n```\n\nA `tick` and x < y.\n\n- one\n- two'))
            assert last['contents']['value'] == '```kova\nfn last()\n```\n\nExample:\n\n    let n = 1'


def syntax_outline(exe):
    with TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        (root / 'kova.toml').write_text('not a manifest')
        (root / 'src').mkdir()
        file = root / 'src' / 'main.kova'
        text = 'pub fn test() {}\r\ntest r#"😀 test "odd""# {}\r\n'
        with editor(exe, root, True, documentSymbol=dict(hierarchicalDocumentSymbolSupport=True)) as c:
            c.notify('textDocument/didOpen', textDocument=dict(uri=file.as_uri(), version=1, text=text))
            for version, source in enumerate((text, text + 'test """\r\n', ''), 2):
                c.notify('textDocument/didChange', textDocument=dict(uri=file.as_uri(), version=version),
                         contentChanges=[dict(text=source)])
                request = c.request('textDocument/documentSymbol', textDocument=dict(uri=file.as_uri()))
                c.pump(60, lambda: request in c.answers)
                answer = c.answers.pop(request)['result']
                if not source:
                    assert answer == []
                    continue
                assert answer and [s['name'] for s in answer] == ['test', 'test "😀 test "odd""'], answer
                assert answer[0]['range'] == span([0, 0, 0, 16])
                assert answer[0]['selectionRange'] == span([0, 7, 0, 11])
                assert answer[1]['range'] == span([1, 0, 1, 26])
                assert answer[1]['selectionRange'] == span([1, 5, 1, 23])


def bodies(exe):
    text = '''struct Parcel {
    n: u32,
}

fn (b: Parcel).read() u32 {
    return b.n
}

fn id<T>(x: own T) T {
    return x
}

fn half(x: u32) u32 {
    return x / 2
}

fn unwrap(a: ?Parcel) u32 {
    if a != null {
        let y: u32 = half(a.read()) + half(1)
        return id(a.read() + y)
    }
    return 0
}

enum Cargo {
    Empty,
    Full {
        count: u32,
    },
}

fn pack(n: u32) Cargo {
    if n == 0 {
        return Cargo.Empty
    }
    return Cargo.Full{ count: n }
}

fn (c: Cargo).size() u32 {
    match c {
        Cargo.Empty => return 0
        Cargo.Full => return c.count
    }
}
'''
    with TemporaryDirectory() as folder:
        file = Path(folder).resolve() / 'main.kova'
        with editor(exe, file.parent, True) as c:
            c.notify('textDocument/didOpen', textDocument=dict(uri=file.as_uri(), version=1, text=text))

            def change(source, version):
                c.notify('textDocument/didChange', textDocument=dict(uri=file.as_uri(), version=version),
                         contentChanges=[dict(text=source)])

            def shows(line, col, kind, declaration):
                hover, dest = c.names(file, line, col)
                assert hover and hover['contents']['value'] == kind, (line, col, hover)
                assert dest['range']['start']['line'] == declaration, dest

            shows(4, 7, 'struct Parcel', 0)
            shows(5, 13, 'n: u32', 1)
            shows(33, 21, 'Empty', 25)
            shows(35, 17, 'Full { count: u32 }', 26)
            shows(35, 23, 'count: u32', 27)
            shows(40, 14, 'Empty', 25)
            shows(41, 14, 'Full { count: u32 }', 26)
            shows(41, 31, 'count: u32', 27)
            shows(16, 15, 'struct Parcel', 0)
            shows(16, 10, '?Parcel', 16)
            shows(19, 15, 'fn id<T>(x: own T) T\n// Here: u32', 8)
            shows(19, 18, 'Parcel', 16)
            shows(19, 20, 'fn (b: Parcel).read() u32', 4)
            assert c.names(file, 19, 19) == (None, None)  # dot
            assert c.names(file, 19, 27) == (None, None)  # plus
            assert c.names(file, 19, 8) == (None, None)  # return
            broken = text.replace('half(a', 'hlff(a')
            change(broken, 2)
            shows(19, 20, 'fn (b: Parcel).read() u32', 4)
            change(broken.replace('if a != null', 'if a == null'), 3)
            assert c.names(file, 19, 20) == (None, None)
            change(text, 4)
            shows(19, 18, 'Parcel', 16)


if __name__ == '__main__':
    binary = Path(sys.argv[1]).resolve()
    with TemporaryDirectory() as cache:
        os.environ['XDG_CACHE_HOME'] = cache
        modules(binary)
        outline(binary)
        recovered_variant(binary)
        damaged_heads(binary)
        syntax_outline(binary)
        bodies(binary)
        copies(binary)
        for case in ('deleted', 'permissions', 'inside', 'edited'):
            navigation(binary, case)
        for name in ('src/lexer/lexer.kova', 'src/check_command.kova'):
            compare(binary, name)

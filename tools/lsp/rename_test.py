"""Hand-written rename checks on unsaved text, including cross-file edits."""
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from client import editor
from names_test import span
from sessions import MAIN, LIB, MANIFEST, write


def cases(root):
    file = root / MAIN
    write(root / 'kova.toml', MANIFEST)
    write(file, 'fn main() {}\n')

    def check(text, needle, new, count=0, other='', reason=''):
        write(root / LIB, other)
        start = text.index(needle)
        point = [text[:start].count('\n'), len(text[:start].split('\n')[-1].encode('utf-16-le')) // 2]
        job = dict(job='rename', query=new, target=str(root), open=[dict(path=str(file), text=text)],
                   at=dict(path=str(file), range=point))
        answer = json.loads(subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(job).encode()))
        assert not answer['changed'] and answer['complete'] == bool(count), (needle, new, answer)
        assert len(answer['hits']) == count and bool(answer['reason']) == (not count), (needle, new, answer)
        assert reason in answer['reason'], answer
        for hit in answer['hits']:
            assert hit['name'] == new
        assert file.read_text() == 'fn main() {}\n' and (root / LIB).read_text() == other
        return answer['hits']

    simple = 'fn main() u8 {\n    let n: u8 = 2\n    return n\n}\n'
    for invalid in ('', 'fn', '_', 'Self', '3', 'a b', ' a', 'a//', 'b.c'):
        check(simple, 'n:', invalid, reason='identifier')
    check(simple, 'main', 'entry', reason='main')
    check('import std\nfn main(io: std::Io) {}\n', 'io:', 'world', reason='capability')
    check(simple, 'n:', 'total', 2, 'fn broken() {\n    missing()\n}\n')
    fn = 'fn score() u8 {\n    return 2\n}\n'
    inactive = root / 'src/other.browser.test.kova'
    for word in ('score', 'points'):
        write(inactive, f'test "page" {{ if {word}() == 0 {{}} }}\n')
        check(fn, 'score', 'points', reason='another target')
    inactive.unlink()
    check(fn, 'score', 'main', reason='entry point')
    check('// Call score here.\n' + fn, 'score()', 'points', 1)
    check('fn show(n: u8) String {\n    return "${n}"\n}\n', 'n:', 'number', 2)
    check('struct Row { n: u8 }\nfn make(n: u8) Row {\n    return Row{ n }\n}\n', 'n:', 'value')
    check(simple + 'fn broken() {\n    missing.n()\n}\n', 'n:', 'total', 2)
    check(fn, 'score', 'points', 1, 'fn broken() {\n    missing()\n}\n')
    check(fn, 'score', 'points', other='fn broken( { score()\n')
    for word in ('score', 'points'):
        check(fn, 'score', 'points', other=f'fn broken() {{\n    unknown.{word}()\n}}\n')
    check(fn, 'score', 'points', other=fn.replace('score', 'points'))
    check('const WIDTH: usize = 6\n', 'WIDTH', 'SIZE', 2,
          'fn show(value: u32) String {\n    return "${value:0WIDTH$}"\n}\n')
    width = 'const W: usize = 6\n'
    show = 'fn show(x: u32) String {\n    return "${x:0W$}"\n}\n'
    check(width, 'W', 'SIZE', 2, show + '// W SIZE\nfn raw() String {\n    return r"${x:0SIZE$}"\n}\n')
    check(width, 'W', 'SIZE', other=show.replace('0W$', '0SIZE$'))
    check('export c const SAMPLE_OK: i32 = 0\n', 'SAMPLE_OK', 'SAMPLE_DONE', reason='C interface')
    for abi in ('c', 'js'):
        check(f'export {abi} fn tally(n: u32) u32 {{\n    return n\n}}\n', 'tally', 'count', reason='interface')
    # The literal key is the wire name, not a use of the Kova field.
    wire = '''import std::serde
struct Row implements serde::Serialize {
    n: u32 #key("n"),
}
fn get() Row {
    return Row{ n: 2 }
}
'''
    hits = check(wire, 'n:', 'count', 2)
    assert hits[0]['range'] == [2, 4, 2, 5]
    lines = wire.splitlines(keepends=True)
    for hit in hits:
        line, start, _, end = hit['range']
        lines[line] = lines[line][:start] + hit['name'] + lines[line][end:]
    assert ''.join(lines) == wire.replace('n:', 'count:')
    methods = '''interface Source {
    fn (s: Self).read() u8
}
struct Meter implements Source {
    n: u8,
}
fn (m: Meter).read() u8 {
    return m.n
}
fn get(s: Source) u8 {
    return s.read()
}
fn main() u8 {
    let m = Meter{ n: 1 }
    return m.read() + get(m)
}
'''
    other = 'struct Second implements Source {}\nfn (s: Second).read() u8 {\n    return 1\n}\n'
    for needle in ('read()', 'read() u8 {', 'read() +'):
        check(methods, needle, 'measure', 5, other)
    check(methods, 'n:', 'read')
    check(methods, 'read', 'n')
    check(methods, 'Source', 'Reader', 3)
    check(methods, 'Self', 'Reader', reason='Self')
    check(methods, 'n:', 'value', 3)
    check(methods, 'Meter', 'Boxed', 3)
    # A new local name can capture an outer read or a nested local can capture it.
    nested = '''fn add(x: u8) u8 {
    if x > 0 {
        let y: u8 = 1
        return x + y
    }
    return 0
}
'''
    check(nested, 'x:', 'y')
    check(nested, 'y:', 'x')
    alias = 'import std::math as numbers\nfn least() u32 {\n    return numbers::min(1, 2)\n}\n'
    check(alias, 'numbers', 'calc', 2, alias.replace('least', 'lowest'))
    check(alias, 'min', 'low', reason='package')
    check(alias.replace(' as numbers', '').replace('numbers::', 'math::'), 'math', 'calc', reason='alias')
    check(alias, 'least', 'numbers', reason='import')
    check(alias, 'numbers', 'least', reason='function')
    check('import std::ascii as calc\n' + alias, 'numbers', 'calc')
    write(root / 'kova.toml', MANIFEST + '\n[deps]\nhelper = { path = "../helper" }\n')
    dep = root.parent / 'helper'
    write(dep / 'kova.toml', MANIFEST.replace('sample', 'helper'))
    write(dep / MAIN, 'pub interface Source {\n    fn (s: Self).read() u8\n}\npub fn total() {}\n')
    check('import helper\nfn main() {\n    helper::total()\n}\n', 'total', 'sum', reason='package')
    check('import helper\n' + other.replace('implements Source', 'implements helper::Source'),
          'read', 'measure', reason='interface')

    # A standard library checkout is not a collection of standalone files.
    std = root.parent / 'std'
    source = std / 'ascii/ascii.kova'
    write(std / 'kova.toml', '[c]\n')
    write(source, 'pub fn lower() {}\n')
    job = dict(job='rename', target=str(source), query='downcase',
               open=[dict(path=str(source), text=source.read_text())], at=dict(path=str(source), range=[0, 8]))
    out = json.loads(subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(job).encode()))
    assert not out['complete'] and not out['hits'] and 'standard library' in out['reason'], out

    # A dependent sees the edit as a change to its dependency, never as
    # permission to change its own uses. Include unsaved dependent buffers.
    def dependent(text, line, column, new, ok=False):
        job = dict(job='rename', target=str(dep), roots=[str(root)], query=new,
                   open=[dict(path=str(dep / MAIN), text=(dep / MAIN).read_text()),
                         dict(path=str(file), text=text)], at=dict(path=str(dep / MAIN), range=[line, column]))
        out = json.loads(subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(job).encode()))
        assert out['complete'] == ok and bool(out['hits']) == ok and not out['changed'], out
        if not ok:
            assert str(root) in out['reason'], out

    dependent('import helper\nfn main() {\n    helper::total()\n}\n', 3, 8, 'sum')
    dependent('import helper\n' + other.replace('implements Source', 'implements helper::Source'), 1, 17, 'measure')
    dependent('fn total() {}\n', 3, 8, 'sum', True)


def session(root):
    file = root / MAIN
    write(root / 'kova.toml', MANIFEST)
    write(file, 'fn main() {}\n')
    write(root / LIB, 'fn score() u8 {\n    return 3\n}\n')
    text = 'fn main() u8 {\n    debug_print("😀")\n    return score()\n}\n'
    doc = dict(uri=file.as_uri())
    with editor(exe, root, False) as c:
        c.notify('textDocument/didOpen', textDocument=dict(**doc, version=3, text=text))

        def ask(method, **params):
            req = c.request('textDocument/' + method, textDocument=doc, position=dict(line=2, character=12), **params)
            c.pump(20, lambda: req in c.answers)
            return c.answers.pop(req)

        assert ask('prepareRename')['result'] == span([2, 11, 2, 16])
        assert ask('rename', newName='fn')['error']['message']
        assert ask('rename', newName='read_score')['result']['changes'] == {
            file.as_uri(): [dict(range=span([2, 11, 2, 16]), newText='read_score')],
            (root / LIB).as_uri(): [dict(range=span([0, 3, 0, 8]), newText='read_score')],
        }

        (root / LIB).chmod(0o444)
        try:
            assert 'writable' in ask('rename', newName='read_score')['error']['message']
        finally:
            (root / LIB).chmod(0o644)
        req = c.request('textDocument/rename', textDocument=doc, position=dict(line=2, character=12), newName='sum')
        c.notify('textDocument/didChange', textDocument=dict(**doc, version=4), contentChanges=[dict(text=text + '\n')])
        c.pump(20, lambda: req in c.answers)
        assert c.answers[req]['error']['code'] == -32801


if __name__ == '__main__':
    exe = Path(sys.argv[1]).resolve()
    with TemporaryDirectory() as folder:
        base = Path(folder).resolve()
        cases(base / 'cases')
        session(base / 'session')
    print('rename: checked edits and refusals agree')

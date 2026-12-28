"""Written names, incomplete answers, open dependencies and the three editor requests."""
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from client import editor, path
from sessions import MANIFEST, write


def worker(root, file, line, word, *, buffers=None, roots=()):
    opened = {file: file.read_text()} if buffers is None else buffers
    col = opened[file].splitlines()[line].index(word)
    job = dict(job='references', target=str(root), roots=list(map(str, roots)),
               at=dict(path=str(file), range=[line, col]),
               open=[dict(path=str(p), text=t) for p, t in opened.items()])
    return json.loads(subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(job).encode()))


def check(result, expected, complete=True):
    assert not result['changed'] and result['complete'] == complete, result
    found = [(Path(h['path']).name, h['range'][0]) for h in result['hits']]
    assert sorted(found) == sorted(expected), result
    if expected:
        assert result['hits'][0]['declaration'] and found[0] == expected[0], result


def cases(root):
    write(root / 'kova.toml', MANIFEST)
    write(root / 'src/math/math.kova', 'pub const LIMIT: u32 = 10\n')
    file = root / 'src/api.kova'
    write(file, '''import sample::math
import std::math as std_math

interface Source {
    fn (s: Self).read() u32
}

struct Pair implements Source {
    n: u32,
}

fn (p: Pair).read() u32 {
    return p.n
}

fn through(s: Source) u32 {
    return s.read()
}

fn Pair.blank() Pair {
    return Pair{ n: 1 }
}

fn direct() u32 {
    return std_math::min(Pair.blank().read(), math::LIMIT)
}
''')
    for line, word, expected in [(3, 'Source', [3, 4, 7, 15]), (4, 'Self', [3, 4, 7, 15]),
                                 (4, 'read', [4, 16]), (11, 'read', [11, 24]),
                                 (19, 'blank', [19, 24]), (1, 'std_math', [1, 24])]:
        check(worker(root, file, line, word), [('api.kova', n) for n in expected])
    std_math = (Path(__file__).parents[2] / 'lib/std/math/math.kova').read_text().splitlines()
    declared = next(n for n, text in enumerate(std_math) if text.startswith('pub fn min<'))
    check(worker(root, file, 24, 'min'), [('math.kova', declared), ('api.kova', 24)])
    test = root / 'src/api.test.kova'
    write(test, 'test "blank" {\n    let p: Pair = Pair.blank()\n    debug_print(p.n)\n}\n')
    uses = [('api.kova', 19), ('api.kova', 24)]
    check(worker(root, file, 19, 'blank'), uses + [(test.name, 1)])
    moved = test.with_name('moved.test.kova')
    test.rename(moved)
    check(worker(root, file, 19, 'blank'), uses + [(moved.name, 1)])
    moved.unlink()
    check(worker(root, file, 19, 'blank'), uses)
    write(test, 'fn broken( { Pair.blank()\n')
    check(worker(root, file, 19, 'blank'), uses, False)
    test.unlink()
    write(test, 'fn broken() {\n    unknown.blank()\n}\n')
    check(worker(root, file, 19, 'blank'), uses, False)
    test.unlink()
    text = '''struct Crate {
    value: u32,
}
#also_mut
fn (b: Crate).item() u32 in b {
    return b.value
}
fn use_box() u32 {
    var b: Crate = Crate{ value: 2 }
    let n: mut u32 = mut b->item()
    return b.item()
}
'''
    check(worker(root, file, 4, 'item', buffers={file: text}), [(file.name, n) for n in (4, 9, 10)])
    width = root / 'src/width.kova'
    write(width, 'const FORMAT_WIDTH: usize = 6\n')
    text = 'fn show(value: u32) String {\n    return "${value:0FORMAT_WIDTH$}"\n}\n'
    opened = {file: text, width: width.read_text()}
    for origin, line in [(file, 1), (width, 0)]:
        result = worker(root, origin, line, 'FORMAT_WIDTH', buffers=opened)
        check(result, [(width.name, 0), (file.name, 1)])
        assert result['hits'][1]['range'] == [1, 21, 1, 33], result
    write(root / 'src/testdata/fixture.kova', 'fn ignored() { debug_print(FORMAT_WIDTH) }\n')
    write(root / 'cmd/tool/main.kova', 'import sample\nfn main() { debug_print(sample::FORMAT_WIDTH) }\n')
    write(width, 'pub const FORMAT_WIDTH: usize = 6\n')
    hits = worker(root, width, 0, 'FORMAT_WIDTH', buffers={file: text, width: width.read_text()})
    check(hits, [(width.name, 0), ('main.kova', 1), (file.name, 1)])
    assert [Path(h['path']).name for h in hits['hits']] == [width.name, 'main.kova', file.name]
    write(root / 'c.h', '#define LIMIT 2\n')
    text = 'import c\npub const COUNT: u8 = c::LIMIT\n'
    check(worker(root, file, 1, 'LIMIT', buffers={file: text}), [], False)
    for abi in ('c', 'js'):
        text = f'export {abi} fn tally(n: u32) u32 {{\n    return n\n}}\n\nfn call() u32 {{\n    return tally(1)\n}}\n'
        check(worker(root, file, 0, 'tally', buffers={file: text}), [(file.name, 0), (file.name, 5)])
    text = '''import std::serde
struct Row implements serde::Serialize {
    n: u32 #key("n"),
}
fn send(s: mut serde::Serializer) !serde::SerializeError {
    let r: Row = Row{ n: 1 }
    try r.serialize(mut s)
}
'''
    check(worker(root, file, 6, 'serialize', buffers={file: text}), [], False)
    write(root / 'js.js', '/** @returns {number} */\nexport function one() { return 1; }\n')
    text = 'import js\nfn call() f64 {\n    return js::one()\n}\n'
    check(worker(root, file, 2, 'one', buffers={file: text}), [], False)


def projects(base):
    root, dep = base / 'app', base / 'lib'
    write(root / 'kova.toml', MANIFEST + '\n[deps]\nhelper = { path = "../lib" }\n')
    write(dep / 'kova.toml', MANIFEST.replace('sample', 'helper'))
    write(dep / 'src/other.kova', 'pub fn other() {}\n')
    name, use = dep / 'src/new.kova', root / 'src/main.kova'
    write(use, 'fn main() {}\n')
    opened = {name: 'pub fn score() {}\n', use: 'import helper\n\nfn main() {\n    helper::score()\n}\n'}
    for target, file, line, other in [(dep, name, 0, root), (root, use, 3, dep)]:
        check(worker(target, file, line, 'score', buffers=opened, roots=[other]), [(name.name, 0), (use.name, 3)])

    opened[dep / 'kova.toml'] = (dep / 'kova.toml').read_text()
    (dep / 'kova.toml').unlink()
    (dep / 'src/other.kova').unlink()
    (dep / 'src').rmdir()
    check(worker(dep, name, 0, 'score', buffers=opened, roots=[root]), [(name.name, 0), (use.name, 3)])


def session(root):
    file = root / 'src/main.kova'
    write(root / 'kova.toml', MANIFEST)
    write(file, 'fn main() {}\n')
    doc = dict(uri=file.as_uri())
    text = 'fn main() {\n    calculate_score()\n}\n\nfn calculate_score() {}\n'
    with editor(exe, root, False) as c:
        def ask(method, **params):
            req = c.request(method, **params)
            c.pump(20, lambda: req in c.answers)
            return c.answers.pop(req)['result']
        c.notify('textDocument/didOpen', textDocument=dict(**doc, version=1, text=text))
        at = dict(textDocument=doc, position=dict(line=1, character=5))
        for include in (True, False):
            result = ask('textDocument/references', **at, context=dict(includeDeclaration=include))
            assert sorted(r['range']['start']['line'] for r in result) == ([1, 4] if include else [1]), result
        highlights = ask('textDocument/documentHighlight', **at)
        assert [r['range']['start']['line'] for r in highlights] == [1, 4], highlights
        c.notify('textDocument/didChange', textDocument=dict(**doc, version=2), contentChanges=[dict(text=text + 'fn unfinished(')])
        hit, = ask('workspace/symbol', query='CaSc')
        assert hit['name'] == 'calculate_score' and path(hit['location']['uri']) == file, hit
        req = c.request('textDocument/references', **at)
        c.notify('$/cancelRequest', id=req)
        c.pump(10, lambda: req in c.answers)
        assert c.answers[req]['error']['code'] == -32800
        # An editor without watchers may not report a changed binding on disk.
        other = root / 'src/other.kova'
        write(other, 'fn calculate_score() {}\n')
        c.notify('textDocument/didChange', textDocument=dict(**doc, version=3),
                 contentChanges=[dict(text=text.split('\n\n')[0] + '\n')])
        assert len(ask('textDocument/documentHighlight', **at)) == 1
        other.unlink()
        assert ask('textDocument/documentHighlight', **at) is None


if __name__ == '__main__':
    exe = Path(sys.argv[1]).resolve()
    with TemporaryDirectory() as folder:
        base = Path(folder).resolve()
        cases(base / 'cases')
        projects(base)
        session(base / 'session')
    print('references, highlights and workspace symbols agree')

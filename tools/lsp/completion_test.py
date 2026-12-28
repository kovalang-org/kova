"""Check complete, unfiltered lists and the edits an editor would apply."""
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

from client import editor
from sessions import MAIN, MANIFEST, Session, write


SOURCE = '''import std::ascii

struct Cell {
    // A value.
    value: u8,
}

// Read this cell.
fn (b: Cell).get() u8 {
    return b.value
}

// Update this cell.
fn (b: mut Cell)->set(x: u8, y: mut Cell) {
    b.value = x
    y.value = x
}

enum Color { Red, Green }
const LIMIT: u8 = 4
fn f(x: u8, y: u8) u8 { return x + y }
fn example(i: u8, b: Cell, s: String, c: Color) u8 {
    var a: Cell = Cell{ value: 3 }
    STATEMENT
}
'''

SCOPE = 'a c s b i f example LIMIT Cell Color ascii'
ASCII = 'lower upper equal_ignore_case is_digit is_hex_digit is_valid is_letter is_space'
LISTS = {
    'a.|': 'value get set',
    'a.s|': 'value get set',
    'a.se|t': 'value get set',
    'a.get|()': 'value get set',
    'a.|get()': 'value get set',
    'a->|': 'set',
    'a->s|': 'set',
    'a->se|t(1, mut a)': 'set',
    'b.|': 'value get set',
    'b.g|': 'value get set',
    'b->|': '',
    'let t = a\n    t.|': 'value get set',
    'var t = a\n    t.|': 'value get set',
    'return (a).|': 'value get set',
    'return f(a.|, 1)': 'value get set',
    'return f(1, b.|)': 'value get set',
    'missing()\n    a.|': 'value get set',
    'debug_print("🍋")\n    a.|': 'value get set',
    'ascii::|': ASCII,
    'ascii::i|': ASCII,
    'ascii::is_d|igit(3)': ASCII,
    'Color.|': 'Red Green',
    'Color.G|': 'Red Green',
    'match c { | }': 'Color.Red Color.Green',
    'match c { Color.Red => return 1\n Color.| => return 2 }': 'Green',
    'match c { Color.| => return 1 }': 'Red Green',
    'match c { Color.R|ed => return 1 }': 'Red Green',
    'let t: Color = R|': 'a c s b i Color.Red Color.Green f example LIMIT Cell Color ascii',
    'return m|': SCOPE,
    'return ma|': SCOPE,
    'return L|IMIT': SCOPE,
    'return i|': None,
    'return 1.|': None,
    'return i >|': None,
    'let n:|': None,
    'var z = b\n    a->set(1, mut z|)': 'z',
    'let n = i\n    return n|': None,
    'let n = i\n    return n| + 1': 'n ' + SCOPE,
    'match c { Color.Red =>|\n _ => return 3 }': SCOPE,
    'unknown.|': None,
    'unknown::|': None,
    '// a.|': None,
    'debug_print("a.|")': None,
    'debug_print("a.|': None,
}


def at(statement, source=SOURCE):
    before, after = source.replace('STATEMENT', statement).split('|')
    return before + after, [before.count('\n'), len(before.split('\n')[-1].encode('utf-16-le')) // 2]


def exercise(session):
    c = session.client
    session.open(MAIN)

    def ask(statement, method='completion', extra='', source=SOURCE):
        text, (line, col) = at(statement, source)
        text += extra
        session.edit(MAIN, text)
        req = c.request('textDocument/' + method, textDocument=session.doc(MAIN),
                        position=dict(line=line, character=col))
        c.pump(30, lambda: req in c.answers)
        return c.answers.pop(req)['result']

    take = '\nfn take(word: own String) String { return word }\n'
    for suffix in ('.|', '.l|', '.le|n()'):
        assert ask('let x = s.clone()\n    let y = take(own x)\n    x' + suffix, extra=take) is None
    # A moved local must not expose a shadowed function of the same name.
    reply = ask('let f = s.clone()\n    let y = take(own f)\n    return f|', extra=take)
    assert 'f' not in [i['label'] for i in reply['items']]
    for call in ('let y = take(own s|)', 'xs->push(own t|)'):
        line = 'var xs = List<String>.new()\n    let t = s.clone()\n    ' + call
        values = [i['label'] for i in ask(line, extra=take)['items']]
        assert values == (['t'] if call.startswith('xs') else ['t', 'xs']), values
    # An exact local at the end of a line must not eat Enter. Re-query
    # a growing prefix so the editor can dismiss the list at that point.
    assert ask('let width = i\n    return wi|')['isIncomplete']
    assert ask('let width = i\n    return width|') is None
    assert not ask('let width = i\n    return wi|dth')['isIncomplete']
    for statement, expected in LISTS.items():
        reply = ask(statement)
        if expected is None:
            assert reply is None, (statement, reply)
            continue
        assert reply and not reply['isIncomplete'], (statement, reply)
        items = reply['items']
        if expected.endswith(' ascii'):
            scoped = len(expected.split())
            assert all('additionalTextEdits' in i for i in items[scoped:])
            items = items[:scoped]
        assert [i['label'] for i in items] == expected.split(), (statement, [i['label'] for i in items])
        if statement == 'a.se|t':
            field, get, put = items
            assert field['documentation'] == 'A value.'
            assert get['documentation'] == 'Read this cell.'
            assert put['detail'] == 'fn (b: mut Cell)->set(x: u8, y: mut Cell)'
            assert put['insertTextFormat'] == 2
            assert put['textEdit']['newText'] == 'set(${1:x}, mut ${2:y})'
            dot, = put['additionalTextEdits']
            assert dot['newText'] == '->'
            assert dot['range']['end'] == put['textEdit']['range']['start']
            assert put['textEdit']['range']['end']['character'] == 9
        if statement == 'a.|get()':
            assert items[1]['textEdit']['newText'] == 'get'
        if statement.startswith('a->'):
            assert 'additionalTextEdits' not in items[0]

    for statement, active in [('f(|', 0), ('f(1, |', 1), ('f(1, |2)', 1),
                              ('f(f(1, 2), |3)', 1), ('f(f(1, |2), 3)', 1),
                              ('f(1, 2, |', None), ('a->set(1, |mut a)', 1)]:
        reply = ask(statement, 'signatureHelp')
        assert reply and reply.get('activeParameter') == active, (statement, reply)
        sig, = reply['signatures']
        labels = ['x: u8', 'y: mut Cell' if statement.startswith('a') else 'y: u8']
        assert [p['label'] for p in sig['parameters']] == labels, sig
        assert all(p in sig['label'] for p in labels), sig
    assert ask('f(unknown(|), 2)', 'signatureHelp') is None
    color = '\nfn paint(i: u8, color: Color) {}\n'
    for call in ('paint(1, |', 'paint(f(1, 2), |)'):
        reply = ask(call, extra=color)
        assert [i['label'] for i in reply['items'] if i['kind'] == 20] == ['Color.Red', 'Color.Green'], call
    pair = '\nstruct Pair { left: String, right: String }\nfn take(x: own String) {}\n'
    moved = ask('var p = Pair{ left: s.clone(), right: s.clone() }\n    take(own p.left)\n    p.|', extra=pair)
    assert [i['label'] for i in moved['items']] == ['right'], moved
    string = {i['label']: i for i in ask('s.|')['items']}
    assert 'bytes' in string['len']['documentation']
    assert list(string).index('starts_with') < list(string).index('serialize')
    assert 's: mut String' in string['append']['detail']
    xs = ask('let xs = List<u8>.new()\n    xs.|')['items']
    push = next(i for i in xs if i['label'] == 'push')
    assert 'var xs' in push['detail'] and push['additionalTextEdits'][0]['newText'] == '->'
    assert all('var xs' in i['detail'] for i in xs[xs.index(push):])
    assert push['textEdit']['newText'] == 'push(${1:x})'
    for kind, mode in [('Cell', ''), ('String', 'own ')]:
        xs = ask(f'var xs = List<{kind}>.new()\n    xs->|')['items']
        assert next(i for i in xs if i['label'] == 'push')['textEdit']['newText'] == 'push(' + mode + '${1:x})'
    alias = SOURCE.replace('std::ascii', 'std::ascii as asc')
    assert [i['label'] for i in ask('asc::|', source=alias)['items']] == ASCII.split()
    assert ask('ascii::|', source=alias) is None
    for marked in ('std::asc|ii as asc', 'std::ascii as as|c'):
        assert ask('return i', source=SOURCE.replace('std::ascii', marked)) is None
    assert ask('ascii::is_digit(|)', 'signatureHelp')['activeParameter'] == 0
    for name in ('String.over', 'String.from', 's.bytes', 's.len', 's.clone'):
        reply = ask(f'f(1, {name}(|', 'signatureHelp')
        assert reply and name.split('.')[1] + '(' in reply['signatures'][0]['label'], (name, reply)
        assert reply.get('activeParameter') == (0 if name.startswith('String') else None)

    assert 'cwd' in [i['label'] for i in ask('let fs: u8 = 1\n    fs::|')['items']]
    assert all(i['kind'] != 9 or i['label'] != 'fs' for i in ask('let fs: u8 = 1\n    return f|')['items'])
    session.unchanged()


def imports(exe, root):
    files = {
        'kova.toml': MANIFEST + '\n[deps]\nother = { path = "./other" }\n',
        MAIN: 'pub fn one() u8 {\n    return 1\n}\n',
        'src/beta/b.kova': 'pub fn two() u8 {\n    return 2\n}\n\nfn hidden() {}\n',
        'src/ascii/a.kova': 'pub fn two() u8 {\n    return 2\n}\n',
        'src/back/b.kova': 'import sample\n\npub fn back() u8 {\n    return sample::one()\n}\n',
        'src/ring/r.kova': 'import sample::back\n\npub fn ring() u8 {\n    return back::back()\n}\n',
        'other/kova.toml': 'name = "other"\nversion = "1.0.0"\npublic = ["extra"]\n\n[deps]\nleaf = { path = "../leaf" }\n',
        'other/src/a.kova': 'pub fn four() u8 {\n    return 4\n}\n',
        'other/src/extra/e.kova': 'pub fn five() u8 {\n    return 5\n}\n',
        'other/src/internal/i.kova': 'pub fn secret() {}\n',
        'leaf/kova.toml': 'name = "leaf"\nversion = "1.0.0"\n',
        'leaf/src/l.kova': 'pub fn six() u8 {\n    return 6\n}\n',
        'cmd/demo/main.kova': 'fn main() {}\n',
    }
    for name, text in files.items():
        write(root / name, text)
    with editor(exe, root, True) as client:
        session = Session(client, exe, files)
        session.open(MAIN)
        client.pump(30, lambda: MAIN in client.shown)

        def ask(expr, before='', name=MAIN):
            text, (line, col) = at(expr, before + 'pub fn one() u8 {\n    return STATEMENT\n}\n')
            session.edit(name, text)
            req = client.request('textDocument/completion', textDocument=session.doc(name),
                                 position=dict(line=line, character=col))
            client.pump(30, lambda: req in client.answers)
            return (client.answers.pop(req)['result'] or {}).get('items', [])

        def take(item):
            change, = item['additionalTextEdits']
            text = session.opened[MAIN]
            for edit in (item['textEdit'], change):
                start, end = (edit['range'][key] for key in ('start', 'end'))
                assert start['line'] == end['line']
                line = sum(map(len, text.splitlines(True)[:start['line']]))
                text = text[:line + start['character']] + edit['newText'] + text[line + end['character']:]
            return text

        items = ask('f|')
        assert items[0]['label'] == 'one' and all('additionalTextEdits' in i for i in items[1:])
        labels = {i['label'] for i in items}
        assert {'fs', 'beta', 'other', 'extra'} <= labels, labels
        assert not {'sample', 'back', 'ring', 'leaf', 'internal', 'os', 'browser', 'hidden', 'two'} & labels
        for name in ('back', 'ring', 'leaf', 'internal', 'os', 'browser', 'sample'):
            assert not ask(name + '::|'), name
        assert [i['label'] for i in ask('other::|')] == ['four']
        assert [i['label'] for i in ask('extra::|')] == ['five']
        assert 'cwd' in [i['label'] for i in ask('fs::|', 'fn fs() {}\n\n')]
        assert not ask('fs::|', 'import std::fs as\n\n')
        assert not ask('std::fs::|')
        assert {i['detail'] for i in items if i['label'] == 'ascii'} == {
            'import std::ascii', 'import sample::ascii'}
        choices = ask('ascii::|')
        assert {i['label'] for i in choices} == set(ASCII.split()) | {'two'}
        assert all(i['detail'].endswith('import sample::ascii' if i['label'] == 'two' else 'import std::ascii')
                   for i in choices)
        for before in ('', 'import std\n\n'):
            std = {i['label'] for i in ask('std::|', before)}
            assert 'Io' in std and not std & {'List', 'Map', 'Set', 'Slice', 'Capability'}
        two, = ask('beta::two() + beta::t|wo()', '// Licence\r\n\r\n')
        assert take(two).startswith('// Licence\r\n\r\nimport sample::beta\r\n\r\n')
        two, = ask('beta::|', 'import other\n// ASCII\nimport std::ascii\n\n')
        assert take(two).startswith('import other\nimport sample::beta\n// ASCII\nimport std::ascii\n')
        assert not ask('fs::|', 'import missing::fs\n\n')
        bound = ask('fs::|', 'import std::ascii as fs\n\n')
        assert [i['label'] for i in bound] == ASCII.split()
        assert all('additionalTextEdits' not in i for i in bound)
        fs = next(i for i in items if i['label'] == 'fs')
        assert fs['kind'] == 9 and fs['detail'] == 'import std::fs'
        assert fs['sortText'] > items[0]['sortText']
        cwd = next(i for i in ask('fs::|') if i['label'] == 'cwd')
        assert cwd['additionalTextEdits'] == fs['additionalTextEdits']
        assert cwd['detail'].endswith('import std::fs')
        two, = ask('beta::|', '// Header\n\n')
        assert take(two) == '// Header\n\nimport sample::beta\n\npub fn one() u8 {\n    return beta::two()\n}\n'
        before = 'import other\nimport std::ascii\n\n'
        expr = 'b|ad::two() + other::four() + u8(ascii::is_digit(1))'
        item = next(i for i in ask(expr, before) if i['label'] == 'beta')
        taken = take(item)
        assert taken.startswith('import other\nimport sample::beta\nimport std::ascii\n\n')
        # Opening a file can break a cycle that still exists on disk.
        session.open('src/back/b.kova')
        session.edit('src/back/b.kova', 'pub fn back() u8 {\n    return 1\n}\n')
        assert [i['label'] for i in ask('ring::|')] == ['ring']
        session.edit('src/back/b.kova', files['src/back/b.kova'])
        assert not ask('ring::|')
        session.open('cmd/demo/main.kova')
        assert not ask('beta::|', name='cmd/demo/main.kova')
        session.unchanged()
    write(root / MAIN, taken)
    subprocess.run([exe, 'check', str(root)], check=True, capture_output=True)
    assert (root / MAIN).read_text() == taken


def invariance(exe, root):
    # The editor's first, successful check writes the index. Feed the same edit
    # to each warm store, once with an observation and once without one.
    file = root / MAIN
    path = str(file)
    good = '''struct Point {
    value: u8,
}

fn main() u8 {
    let p: Point = Point{ value: score() }
    return p.value
}
'''
    write(file, good)
    write(root / 'src/b.kova', 'fn score() u8 { return 3 }\n')

    # A cursor in a different tab is not a request for that tab's name rows.
    second = str(root / 'src/b.kova')
    job = dict(job='check', target=str(root), names=True, names_of=[second],
               open=[dict(path=path, text=good), dict(path=second, text=Path(second).read_text())])

    def run():
        return json.loads(subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(job).encode()))

    plain = run()
    job['cursor'] = dict(path=path, position=[6, 13])
    observed = run()
    assert observed['cursor']['completion']['items'][0]['label'] == 'value'
    assert observed['names'] == plain['names']

    def check(index, text, observe, names):
        request = dict(job='check', names=names, target=str(root), open=[dict(path=path, text=text)])
        if observe:
            request['cursor'] = dict(path=path, position=[6, 13])
        env = dict(os.environ, KOVA_INTERNAL_INDEX_DIR=str(index), KOVA_INTERNAL_REUSE_MIN='0')
        output = subprocess.check_output([exe, '--internal-lsp-worker'], env=env,
                                         input=json.dumps(request).encode())
        answer = json.loads(output)
        cursor = answer.pop('cursor', None)
        assert answer['checked'] and bool(answer['names']) == names, answer
        if observe:
            assert [i['label'] for i in cursor['completion']['items']] == ['value']
        return answer, {p.relative_to(index): p.read_bytes() for p in index.rglob('*') if p.is_file()}

    for names in (False, True):
        for text in (good, good.replace('score()', 'score() + 1'), good.replace('p.value', 'p.'), good.replace('p.value', 'p.missing')):
            plain = check(root / f'plain{names}', text, False, names)
            asked = check(root / f'asked{names}', text, True, names)
            assert asked[0] == plain[0], (asked[0], plain[0])
            assert asked[1] and asked[1] == plain[1], 'cursor changed index bytes'
            assert asked[0]['index']['written' if text == good else 'found']


if __name__ == '__main__':
    exe = Path(sys.argv[1]).resolve()
    with TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        os.environ['XDG_CACHE_HOME'] = str(root / 'cache')
        files = {MAIN: at('return i|')[0], 'kova.toml': MANIFEST}
        for name, text in files.items():
            write(root / name, text)
        with editor(exe, root, True, completion=dict(completionItem=dict(snippetSupport=True))) as client:
            exercise(Session(client, exe, files))
        invariance(exe, root)
        # Also exercise the cursor on a slice while the editor asks for types.
        os.environ['KOVA_INTERNAL_REUSE_MIN'] = '0'
        imports(exe, root / 'imports')
        print(f'{len(LISTS)} completion sites, imports, enum arguments, signatures and index comparisons passed')

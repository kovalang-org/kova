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

    session.unchanged()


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
        print(f'{len(LISTS)} completion sites, enum arguments, signatures and index comparisons passed')

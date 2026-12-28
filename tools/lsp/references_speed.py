"""Cold/warm reference and outline queries and an edit during a running search."""
from pathlib import Path
from tempfile import TemporaryDirectory
from time import monotonic
import json
import os
import subprocess
import sys

from client import editor
from sessions import MAIN, MANIFEST, write


SOURCE = '''pub struct Meter {
    pub n: u8,
}

pub fn (m: Meter).len() u8 {
    return m.n
}

pub fn rare_score() u8 {
    return 7
}

fn main() u8 {
    return rare_score()
}
'''


def populate(root, lines):
    write(root / 'kova.toml', MANIFEST)
    write(root / MAIN, SOURCE)
    body = ''.join(f'    if x == {i} {{\n        return {i + 1}\n    }}\n' for i in range(8))
    count = SOURCE.count('\n')
    i = 0
    while count < lines:
        text = f'// Module {i}\nimport sample\n'
        for j in range(32):
            value = 'm.len()' if j % 4 == 0 else 'm.n'
            text += f'\npub fn step_{j}(m: sample::Meter) u8 {{\n    let x: u8 = {value}\n{body}    return x\n}}\n'
        write(root / f'src/group_{i}/steps.kova', text)
        count += text.count('\n')
        i += 1
    print('lines', count, 'files', i + 1, flush=True)


def jobs(exe, root, cache, compiler=False):
    file = root / ('src/tidy.kova' if compiler else MAIN)
    text = file.read_text()
    name = 'written_at' if compiler else 'rare_score'
    before, sep, _ = text.partition('fn ' + name + '(')
    assert sep
    point = [before.count('\n'), len(before.rsplit('\n', 1)[-1]) + 3]
    edited = '->tidy(' if compiler else sep
    body = text.index('{\n', text.index(edited)) + 2
    buffer = dict(path=str(file), text=text)
    request = dict(job='check', target=str(root), open=[buffer])
    for label in ['cold', 'warm', 'edit', 'references', 'repeat', 'rename']:
        if label == 'edit':
            buffer['text'] = text[:body] + '    // edit\n' + text[body:]
        if label == 'references':
            request.update(job=label, at=dict(path=str(file), range=point))
        if label == 'rename':
            request.update(job=label, query=name + '_new')
        cmd = [exe, '--internal-lsp-worker']
        if '--perf' in sys.argv:
            cmd = ['perf', 'stat', '--no-big-num', '-e', 'instructions:u', '--',
                   '/usr/bin/time', '-f', 'rss %M', *cmd]
        start = monotonic()
        result = subprocess.run(cmd, input=json.dumps(request).encode(), capture_output=True,
                                env=dict(os.environ, XDG_CACHE_HOME=str(cache), LC_ALL='C'), check=True)
        ms = 1000 * (monotonic() - start)
        if result.stderr:
            print(result.stderr.decode(), end='', flush=True)
        answer = json.loads(result.stdout)
        print(label, round(ms), 'ms', answer.get('index', len(answer.get('hits', []))), flush=True)
        if request['job'] == 'check':
            assert answer['checked'] and all(e['warning'] for e in answer['errors']), str(answer)[:500]
            assert answer['index']['written' if label == 'cold' else 'found']
        else:
            assert answer['complete'] and len(answer['hits']) == (3 if compiler else 2), answer


def measure(exe, root, cache, rename):
    file = root / MAIN
    buffer = dict(path=str(file), text=SOURCE)
    for name, point in [('rare_score', [8, 7]), ('len', [4, 18]), ('symbols', None)]:
        if rename and not point:
            return
        job = dict(job='symbols', query='rrscr', target=str(root), open=[buffer])
        if point:
            job.update(job='rename' if rename else 'references', at=dict(path=str(file), range=point))
        for _ in range(2):
            start = monotonic()
            out = subprocess.check_output([exe, '--internal-lsp-worker'], input=json.dumps(job).encode(),
                                          env=dict(os.environ, XDG_CACHE_HOME=str(cache / name)))
            result = json.loads(out)
            print(name, round(1000 * (monotonic() - start)), 'ms', len(result['hits']), result['reason'], flush=True)
            assert result['hits'] and result['complete']
    os.environ['XDG_CACHE_HOME'] = str(cache / 'len')
    with editor(exe, root, True) as c:
        doc = dict(uri=file.as_uri())
        c.notify('textDocument/didOpen', textDocument=dict(**doc, version=1, text=SOURCE))
        c.pump(180, lambda: MAIN in c.shown)
        assert not c.shown[MAIN], c.shown[MAIN]
        req = c.request('textDocument/references', textDocument=doc, position=dict(line=4, character=18))
        c.pump(.01)
        start = monotonic()
        c.notify('textDocument/didChange', textDocument=dict(**doc, version=2),
                 contentChanges=[dict(text=SOURCE.replace('fn rare_score', 'fn rare_scores'))])
        c.pump(180, lambda: c.shown[MAIN] and req in c.answers)
        print('edit to error', round(1000 * (monotonic() - start)), 'ms', c.answers[req].get('error'), flush=True)


if __name__ == '__main__':
    exe = Path(sys.argv[1]).resolve()
    if '--rename' not in sys.argv and '--search' not in sys.argv:
        with TemporaryDirectory() as tmp:
            jobs(exe, Path(__file__).resolve().parents[2], Path(tmp), compiler=True)
            for lines in (535000, 5000000):
                base = Path(tmp).resolve() / str(lines)
                populate(base / 'sample', lines)
                jobs(exe, base / 'sample', base / 'cache')
        sys.exit()
    rename = '--rename' in sys.argv
    sizes = (32000, 535000) if rename else (32000, 535000, 4800000)
    for lines in sizes:
        with TemporaryDirectory() as tmp:
            base = Path(tmp).resolve()
            populate(base / 'sample', lines)
            measure(exe, base / 'sample', base / 'cache', rename)

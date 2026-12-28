#!/usr/bin/env python3
"""Exercise the stdio server with a worker that can stall or die.

Run server_test.py KOVA [--typing] on POSIX. The longer test types through
30 seconds of one-second checks, changing one file while another has errors.
"""
import json
import os
from pathlib import Path
from queue import Queue
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Thread
from time import monotonic, sleep


def worker():
    if os.getenv('WRITE_FIRST'):
        sys.stderr.write('!' * 2000000)
    job = json.load(sys.stdin)
    root = Path(job['target'])
    texts = {Path(d['path']).name: d['text'] for d in job['open']}
    text = texts.get('a.kova', '')
    if text in ('disk', 'disk-wait'):
        job['open'].append(dict(path=str(root / 'src' / 'nested' / 'src' / 'lib.kova')))
    if text == 'missing':
        print(json.dumps(dict(checked=False, reason='Not cached', missing_dependency=True, errors=[])))
        return
    if text.startswith('large'):
        text = 'large'
    if text == 'settings':
        text = job['platform']
    if text == 'target':
        text = job['target']
    if text == 'crash':
        sys.exit(3)
    if text == 'garbage':
        print('not JSON')
        return
    if text in ('blocked', 'disk-wait') or (job['job'] == 'format' and root.is_dir()):
        (root / 'started').write_text(str(os.getpid()))
        while not (root / 'release').exists():
            sleep(.01)
    if text.startswith('typing'):
        sleep(1)
    if job['job'] == 'format':
        print(json.dumps(dict(text='top\nformatted\nbottom\n' if text.startswith('top') else 'formatted')))
        return
    errors = []
    for d in job['open']:
        edit = dict(path=d['path'], range=[0, 0, 0, 1], text='x')
        errors.append(dict(path=d['path'], range=edit['range'], name='example',
                           message=text, warning=False, fix='Replace it', edits=[edit], related=[]))
    if text == 'reversed':
        errors[0]['range'] = [0, 3, 0, 1]
    if text == 'blocked':
        errors[-1]['related'] = [dict(path=str(root / 'src/a.kova'), range=[0, 0, 0, 1], message='here')]
    print(json.dumps(dict(checked=True, errors=errors)))


def receive(pipe, queue, limit):
    while header := pipe.readline():
        length = int(header.split(b':')[1])
        assert pipe.readline() == b'\r\n'
        queue.put(json.loads(pipe.read(length)))
        limit -= 1
        if limit == 0:
            return
    queue.put(None)


def run(exe, root, mode):
    env = dict(os.environ, WRITE_FIRST='1' if mode == 'wire' else '',
               KOVA_INTERNAL_LSP_WORKER=str(Path(__file__).resolve()))
    proc = subprocess.Popen([exe, 'lsp'], stdin=-1, stdout=-1, env=env)
    messages = Queue()
    # Stop after initialization and opening both files to simulate a lost reader.
    limit = 5 if mode in ('disconnect', 'backpressure', 'death') else 0
    Thread(target=receive, args=(proc.stdout, messages, limit), daemon=True).start()
    a, b = [(root / 'src' / f'{name}.kova').as_uri() for name in 'ab']
    started, release = root / 'started', root / 'release'

    def send(method, **data):
        frame(json.dumps(dict(jsonrpc='2.0', method=method, **data)).encode())

    def frame(body):
        proc.stdin.write(b'Content-Length: %d\r\n\r\n' % len(body) + body)
        proc.stdin.flush()

    def read():
        msg = messages.get(timeout=6)
        assert msg is not None, proc.poll()
        return msg

    def diagnostics():
        msg = read()
        assert msg.get('method') == 'textDocument/publishDiagnostics', msg
        return msg['params']

    def change(text):
        nonlocal version
        version += 1
        send('textDocument/didChange', params=dict(textDocument=dict(uri=a, version=version),
                                                   contentChanges=[dict(text=text)]))

    def wait_worker():
        deadline = monotonic() + 5
        while not started.exists() or not started.stat().st_size:
            assert monotonic() < deadline, proc.poll()
            sleep(.01)
        return int(started.read_text())

    def opened(uri, text):
        send('textDocument/didOpen', params=dict(textDocument=dict(uri=uri, text=text, version=1)))

    version = 1
    try:
        send('before', id='early')
        assert read()['error']['code'] == -32002
        caps = dict(workspace=dict(workspaceEdit=dict(documentChanges=True), configuration=mode == 'settings'))
        if mode != 'legacy':
            caps['textDocument'] = dict(codeAction=dict(codeActionLiteralSupport=dict(
                codeActionKind=dict(valueSet=['quickfix']))), publishDiagnostics=dict(relatedInformation=True))
        send('initialize', id=0, params=dict(capabilities=caps))
        assert read()['result']['capabilities']['codeActionProvider']
        send('initialized')
        if mode == 'refresh':
            opened(a, 'disk-wait')
            wait_worker()
            # A request without watchers marks a new disk snapshot. Only the
            # open file can still use the first check's positions.
            send('textDocument/formatting', id=1, params=dict(textDocument=dict(uri=a)))
            send('unknown', id=2)
            assert read()['id'] == 2
            release.touch()
            assert diagnostics()['uri'] == a
            assert {diagnostics()['uri'], diagnostics()['uri']} == {a, (root / 'src/nested/src/lib.kova').as_uri()}
            assert read()['id'] == 1
            return
        if mode == 'filter':
            opened(a, 'ok')
            diagnostics()
            pos = dict(line=0, character=0)
            send('textDocument/codeAction', id=1, params=dict(textDocument=dict(uri=a),
                 range=dict(start=pos, end=pos), context=dict(only=['source'], diagnostics=[])))
            assert read()['result'] == []
            assert diagnostics()['uri'] == a  # Any request refreshes without file watching.
            return
        if mode == 'reopen':
            opened(a, 'blocked')
            wait_worker()
            send('textDocument/formatting', id=1, params=dict(textDocument=dict(uri=a)))
            send('textDocument/didClose', params=dict(textDocument=dict(uri=a)))
            assert read()['error']['code'] == -32800
            opened(a, 'reopened')  # Same version, different lifetime.
            send('unknown', id=2)
            assert read()['id'] == 2
            release.touch()
            assert diagnostics()['diagnostics'][0]['message'].startswith('reopened')
            return
        if mode == 'cancel':
            opened(a, 'ok')
            diagnostics()
            send('textDocument/formatting', id='running', params=dict(textDocument=dict(uri=a)))
            diagnostics()
            wait_worker()
            send('$/cancelRequest', params=dict(id='running'))
            assert read()['error']['code'] == -32800
            # A cancelled formatter mustn't block the next check forever.
            send('textDocument/didSave', params=dict(textDocument=dict(uri=a)))
            assert diagnostics()['uri'] == a
            send('unknown', id='running')
            assert read()['error']['code'] == -32601
            return
        if mode == 'legacy':
            opened(a, 'missing')
            pos = dict(line=0, character=0)
            send('textDocument/codeAction', id=1, params=dict(textDocument=dict(uri=a), range=dict(start=pos, end=pos)))
            while 'id' not in (msg := read()):
                pass
            assert msg['result'][0]['command'] == 'kova.fetchDependencies'
            return
        if mode == 'fixture':
            a = (root / 'src/testdata/input.kova').as_uri()
            release.touch()
            opened(a, 'broken')
            change('still broken')
            pos = dict(line=0, character=0)
            send('textDocument/codeAction', id=1, params=dict(textDocument=dict(uri=a), range=dict(start=pos, end=pos)))
            assert read()['result'] == []
            send('textDocument/formatting', id=2, params=dict(textDocument=dict(uri=a)))
            assert read()['result'][0]['newText'] == 'formatted'
            return
        if mode == 'settings':
            old = read()['id']
            send('workspace/didChangeConfiguration', params=dict(settings={}))
            new = read()['id']
            assert old != new
            for key, target in [(new, 'linux-arm64'), (old, 'linux-x86_64')]:
                frame(json.dumps(dict(jsonrpc='2.0', id=key, result=[dict(target=target)])).encode())
            opened(a, 'settings')
            assert diagnostics()['diagnostics'][0]['message'].startswith('linux-arm64')
            return
        if mode == 'nested':
            nested = root / 'src/nested'
            nested.mkdir()
            (nested / 'kova.toml').touch()
            opened((nested / 'src/lib.kova').as_uri(), 'open')
            diagnostics()
            # A parent check can also see the child on disk, not its open text.
            opened(a, 'disk')
            assert diagnostics()['uri'] == a
            send('unknown', id=9)
            assert read()['id'] == 9
            return
        if mode == 'invalid':
            opened(a, 'valid')
            diagnostics()
            change(None)
            send('textDocument/didSave', params=dict(textDocument=dict(uri=a)))
            assert diagnostics()['diagnostics'][0]['message'].startswith('valid')
            return
        if mode == 'wire':
            send('$/trace')
            send('$/unknown', id=1)
            assert read()['error']['code'] == -32601
            send('textDocument/formatting', id=2, params=dict(textDocument=dict(uri='untitled:1')))
            assert read()['result'] is None
            for n in (1, 3, 10000000, -1):
                proc.stdin.write(b'Content-Length: %d\r\n\r\n{}' % n)
                send('unknown', id=3)
                assert read()['error']['code'] in (-32700, -32600)
                assert read()['id'] == 3, n
            # An apparent header inside the text is ordinary source.
            opened(a, 'large' + 'x' * 3000000 + '}Content-Length: 42')
            assert diagnostics()['diagnostics'][0]['message'].startswith('large')
            return
        if mode == 'missing':
            opened(a, 'missing')
            assert read()['method'] == 'window/logMessage'
            assert diagnostics()['diagnostics'][0]['code'] == 'missing-dependency'
            return
        if mode == 'format':
            opened(a, 'top\nunformatted\nbottom\n')
            diagnostics()
            release.touch()
            send('textDocument/formatting', id=2, params=dict(textDocument=dict(uri=a)))
            diagnostics()
            assert read()['result'] == [dict(newText='formatted\n', range=dict(
                start=dict(line=1, character=0), end=dict(line=2, character=0)))]
            return
        if mode == 'switch':
            other = (root / 'other.kova').as_uri()
            opened(a, 'old')
            diagnostics()
            opened(other, 'old')
            diagnostics()
            change('held')
            assert not diagnostics()['diagnostics']
            send('textDocument/didChange', params=dict(textDocument=dict(uri=other, version=2),
                                                       contentChanges=[dict(text='edited')]))
            send('unknown', id=3)
            assert diagnostics()['diagnostics'][0]['message'].startswith('held')
            assert read()['id'] == 3
            return
        if mode == 'move':
            opened(a, 'old')
            diagnostics()
            (root / 'kova.toml').unlink()
            # The new target crashes. It mustn't inherit the old target's error.
            change('crash')
            send('workspace/didChangeWatchedFiles', params=dict(changes=[]))
            assert diagnostics()['diagnostics'] == []
            return
        if mode == 'manifest':
            manifest = (root / 'kova.toml').as_uri()
            (root / 'kova.toml').unlink()
            for uri in [a, manifest]:
                send('textDocument/didOpen', params=dict(textDocument=dict(uri=uri, text='target', version=1)))
                expected = root / 'src/a.kova' if uri == a else root
                if uri == manifest:
                    assert diagnostics()['diagnostics'] == []
                for _ in range(1 if uri == a else 2):
                    assert diagnostics()['diagnostics'][0]['message'].splitlines()[0] == str(expected)
            send('textDocument/didClose', params=dict(textDocument=dict(uri=manifest)))
            rows = [diagnostics() for _ in range(3)]
            assert any(d['uri'] == a and d['diagnostics'] and d['diagnostics'][0]['message'].startswith(str(root / 'src/a.kova'))
                       for d in rows)
            return
        for uri in [a, b]:
            send('textDocument/didOpen', params=dict(textDocument=dict(uri=uri, text='ok', version=1)))
            for _ in range(1 if uri == a else 2):
                diagnostics()
        if mode == 'typing':
            start = monotonic()
            times = [start]
            while monotonic() < start + 30:
                change(f'typing {version}')
                sleep(.05)
                while not messages.empty():
                    d = diagnostics()
                    assert d['uri'] == b and d['diagnostics']
                    times.append(monotonic())
            gaps = [y - x for x, y in zip(times, times[1:] + [monotonic()])]
            print(f'{len(times)-1} publications, longest gap {max(gaps):.2f}s')
            assert max(gaps) < 2.5
        else:
            change('blocked')
            pid = wait_worker()
            if mode in ('exit', 'eof', 'disconnect', 'backpressure', 'death', 'terminate'):
                if mode == 'terminate':
                    proc.terminate()
                    proc.wait(timeout=4)
                elif mode == 'backpressure':
                    send('unknown', id='x' * 2000000)
                    proc.stdin.close()
                    assert proc.wait(timeout=4) == 0
                elif mode in ('disconnect', 'death'):
                    # The editor dies with replies still in flight. Its stdout
                    # reader closes before the server sees EOF on stdin.
                    proc.stdout.close()
                    if mode == 'disconnect':
                        send('unknown', id=42)
                    proc.stdin.close()
                    assert proc.wait(timeout=4) == 0
                elif mode == 'exit':
                    send('exit')
                    assert proc.wait(timeout=4) == 1
                else:
                    proc.stdin.close()
                    assert proc.wait(timeout=4) == 0
                try:
                    for _ in range(100):
                        os.kill(pid, 0)
                        sleep(.01)
                except ProcessLookupError:
                    return
                raise AssertionError('worker survived')
            send('textDocument/formatting', id='cancel', params=dict(textDocument=dict(uri=a)))
            send('$/cancelRequest', params=dict(id='cancel'))
            assert read()['error']['code'] == -32800
            change('latest')
            send('unknown', id=2)
            assert read()['error']['code'] == -32601
            release.touch()
            old = diagnostics()
            assert old['uri'] == b and old['diagnostics'][0]['message'].startswith('blocked')
            assert not old['diagnostics'][0].get('relatedInformation')
            fresh = {d['uri']: d['diagnostics'] for d in (diagnostics(), diagnostics())}
            assert not fresh[a] and fresh[b][0]['message'].startswith('latest')
            # A save releases the held error, and the check it causes keeps it visible.
            send('textDocument/didSave', params=dict(textDocument=dict(uri=a)))
            assert diagnostics()['diagnostics'][0]['message'].startswith('latest')
            for _ in range(2):
                assert diagnostics()['diagnostics'][0]['message'].startswith('latest')
            for bad in ['crash', 'garbage', 'reversed']:
                change(bad)
                assert read()['method'] == 'window/logMessage'
                change('ok')
                diagnostics()
                diagnostics()
            frame(b'{')
            assert read()['error']['code'] == -32700
            pos = dict(line=0, character=0)
            send('textDocument/codeAction', id=3, params=dict(textDocument=dict(uri=a), range=dict(start=pos, end=pos)))
            diagnostics()
            diagnostics()
            # Code actions see the full check before the diagnostic is released.
            edit = read()['result'][0]['edit']['documentChanges'][0]
            assert edit['textDocument'] == dict(uri=a, version=version)
            held = diagnostics()
            assert held['uri'] == a and held['diagnostics'][0]['message'].startswith('ok')
            release.unlink()
            started.unlink()
            send('textDocument/formatting', id=4, params=dict(textDocument=dict(uri=a)))
            diagnostics()
            diagnostics()
            wait_worker()
            change('newer')
            send('unknown', id=5)
            replies = {msg['id']: msg['error']['code'] for msg in (read(), read())}
            assert replies == {4: -32801, 5: -32601}
            release.touch()
            diagnostics()
            diagnostics()
        send('shutdown', id=6)
        while read().get('id') != 6:
            pass
        send('exit')
        assert proc.wait(timeout=4) == 0
    finally:
        if mode == 'backpressure':
            proc.stdout.close()
        release.touch()
        if started.exists():
            sleep(.03)  # Let a stalled worker observe release even on a failed assertion.
        if proc.poll() is None:
            proc.stdin.close()
            proc.wait(timeout=5)


if __name__ == '__main__':
    if sys.argv[1] == '--internal-lsp-worker':
        worker()
    else:
        modes = ['session', 'cancel', 'exit', 'eof', 'disconnect', 'backpressure', 'death', 'terminate',
                 'manifest', 'move', 'switch', 'missing', 'format', 'wire', 'settings', 'fixture',
                 'legacy', 'nested', 'invalid', 'filter', 'refresh', 'reopen']
        for mode in (['typing'] if '--typing' in sys.argv else modes):
            with TemporaryDirectory() as folder:
                root = Path(folder).resolve()
                (root / 'src').mkdir()
                (root / 'kova.toml').touch()
                run(sys.argv[1], root, mode)
            print(mode, 'passed')

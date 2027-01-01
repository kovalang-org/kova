"""Small stdio editor, LSP 3.17. Only whole-document sync and push diagnostics."""

from contextlib import contextmanager
from fnmatch import fnmatchcase
import json
import os
from pathlib import Path
import re
import select
import subprocess
from time import monotonic, sleep
from urllib.parse import unquote, urlsplit


def path(uri):
    parsed = urlsplit(uri)
    if parsed.scheme != 'file' or parsed.netloc not in ('', 'localhost'):
        raise ValueError(uri)
    return Path(unquote(parsed.path))


def watches(watcher, file, kind):
    if not watcher.get('kind', 7) & (1 << (kind - 1)):
        return False
    glob = watcher['globPattern']
    if isinstance(glob, dict):
        base = glob['baseUri']
        root = path(base if isinstance(base, str) else base['uri'])
        if not file.is_relative_to(root):
            return False
        file, glob = file.relative_to(root), glob['pattern']
    # VS Code's common **/*.{ext,ext} and **/filename registrations.
    brace = re.search(r'\{([^{}]*)\}', glob)
    patterns = [glob] if not brace else [glob.replace(brace[0], g) for g in brace[1].split(',')]
    return any(fnmatchcase(str(file), g) or (g.startswith('**/') and fnmatchcase(str(file), g[3:]))
               for g in patterns)


class Client:
    def __init__(self, process, root, watch):
        self.process, self.root, self.watch = process, root, watch
        self.buffer = bytearray()
        self.pending = {}
        self.answers = {}
        self.serial = 0
        self.watchers = []
        self.shown = {}
        self.versions = {}
        self.publications = []

    def frame(self, body):
        self.process.stdin.write(b'Content-Length: %d\r\n\r\n' % len(body) + body)
        self.process.stdin.flush()

    def send(self, **message):
        self.frame(json.dumps(dict(jsonrpc='2.0', **message), ensure_ascii=False).encode())

    def notify(self, method, **params):
        self.send(method=method, params=params)

    def request(self, method, **params):
        self.serial += 1
        self.pending[self.serial] = method
        self.send(method=method, params=params, id=self.serial)
        return self.serial

    def names(self, file, line, character):
        params = dict(textDocument=dict(uri=file.as_uri()), position=dict(line=line, character=character))
        ids = [self.request('textDocument/' + method, **params) for method in ('hover', 'definition')]
        self.pump(60, lambda: all(i in self.answers for i in ids))
        return tuple(self.answers.pop(i)['result'] for i in ids)

    def receive(self, deadline):
        while True:
            split = self.buffer.find(b'\r\n\r\n')
            if split >= 0:
                header = self.buffer[:split].decode('ascii')
                length = re.findall(r'^Content-Length: *(\d+)\r?$', header, re.M | re.I)
                if len(length) != 1:
                    raise ValueError(header)
                end = split + 4 + int(length[0])
                if len(self.buffer) >= end:
                    message = json.loads(self.buffer[split + 4:end])
                    del self.buffer[:end]
                    if message['jsonrpc'] != '2.0':
                        raise ValueError(message)
                    return message
            wait = deadline - monotonic()
            if wait <= 0 or not select.select([self.process.stdout], [], [], wait)[0]:
                return None
            data = os.read(self.process.stdout.fileno(), 65536)
            if not data:
                if self.buffer:
                    raise ValueError('partial frame at EOF')
                raise EOFError('server closed stdout')
            self.buffer.extend(data)

    def dispatch(self, msg):
        method = msg.get('method')
        if method is None:
            sent = self.pending.pop(msg['id'], None)
            if not sent or ('result' in msg) == ('error' in msg):
                raise ValueError(f'unexpected or duplicate reply: {msg}')
            if sent in ('textDocument/hover', 'textDocument/definition', 'textDocument/documentSymbol',
                        'textDocument/completion', 'textDocument/signatureHelp',
                        'textDocument/prepareRename', 'textDocument/rename',
                        'textDocument/references', 'textDocument/documentHighlight', 'workspace/symbol'):
                self.answers[msg['id']] = msg
            if sent == 'initialize':
                caps = msg['result']['capabilities']
                sync = caps['textDocumentSync']
                if (sync if isinstance(sync, int) else sync['change']) != 1 or caps.get('positionEncoding', 'utf-16') != 'utf-16':
                    raise ValueError(caps)
            if sent == 'shutdown' and msg['result'] is not None:
                raise ValueError(msg)
            if sent == 'example/unknown' and msg['error']['code'] != -32601:
                raise ValueError(msg)
            return
        params = msg.get('params', {})
        if 'id' in msg:
            result = None
            if method == 'client/registerCapability':
                for reg in params['registrations']:
                    if reg['method'] == 'workspace/didChangeWatchedFiles':
                        if not self.watch:
                            raise ValueError('watching not offered')
                        self.watchers.extend(reg['registerOptions']['watchers'])
            elif method == 'workspace/configuration':
                result = [{} for item in params['items']]
            elif method != 'window/workDoneProgress/create':
                self.send(id=msg['id'], error=dict(code=-32601, message='Method not found'))
                return
            self.send(id=msg['id'], result=result)
        elif method == 'textDocument/publishDiagnostics':
            name = str(path(params['uri']).relative_to(self.root))
            current = []
            for d in params['diagnostics']:
                start, end = d['range']['start'], d['range']['end']
                if d['source'] != 'kova' or (end['line'], end['character']) < (start['line'], start['character']):
                    raise ValueError(d)
                current.append((name, start['line'], start['character'], d['severity'], d['code'], d['message']))
            self.versions[name] = params.get('version')
            self.shown[name] = current
            self.publications.append((monotonic(), name, current))

    def pump(self, seconds, until=None):
        deadline = monotonic() + seconds
        while until is None or not until():
            msg = self.receive(deadline)
            if msg is None:
                if until:
                    raise TimeoutError(f'pending {self.pending}; shown {self.shown}')
                break
            self.dispatch(msg)

    def start(self, **text_capabilities):
        workspace = dict(configuration=True)
        if self.watch:
            workspace['didChangeWatchedFiles'] = dict(dynamicRegistration=True, relativePatternSupport=True)
        capabilities = dict(workspace=workspace, window=dict(workDoneProgress=True),
                            textDocument=dict(**text_capabilities, synchronization=dict(didSave=True),
                                              publishDiagnostics=dict(versionSupport=True)))
        self.request('initialize', processId=os.getpid(), rootUri=self.root.as_uri(), capabilities=capabilities)
        self.pump(10, lambda: not self.pending)
        self.notify('initialized')
        self.request('example/unknown')

    def finish(self):
        self.pump(10, lambda: not self.pending)
        self.request('shutdown')
        self.pump(10, lambda: not self.pending)
        self.notify('exit')
        self.process.stdin.close()
        try:
            self.pump(10)
        except EOFError:
            pass
        else:
            raise TimeoutError('no EOF after exit')
        if self.process.wait(timeout=5):
            raise ValueError(f'exit status {self.process.returncode}')


@contextmanager
def editor(kova, root, watch, **text_capabilities):
    with subprocess.Popen([kova, 'lsp'], cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          start_new_session=True) as process:
        client = Client(process, root, watch)
        try:
            client.start(**text_capabilities)
            yield client
            client.finish()
        finally:
            if process.poll() is None:
                process.stdin.close()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
        check_session_ended(process.pid)


def check_session_ended(session):
    # Workers have their own groups but inherit the session. Cancellation sends
    # SIGKILL before the server exits; reaping can finish just afterwards.
    deadline = monotonic() + 1
    for pid in map(int, subprocess.check_output(['ps', '-e', '-o', 'pid=']).split()):
        try:
            while os.getsid(pid) == session:
                if monotonic() < deadline:
                    sleep(.01)
                    continue
                info = subprocess.run(['ps', '-p', str(pid), '-o', 'ppid=,stat=,command='],
                                      stdout=subprocess.PIPE, errors='replace')
                if os.getsid(pid) == session:
                    raise RuntimeError(f'server left process {pid} behind (PPID STAT COMMAND): {info.stdout.strip()}')
        except (ProcessLookupError, PermissionError):
            pass

"""Serve the page and an API on one origin, and a refusing API on another."""
from functools import partial
from http.server import ThreadingHTTPServer
import json
from pathlib import Path
import socket
import sys
import threading
import time
from urllib.parse import parse_qs, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
import browser


class API(browser.Handler):
    # With HTTP/1.0 Firefox accepts an early close even with Content-Length.
    protocol_version = 'HTTP/1.1'

    def handle(self):
        try:
            super().handle()
        except ConnectionError:
            pass  # The page aborted a request or closed the tab.

    def answer(self):
        if self.command == 'POST' and self.path in ('/given', '/begun', '/free'):
            return super().do_POST()
        url = urlsplit(self.path)
        body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        status, data, headers = 200, b'', {}
        if url.path == '/api/taken':
            data = json.dumps({'taken': parse_qs(url.query).get('name') != ['Ada & Eve']}).encode()
            headers['Set-Cookie'] = 'signup=yes; HttpOnly; Path=/'
        elif url.path == '/api/accounts':
            ok = (self.command == 'POST' and self.headers.get('X-Token') == 'key'
                  and self.headers.get('Content-Type') == 'application/json'
                  and 'signup=yes' in self.headers.get('Cookie', '') and 'not-mine' not in self.headers['Cookie']
                  and json.loads(body) == {'name': 'Ada & Eve'})
            status = 201 if ok else 400
        elif url.path == '/cookie':
            status = 400 if 'Cookie' in self.headers else 204
        elif url.path == '/method':
            headers['X-Method'] = self.command
            data = self.command.encode()
        elif url.path == '/empty':
            pass
        elif url.path == '/echo':
            data = body
        elif url.path in ('/404', '/500'):
            status, data = int(url.path[1:]), b'oops'
        elif url.path == '/redirect':
            status, headers['Location'] = 302, '/method'
        elif url.path == '/away':
            status, headers['Location'] = 302, self.away
        elif url.path == '/closed':
            # Check before `give` closes the browser, which would itself close every socket.
            data = b'yes' if all(self.closed.acquire(timeout=4) for _ in range(6)) else b'no'
        elif url.path == '/slow':
            time.sleep(5)
        elif url.path in ('/stall', '/short'):
            data = b'x' * 4096
            headers['Content-Length'] = '8192'
            headers['Connection'] = 'close'
        else:
            return super().do_GET()
        self.send_response(status)
        headers.setdefault('Content-Length', str(len(data)))
        headers['Cache-Control'] = 'no-store'
        for name, value in headers.items():
            self.send_header(name, value)
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(data)
        if url.path == '/stall':
            self.connection.settimeout(8)
            try:
                if not self.connection.recv(1):
                    self.closed.release()
            except ConnectionError:
                self.closed.release()
        elif url.path == '/short':
            time.sleep(.25)

    do_GET = do_POST = do_PUT = do_PATCH = do_HEAD = do_DELETE = do_OPTIONS = answer


class Cross(browser.Handler):
    def do_GET(self):
        if self.path != '/allowed':
            return super().do_GET()
        self.send_response(200)
        self.send_header('Access-Control-Allow-Origin', '*')
        self.end_headers()
        self.wfile.write(b'cookies' if 'Cookie' in self.headers else b'none')


built = Path(sys.argv[1])
files = {f'/{file.relative_to(built)}': file.read_bytes() for file in built.rglob('*') if file.is_file()}
if b'$document' in files['/library/app.js']:
    sys.exit('fetch brought in elements')
files['/worker.mjs'] = b"""
import { instantiate } from './library/app.js';
try {
    const { load } = await instantiate();
    const url = URL.createObjectURL(new Blob(['blob']));
    postMessage([await load('method'), await load(url), await load('/away')].join(' '));
    URL.revokeObjectURL(url);
} catch (e) { postMessage(String(e)); }
"""
script = r'''
document.body.innerHTML = '<div id="cross">CROSS</div><div id="absent">ABSENT</div>';
const real = globalThis.fetch, lines = [], slow = [], stalled = [];
console.log = console.error = text => lines.push(text);
globalThis.fetch = (url, options) => {
    if (url.pathname?.startsWith("/reject/")) return Promise.reject(new DOMException("fetch", url.pathname.slice(8)));
    if (url.pathname?.startsWith("/broken/")) {
        return Promise.resolve(new Response(new ReadableStream({
            start(out) { out.error(new DOMException("body", url.pathname.slice(8))); },
        })));
    }
    if (String(url).endsWith('/chunk')) {
        const bytes = new Uint8Array(200000);
        bytes[bytes.length - 1] = 1;
        return Promise.resolve(new Response(new ReadableStream({
            start(c) { c.enqueue(bytes); c.close(); },
        })));
    }
    if (String(url).endsWith('/never')) lines.push('sent a stopped or invalid request');
    if (String(url).endsWith('/slow')) slow.push(options.signal);
    if (String(url).endsWith('/stall')) {
        stalled.push(options.signal);
        url.search = `?${stalled.length}`; // The browser may share a download for equal URLs.
    }
    return real(url, options);
};
try { await import('/app.js'); } catch (e) { lines.push(String(e)); }
console.error = () => {};
const fault = document.createElement('div');
fault.id = 'fault';
document.body.append(fault);
for (const [name, message] of [['empty', 'at least one byte'], ['partial', 'untouched body']]) {
    fault.textContent = name;
    try { await import(`/app.js?${name}`); lines.push(`missing panic: ${name}`); }
    catch (e) { if (!String(e).includes(message)) lines.push(String(e)); }
}
if (slow.length !== 2 || stalled.length !== 6 || [...slow, ...stalled].some(s => !s.aborted)) lines.push('not aborted');
else if (await (await real('/closed')).text() !== 'yes') lines.push('download still open');
const worker = new Worker('/worker.mjs', { type: 'module' });
const result = await new Promise(resolve => {
    worker.onmessage = e => resolve(e.data);
    worker.onerror = e => resolve(e.message);
});
worker.terminate();
if (result !== 'GET blob none') lines.push(`worker: ${result}`);
await give(lines.join('\n'));
'''
found = {name: path for name in browser.BROWSERS if (path := browser.find(name))}
if not found:
    sys.exit('no browser')
with (ThreadingHTTPServer(('127.0.0.1', 0), partial(Cross, {'/cross': b'ok'}, None, browser.Progress())) as cross,
      socket.socket() as absent):
    absent.bind(('127.0.0.1', 0))  # Reserved, but not listening.
    threading.Thread(target=cross.serve_forever, daemon=True).start()
    page = script.replace('CROSS', f'http://127.0.0.1:{cross.server_port}/cross').replace(
        'ABSENT', f'http://127.0.0.1:{absent.getsockname()[1]}/absent')
    API.away = f'http://127.0.0.1:{cross.server_port}/allowed'
    for name, path in found.items():
        API.closed = threading.Semaphore(0)
        said = browser.run(path, name, files, page, 120, handler=API)
        if said != 'passed':
            sys.exit(f'{name}: {said}')
        print(f'{name}: {said}')
    cross.shutdown()

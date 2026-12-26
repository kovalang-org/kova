"""Runs a page in a browser without a window, and takes what the page gives back."""

from functools import partial
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

from process_group import signal_group

# Each browser, by the names it may have on the PATH, and what starts it on an address with a profile of its own.
# Chrome stays when its page's process dies, and says so only in its log.
BROWSERS = {
    'chrome': (('google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser'),
               ('--headless=new', '--disable-gpu', '--no-first-run', '--password-store=basic', '--enable-logging=stderr',
                '--user-data-dir={}')),
    'firefox': (('firefox',), ('--headless', '--no-remote', '--profile', '{}')),
}
# It has no mode without a window: a tab of the user's own, which closes itself. So only for who asks for it.
# `-W` has `open` wait for Safari, as a command that has ended says that the browser has.
if sys.platform == 'darwin' and os.environ.get('KOVA_TEST_SAFARI'):
    BROWSERS['safari'] = (('open',), ('-W', '-g', '-a', 'Safari'))


class Failed(Exception):
    """A browser ended, or its time did, before its page gave anything. Says how far the page was."""


def find(browser):
    """The program of BROWSER, or None where this machine lacks it."""
    return next(filter(None, map(shutil.which, BROWSERS[browser][0])), None)


PAGE = b"""<!doctype html><meta charset="utf-8"><script type="module">
window.give = (text) => fetch("/given", { method: "POST", body: text }).then(() => close());
window.begin = (what) => { fetch("/begun", { method: "POST", body: what }).catch(() => {}); };
setInterval(() => fetch("/free", { method: "POST" }).catch(() => {}), 1000);
window.onerror = (message) => give(`the page failed: ${message}`);
window.onunhandledrejection = (event) => give(`the page failed: ${event.reason}`);
await import("/main.mjs");
</script>"""


class Progress:
    """How far a page was, in seconds after its browser's start."""

    def __init__(self):
        self.start = time.monotonic()
        self.asked, self.begun, self.free = [], [], None

    def now(self):
        return f'{time.monotonic() - self.start:.1f} s'

    def __str__(self):
        if not self.asked:
            return 'it never asked for the page'
        return '\n'.join((f'it asked for {", ".join(self.asked)}',
                          f'what began last: {", ".join(self.begun[-3:]) or "nothing"}',
                          f'when the page\'s thread was last free: {self.free or "never"}'))


class Handler(BaseHTTPRequestHandler):
    def __init__(self, files, given, progress, *args):
        self.files, self.given, self.progress = files, given, progress
        super().__init__(*args)

    def do_GET(self):
        self.progress.asked.append(f'{self.path} at {self.progress.now()}')
        path = self.path.partition('?')[0]
        content = self.files.get(path)
        self.send_response(404 if content is None else 200)
        kind = {'js': 'text/javascript', 'mjs': 'text/javascript',
                'html': 'text/html; charset=utf-8'}.get(path.rpartition('.')[2])
        self.send_header('Content-Type', kind or 'application/octet-stream')
        self.send_header('Content-Length', str(len(content or b'')))
        self.end_headers()
        self.wfile.write(content or b'')

    def do_POST(self):
        body = self.rfile.read(int(self.headers['Content-Length']))
        if self.path == '/given':
            self.given.put(body)
        elif self.path == '/begun':
            self.progress.begun.append(f'{body.decode()} at {self.progress.now()}')
        else:
            self.progress.free = self.progress.now()
        self.send_response(204)
        self.end_headers()

    def log_message(self, *_):
        pass


def run(program, browser, files, script, timeout, handler=Handler):
    """What the page gives: the text that the module SCRIPT of JavaScript passes to `give`. FILES, by path, are what it
    can import and fetch. It may tell `begin` what it begins, for the message of Failed. PROGRAM is `find`'s."""
    given, progress = queue.Queue(), Progress()
    served = {'/page.html': PAGE, '/main.mjs': script.encode(), **files}
    with (ThreadingHTTPServer(('127.0.0.1', 0), partial(handler, served, given, progress)) as server,
          tempfile.TemporaryDirectory(prefix='kova-browser-', ignore_cleanup_errors=True) as profile,
          tempfile.TemporaryFile() as errors):
        threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True).start()
        command = [program, *(flag.format(profile) for flag in BROWSERS[browser][1]),
                   f'http://127.0.0.1:{server.server_port}/page.html']
        child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=errors, start_new_session=True)
        try:
            end = time.monotonic() + timeout
            while True:
                try:
                    return given.get(timeout=1).decode()
                except queue.Empty:
                    # Read the tail without moving the browser's write position.
                    fd = errors.fileno()
                    log = os.pread(fd, 65536, max(0, os.fstat(fd).st_size - 65536))
                    if (ended := child.poll()) is not None:
                        how = f'ended with status {ended}'
                    elif browser == 'chrome' and b'V8 process OOM' in log:
                        how = 'ran out of memory'
                    elif time.monotonic() >= end:
                        how = f'gave nothing in {timeout} s'
                    else:
                        continue
                    if said := log[-2000:].decode(errors='replace').strip():
                        how += f': {said}'
                    raise Failed(f'{browser} {how}\n{progress}') from None
        finally:
            signal_group(child.pid, signal.SIGKILL)
            child.wait()
            server.shutdown()

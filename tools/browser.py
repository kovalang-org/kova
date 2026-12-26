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
BROWSERS = {
    'chrome': (('google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser'),
               ('--headless=new', '--disable-gpu', '--no-first-run', '--password-store=basic', '--user-data-dir={}')),
    'firefox': (('firefox',), ('--headless', '--no-remote', '--profile', '{}')),
}
# It has no mode without a window: a tab of the user's own, which closes itself. So only for who asks for it.
if sys.platform == 'darwin' and os.environ.get('KOVA_TEST_SAFARI'):
    BROWSERS['safari'] = (('open',), ('-g', '-a', 'Safari'))


class Failed(Exception):
    """A browser ended before its page gave anything."""


def find(browser):
    """The program of BROWSER, or None where this machine lacks it."""
    return next(filter(None, map(shutil.which, BROWSERS[browser][0])), None)


PAGE = b"""<!doctype html><meta charset="utf-8"><script type="module">
window.give = (text) => fetch("/given", { method: "POST", body: text }).then(() => close());
window.onerror = (message) => give(`the page failed: ${message}`);
window.onunhandledrejection = (event) => give(`the page failed: ${event.reason}`);
await import("/main.mjs");
</script>"""


class Handler(BaseHTTPRequestHandler):
    def __init__(self, files, given, *args):
        self.files, self.given = files, given
        super().__init__(*args)

    def do_GET(self):
        path = self.path.partition('?')[0]
        content = self.files.get(path)
        self.send_response(404 if content is None else 200)
        kind = {'js': 'text/javascript', 'mjs': 'text/javascript', 'html': 'text/html; charset=utf-8'}.get(path.rpartition('.')[2])
        self.send_header('Content-Type', kind or 'application/octet-stream')
        self.send_header('Content-Length', str(len(content or b'')))
        self.end_headers()
        self.wfile.write(content or b'')

    def do_POST(self):
        self.given.put(self.rfile.read(int(self.headers['Content-Length'])))
        self.send_response(204)
        self.end_headers()

    def log_message(self, *_):
        pass


def run(program, browser, files, script, timeout):
    """What the page gives: the text that the module SCRIPT of JavaScript passes to `give`. FILES, by path, are what it
    can import and fetch. PROGRAM is `find`'s. Raises Failed or TimeoutExpired."""
    given = queue.Queue()
    served = {'/page.html': PAGE, '/main.mjs': script.encode(), **files}
    with (ThreadingHTTPServer(('127.0.0.1', 0), partial(Handler, served, given)) as server,
          tempfile.TemporaryDirectory(prefix='kova-browser-', ignore_cleanup_errors=True) as profile,
          tempfile.TemporaryFile() as errors):
        threading.Thread(target=server.serve_forever, daemon=True).start()
        command = [program, *(flag.format(profile) for flag in BROWSERS[browser][1]),
                   f'http://127.0.0.1:{server.server_port}/page.html']
        child = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=errors, start_new_session=True)
        try:
            end = time.monotonic() + timeout
            while True:
                ended = child.poll()
                try:
                    return given.get(timeout=1).decode()
                except queue.Empty:
                    if ended is not None:
                        errors.seek(0)
                        said = errors.read()[-2000:].decode(errors='replace')
                        raise Failed(f'{browser} ended with status {ended}: {said}') from None
                    if time.monotonic() > end:
                        raise subprocess.TimeoutExpired(command, timeout) from None
        finally:
            signal_group(child.pid, signal.SIGKILL)
            child.wait()
            server.shutdown()

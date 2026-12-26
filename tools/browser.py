"""Runs a page in a browser without a window, and takes what the page gives back."""

from contextlib import contextmanager, suppress
from functools import partial
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
import queue
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

from process_group import adopt_orphans, reap_leftovers, signal_group

# Each browser, by the names it may have on the PATH, and what starts it on an address with a profile of its own.
# Chrome stays when its page's process dies, and says so only in its log.
BROWSERS = {
    'chrome': (('google-chrome', 'google-chrome-stable', 'chromium', 'chromium-browser'),
               ('--headless=new', '--disable-gpu', '--no-first-run', '--password-store=basic', '--enable-logging=stderr',
                '--user-data-dir={}')),
    'firefox': (('firefox',), ('--headless', '--no-remote', '--profile', '{}')),
}
# Use a private WebKit view as `kova test` does. Killing `open -W` leaves a tab of the user's Safari running.
if sys.platform == 'darwin' and os.environ.get('KOVA_TEST_SAFARI'):
    BROWSERS['safari'] = (('osascript',), ('-l', 'JavaScript', '-e', """
        ObjC.import('WebKit');
        ObjC.import('AppKit');
        function run([address]) {
            const app = $.NSApplication.sharedApplication;
            app.setActivationPolicy($.NSApplicationActivationPolicyAccessory);
            const config = $.WKWebViewConfiguration.alloc.init;
            config.websiteDataStore = $.WKWebsiteDataStore.nonPersistentDataStore;
            const frame = $.NSMakeRect(-20000, -20000, 1280, 720);
            const view = $.WKWebView.alloc.initWithFrameConfiguration(frame, config);
            view._setWindowOcclusionDetectionEnabled(false);
            const window = $.NSWindow.alloc.initWithContentRectStyleMaskBackingDefer(frame, 0, 2, false);
            window.contentView = view;
            window.orderFrontRegardless;
            view.loadRequest($.NSURLRequest.requestWithURL($.NSURL.URLWithString(address)));
            app.run;
        }
    """))


@contextmanager
def private_profile():
    # A launcher may rename its profile. Never recursively remove a replacement at that name.
    path = tempfile.mkdtemp(prefix='kova-browser-', dir='/tmp')
    fd = os.open(path, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        yield path
    finally:
        try:
            for entry in os.scandir(fd):
                with suppress(FileNotFoundError):
                    if entry.is_dir(follow_symlinks=False):
                        shutil.rmtree(entry.name, dir_fd=fd)
                    else:
                        os.unlink(entry.name, dir_fd=fd)
            with suppress(FileNotFoundError):
                if os.path.samestat(os.fstat(fd), os.lstat(path)):
                    os.rmdir(path)
        finally:
            os.close(fd)


def watch(program, browser, address):
    """Only the runner holds stdin's write end. Even SIGKILL closes it. Keep the profile and the whole
    browser group here, not just the launcher, which may be a script or start other processes."""
    # A supervisor may ask every descendant to stop. Don't die before the runner closes the pipe.
    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(sig, lambda *_: None)
    # Even if the caller ignored SIGCHLD, the launcher must keep its PID until we wait.
    signal.signal(signal.SIGCHLD, signal.SIG_DFL)
    subreaper = adopt_orphans()
    line = select.poll()
    line.register(0, select.POLLIN)
    with private_profile() as profile:
        command = [program, *(flag.replace('{}', profile) for flag in BROWSERS[browser][1]), address]
        env = dict(os.environ, TMPDIR=profile, MAC_CHROMIUM_TMPDIR=profile)
        child = subprocess.Popen(command, stdin=subprocess.DEVNULL, env=env, start_new_session=True)
        try:
            while not line.poll(200):
                # Keep the leader waitable until after the kill so the group number can't be reused.
                if os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT):
                    break
        finally:
            signal_group(child.pid, signal.SIGKILL)
            child.wait()
            if subreaper:
                reap_leftovers()
        return child.returncode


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
        self.reply(content)

    def do_POST(self):
        body = self.rfile.read(int(self.headers['Content-Length']))
        if self.path == '/given':
            self.given.put(body)
        elif self.path == '/begun':
            self.progress.begun.append(f'{body.decode()} at {self.progress.now()}')
        else:
            self.progress.free = self.progress.now()
        self.send_response(204)
        self.reply()

    def reply(self, content=None):
        # The browser can cancel a fetch while we're sending the response.
        with suppress(ConnectionResetError, BrokenPipeError):
            self.end_headers()
            if content:
                self.wfile.write(content)

    def log_message(self, *_):
        pass


def run(program, browser, files, script, timeout, handler=Handler):
    """What the page gives: the text that the module SCRIPT of JavaScript passes to `give`. FILES, by path, are what it
    can import and fetch. It may tell `begin` what it begins, for the message of Failed. PROGRAM is `find`'s."""
    given, progress = queue.Queue(), Progress()
    served = {'/page.html': PAGE, '/main.mjs': script.encode(), **files}
    with (ThreadingHTTPServer(('127.0.0.1', 0), partial(handler, served, given, progress)) as server,
          tempfile.TemporaryFile() as errors):
        threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True).start()
        command = [sys.executable, '-EB', __file__, program, browser, f'http://127.0.0.1:{server.server_port}/page.html']
        child = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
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
            child.stdin.close()
            child.wait()
            server.shutdown()


if __name__ == '__main__':
    sys.exit(watch(*sys.argv[1:]))

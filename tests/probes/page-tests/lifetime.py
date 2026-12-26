"""Kill the runner only after JavaScript is running. Check the processes even if they were reparented."""

import os
from pathlib import Path
import re
import shlex
import signal
import socket
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
import browser


def processes():
    rows = subprocess.check_output(['ps', '-Aww', '-o', 'pid=,ppid=,stat=,command='], text=True, errors='replace')
    # A process can exit while ps is reading its command, leaving only the numeric fields and state.
    result = {}
    for line in rows.split('\n'):
        fields = line.split(None, 3)
        if len(fields) >= 3 and not fields[2].startswith('Z'):
            result[int(fields[0])] = (int(fields[1]), fields[3] if len(fields) == 4 else '')
    return result


def check(command, sig, ready, marker=None):
    # Like a background job with no standard input. exec keeps the PID and group we signal.
    start = ['sh', '-c', 'exec "$@" <&-', 'sh', *command]
    with subprocess.Popen(start, start_new_session=True) as run:
        try:
            end = time.monotonic() + 120
            while run.poll() is None and time.monotonic() < end:
                try:
                    connection, _ = ready.accept()
                    with connection:
                        connection.settimeout(1)
                        if connection.recv(4, socket.MSG_WAITALL) == b'GET ':
                            connection.sendall(b'HTTP/1.0 204 No Content\r\n\r\n')
                            break
                except (TimeoutError, ConnectionError):
                    continue
            else:
                raise AssertionError(f'page did not start: {command}')
            table = processes()
            tree = {run.pid}
            while children := {pid for pid, (parent, _) in table.items() if parent in tree} - tree:
                tree.update(children)
            profiles = {Path(name) for pid in tree for name in
                        re.findall(r'/tmp/kova-(?:browser|test)-[\w-]+', table[pid][1])}
            if marker:
                profiles.add(Path(marker.read_text().strip()))
            assert len(tree) > 1 and profiles and all(p.is_dir() for p in profiles), (tree, profiles)
            print(command[0], sig.name, len(tree), profiles, flush=True)
            if sig == signal.SIGKILL:
                run.kill()
            else:
                os.killpg(run.pid, sig)
            assert run.wait(timeout=60) != 0
        finally:
            if run.poll() is None:
                run.kill()
    end = time.monotonic() + 60
    while True:
        table = processes()
        left = {pid for pid, (_, word) in table.items() if pid in tree or any(str(p) in word for p in profiles)}
        remaining = [p for p in profiles if p.exists()]
        if not left and not remaining:
            return
        if time.monotonic() >= end:
            raise AssertionError((left, remaining))
        time.sleep(.1)


def main(kova, name, work):
    with socket.socket() as ready:
        ready.bind(('127.0.0.1', 0))
        ready.listen()
        ready.settimeout(.5)
        script = f'fetch("http://127.0.0.1:{ready.getsockname()[1]}/", {{mode: "no-cors"}}); for (;;) {{}}'
        # Don't exec: a signal to just this launcher would leave the real browser behind.
        launcher = Path(work) / f'launch-{name}'
        marker = Path(work) / 'profile'
        launcher.write_text(f'#!/bin/sh\necho "$TMPDIR" > {shlex.quote(str(marker))}\n'
                            f'{shlex.quote(browser.find(name))} "$@" &\nwait\n')
        launcher.chmod(0o700)
        check([sys.executable, '-B', __file__, 'harness', name, launcher, script], signal.SIGKILL, ready, marker)
        os.environ['KOVA_BROWSER'] = name if name == 'safari' else str(launcher)
        package = Path(work) / 'busy'
        (package / 'src').mkdir(parents=True)
        (package / 'kova.toml').write_text('name = "busy"\nversion = "0.1.0"\ntargets = ["browser-wasm"]\n')
        (package / 'js.js').write_text('export function busy() { ' + script + ' }\n')
        (package / 'src/busy.test.kova').write_text('import js\n\ntest "busy" {\n    js::busy()\n}\n')
        for sig in (signal.SIGKILL, signal.SIGINT, signal.SIGHUP):
            check([kova, 'test', '--no-cache', package], sig, ready)


if sys.argv[1] == 'harness':
    browser.run(sys.argv[3], sys.argv[2], {}, sys.argv[4], 180)
else:
    main(*sys.argv[1:])

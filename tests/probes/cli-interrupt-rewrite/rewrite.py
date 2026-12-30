"""Interrupt a source rewrite after staging and before the first rename."""
import fcntl
import os
from pathlib import Path
import signal
import subprocess as sp
import sys
import time

kova, work = map(Path, sys.argv[1:])
(work / 'kova.toml').write_text('name = "pause"\nversion = "0.1.0"\n')
src = work / 'src'
src.mkdir()
original = {'main.kova': b'fn    main() { hello() }\n',
            'hello.kova': b'fn    hello() {}\n',
            '0123456789abcdef': b'not a temporary file\n'}
for name, data in original.items():
    (src / name).write_bytes(data)

# Kova needs this lock to publish. Keep it until exit: Ctrl-C must also stop lock retries.
fd = os.open(src, os.O_RDONLY)
fcntl.flock(fd, fcntl.LOCK_EX)
for command in ['check', 'test']:
    for sig in [signal.SIGINT, signal.SIGTERM, signal.SIGHUP]:
        print(command, sig.name, flush=True)
        # Under nohup, HUP must still be ignored while the replacements are staged.
        signal.signal(signal.SIGHUP, signal.SIG_IGN if sig == signal.SIGTERM else signal.SIG_DFL)
        with sp.Popen([kova, command], cwd=work, start_new_session=True,
                      stdout=sp.PIPE, stderr=sp.PIPE) as p:
            try:
                deadline = time.monotonic() + 10
                while len(os.listdir(src)) < len(original) + 2:
                    if p.poll() is not None or time.monotonic() >= deadline:
                        raise AssertionError(('not staged', os.listdir(src), p.poll()))
                    time.sleep(.005)
                if sig == signal.SIGTERM:
                    p.send_signal(signal.SIGHUP)
                    time.sleep(.05)
                    assert p.poll() is None, 'ignored SIGHUP ended the command'
                p.send_signal(sig)
                out, err = p.communicate(timeout=6)
                assert p.returncode == -sig, (p.returncode, out, err)
            finally:
                if p.poll() is None:
                    p.kill()
        actual = {path.name: path.read_bytes() for path in src.iterdir()}
        assert actual == original, actual
os.close(fd)

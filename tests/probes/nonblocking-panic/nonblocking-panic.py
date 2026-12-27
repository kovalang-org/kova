#!/usr/bin/env python3
"""Run the executable itself: the inherited nonblocking fd belongs to the program."""
from contextlib import contextmanager
import fcntl
import os
from pathlib import Path
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

from program_exit import capture_to_exit, exited_or_dumping, probe_child, wait_for_program_exit

# An upper bound only says that nothing hangs, so a loaded machine can't reach it.
PATIENCE = 30


def nonblocking_pipe():
    # Each end close-on-exec, as `os.pipe` makes it.
    read, write = os.pipe()
    os.set_blocking(read, False)
    os.set_blocking(write, False)
    return read, write


def fill(write):
    """Fill the pipe: one page on Linux, which sets its size; elsewhere its fixed capacity."""
    if sys.platform == 'linux':
        capacity = fcntl.fcntl(write, fcntl.F_SETPIPE_SZ, 4096)
        assert os.write(write, b'~' * capacity) == capacity
        return b'~' * capacity
    written = 0
    try:
        while True:
            written += os.write(write, b'~' * 4096)
    except BlockingIOError:
        return b'~' * written


@contextmanager
def full_stderr(argv):
    read, write = nonblocking_pipe()
    try:
        filler = fill(write)
        with probe_child(argv, stderr=write) as child:
            yield child, read, filler
            assert fcntl.fcntl(write, fcntl.F_GETFL) & os.O_NONBLOCK
    finally:
        os.close(write)
        os.close(read)


def slow_reader(argv, expected, *, overflow):
    with full_stderr(argv) as (child, read, filler):
        got = bytearray()
        time.sleep(.15)
        deadline = time.monotonic() + PATIENCE
        # Drain one page at a time, letting a reason larger than the pipe hit
        # backpressure again after a partial write. Keep our writer open so a
        # closed read end can't make the child take a different exit path.
        while time.monotonic() < deadline:
            if select.select([read], [], [], .02)[0]:
                got.extend(os.read(read, len(filler)))
                time.sleep(.02)
            elif exited_or_dumping(child) and not select.select([read], [], [], 0)[0]:
                break
        # Keep the original drain + final-wait cap even if we stop draining early.
        assert child.wait(timeout=max(0, deadline + 1 - time.monotonic())) == -signal.SIGABRT
        if overflow:
            # Initial stack alignment can change the depth by a few frames.
            counts = re.compile("( × )[0-9]+\n".encode())
            got = counts.sub(rb"\g<1>N\n", got)
            expected = counts.sub(rb"\g<1>N\n", expected)
        assert got == filler + expected, (argv[0], len(got), len(filler) + len(expected), got[-180:])


def wait_abort(child, start, limit):
    end = wait_for_program_exit(child, start + limit)
    assert child.wait(timeout=10) == -signal.SIGABRT
    return end - start


def no_reader(argv):
    start = time.monotonic()
    with full_stderr(argv) as (child, _, _):
        # Reject dropping output immediately on EAGAIN.
        assert wait_abort(child, start, PATIENCE) >= .9


def broken_pipe(argv):
    # A closed pipe must not use up the budget of a slow one. That would show in every
    # run; a loaded machine delays only some.
    took = []
    while not took or took[-1] >= .9:
        assert len(took) < 5, took
        read, write = nonblocking_pipe()
        os.close(read)
        start = time.monotonic()
        try:
            with probe_child(argv, stderr=write) as child:
                took.append(wait_abort(child, start, PATIENCE))
        finally:
            os.close(write)


kova = Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory(prefix='nonblocking-panic-', dir=os.getenv('TMPDIR', '/var/tmp')) as tmp:
    root = Path(tmp)
    pkg = root / 'nonblocking_panic'
    pkg.mkdir()
    shutil.copyfile(Path(__file__).with_name('nonblocking_panic.kova'), pkg / 'main.kova')
    exe = pkg / 'main'
    reason = 'panic into a slow pipe: ' + '0123456789abcdef' * 1024 + ': end of reason'
    for tier in ([], ['--release']):
        for heap in ([], ['--internal-checked-heap']):
            # On Linux a program of Kova alone needs no C compiler; macOS links every program through its `cc`.
            env = dict(os.environ, CC='/dev/null') if sys.platform == 'linux' else None
            subprocess.run([kova, 'build', '--out-dir=.', *tier, *heap, pkg / 'main.kova'], cwd=pkg, env=env, check=True)
            for args, prefix in (([reason], f'panic: {reason} at main.kova:'.encode()),
                                 ([], b'panic: stack overflow')):
                argv = [exe, *args]
                ordinary = capture_to_exit(argv, timeout=PATIENCE)
                assert ordinary.returncode == -signal.SIGABRT, ordinary.returncode
                assert ordinary.stderr.startswith(prefix), ordinary.stderr[-180:]
                assert (b'  in main ' in ordinary.stderr) == (not tier), ordinary.stderr[-180:]
                slow_reader(argv, ordinary.stderr, overflow=not args)
                no_reader(argv)
                broken_pipe(argv)
            print(f'nonblocking-panic: {"checking heap" if heap else "ordinary heap"} '
                  f'{"release" if tier else "dev"}: explicit and stack-overflow panics passed', flush=True)

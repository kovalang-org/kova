"""Separate a Linux probe's program deadline from coredump collection."""
from contextlib import contextmanager, suppress
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time


def exited_or_dumping(child):
    if child.poll() is not None:
        return True
    # A piped core handler can delay wait and pipe EOF even with RLIMIT_CORE=0.
    # This is the child's only waiter: until we reap it the PID cannot be reused.
    if sys.platform == 'linux':
        try:
            status = Path(f'/proc/{child.pid}/status').read_bytes()
        except OSError:
            pass
        else:
            if b'\nCoreDumping:\t1\n' in status:
                return True  # The program will not run again.
            if b'\nCoreDumping:\t0\n' in status:
                return False
    # Missing or inaccessible procfs, or an OS without this field: only a real exit counts.
    return True if child.poll() is not None else None


def wait_for_program_exit(child, deadline):
    while True:
        done = exited_or_dumping(child)
        now = time.monotonic()
        if now >= deadline:
            detail = ' (CoreDumping unavailable; waiting for actual exit)' if done is None else ''
            raise AssertionError(f'program (pid {child.pid}) did not exit in time{detail}')
        if done:
            return now
        time.sleep(min(.01, deadline - now))


@contextmanager
def probe_child(argv, *, kill_group=False, **kwargs):
    # Popen.__exit__ waits without a timeout, even after a failed timed wait.
    # Callers must reap with a bound before passing; on failure only try to kill.
    child = subprocess.Popen(argv, **kwargs)
    try:
        yield child
    finally:
        if child.poll() is None:
            # EPERM: macOS's killpg of a group whose members have all exited since, unreaped.
            with suppress(ProcessLookupError, PermissionError):
                if kill_group:
                    os.killpg(child.pid, signal.SIGKILL)
                else:
                    child.kill()
            child.poll()
        for stream in (child.stdin, child.stdout, child.stderr):
            if stream is not None:
                stream.close()


def capture_to_exit(argv, timeout, *, combined=False, **kwargs):
    # Files need no draining or EOF to let the program finish printing.
    with tempfile.TemporaryFile() as stdout, tempfile.TemporaryFile() as stderr:
        deadline = time.monotonic() + timeout
        with probe_child(argv, stdout=stdout, stderr=stdout if combined else stderr, **kwargs) as child:
            wait_for_program_exit(child, deadline)
            status = child.wait(timeout=10)
        stdout.seek(0)
        stderr.seek(0)
        return subprocess.CompletedProcess(argv, status, stdout.read(), None if combined else stderr.read())

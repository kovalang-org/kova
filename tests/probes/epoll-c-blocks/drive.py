"""Real pipe reads, stock HTTP, and an early group exit. No timed load."""
import os
from pathlib import Path
import selectors
import signal
import socket
import subprocess
import sys
import time

# The number of read(2) in /proc/PID/task/TID/syscall: x86-64's, else the generic table's (arm64).
READ = 0 if os.uname().machine == "x86_64" else 63


def blocked_reads(pid):
    count = 0
    try:
        threads = list(Path(f"/proc/{pid}/task").iterdir())
    except (FileNotFoundError, ProcessLookupError):
        return 0
    for thread in threads:
        try:
            syscall = (thread / "syscall").read_text().split()
            # read(0, ...)
            if len(syscall) > 2 and syscall[0] == str(READ) and int(syscall[1], 0) == 0:
                count += 1
        except (FileNotFoundError, ProcessLookupError):
            pass
    return count


def line(proc):
    with selectors.DefaultSelector() as poll:
        poll.register(proc.stdout, selectors.EVENT_READ)
        assert poll.select(5), "no status from fixture"
        return proc.stdout.readline()


def drive(proc, running):
    port = int(line(proc))
    deadline = time.monotonic() + 5
    while blocked_reads(proc.pid) != running:
        assert proc.poll() is None and time.monotonic() < deadline, (
            f"expected {running} blocked reads, saw {blocked_reads(proc.pid)}, status {proc.poll()}")
        time.sleep(0.002)
    # Keep the actual reads pending past the development watchdog's 100 ms window.
    time.sleep(0.4)
    assert blocked_reads(proc.pid) == running
    with socket.create_connection(("127.0.0.1", port), timeout=5) as peer:
        peer.sendall(b"GET /ping HTTP/1.1\r\nHost: test\r\nConnection: close\r\n\r\n")
        with peer.makefile("rb") as stream:
            response = stream.read(4096)
        head, body = response.split(b"\r\n\r\n", 1)
        assert head.startswith(b"HTTP/1.1 200 OK\r\n") and body == b"pong\n", response
    assert blocked_reads(proc.pid) == running
    proc.send_signal(signal.SIGTERM)
    assert line(proc) == b"joining\n"
    assert blocked_reads(proc.pid) == running
    # Do not let any borrowed call finish until the unrelated exchange and the
    # stop are both observed. Queued and admission-waiting calls still run.
    jobs = max(11, running)
    assert os.write(proc.stdin.fileno(), b"X" * jobs) == jobs
    assert line(proc) == b"drained\n"
    assert proc.wait(timeout=5) == 0


with subprocess.Popen(sys.argv[2:], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, bufsize=0) as child:
    try:
        drive(child, int(sys.argv[1]))
        assert not (err := child.stderr.read()), err.decode(errors="replace")
    except BaseException:
        if child.poll() is None:
            child.kill()
        sys.stderr.buffer.write(child.stderr.read())
        raise

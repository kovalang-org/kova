"""A finite loopback exchange, not a benchmark. Run under check.sh's watchdog."""
import contextlib
import os
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import time

from program_exit import probe_child, wait_for_program_exit


def until(check):
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        if result := check():
            return result
        time.sleep(0.005)
    raise AssertionError(f"timed out waiting for {check}")


def descriptors(proc):
    result = {}
    for entry in (proc / "fd").iterdir():
        try:
            result[int(entry.name)] = os.readlink(entry)
        except FileNotFoundError:
            pass  # A native wait fd or sanitizer's own fd may close mid-scan.
    return result


def parked(proc, listener, count):
    """Require listener interest and exactly count registrations including eventfd."""
    fds = descriptors(proc)
    for fd, target in fds.items():
        if target != "anon_inode:[eventpoll]":
            continue
        try:
            info = (proc / "fdinfo" / str(fd)).read_text().splitlines()
        except FileNotFoundError:
            continue
        registered = {int(line.split()[1]) for line in info if line.startswith("tfd:")}
        wakes = {n for n in registered if fds.get(n) == "anon_inode:[eventfd]"}
        if len(registered) == count and listener in registered and len(wakes) == 1:
            return {fd, *wakes}
    return None


def drive(mode, server, log, stack):
    proc = Path(f"/proc/{server.pid}")
    line = lambda: until(log.readline).strip()
    port = int(line())
    initial = descriptors(proc)
    listener, = (n for n, target in initial.items() if target.startswith("socket:"))

    def connect():
        return stack.enter_context(socket.create_connection(("127.0.0.1", port), timeout=3))

    def go():
        server.stdin.write(b"G")
        server.stdin.flush()

    a, b = connect(), connect()
    a.sendall(b"A")
    go()
    assert a.recv(1) == b"A"
    # C does not exist yet: the owner must wait to accept it. In opt-in mode,
    # the same epoll instance holds the listener and both silent handler sockets.
    if mode == "threaded":
        assert "anon_inode:[eventpoll]" not in descriptors(proc).values()
    else:
        worker_fds = until(lambda: parked(proc, listener, 4))
    c = connect()
    c.sendall(b"C")
    assert line() == "queued"
    if mode != "threaded":
        assert until(lambda: parked(proc, listener, 4)) == worker_fds
    assert not select.select([c], [], [], 0)[0], "C ran despite the group cap"
    b.sendall(b"B")
    assert b.recv(1) == b"B" and b.recv(1) == b""
    assert c.recv(1) == b"C" and c.recv(1) == b""

    if mode == "trace-build":
        return -signal.SIGABRT
    assert a.recv(1) == b""  # Closed by the cancelled handler, not by this peer.
    if mode == "error":
        # The child's error already stopped A. The owner is still accepting.
        assert until(lambda: parked(proc, listener, 2)) == worker_fds
        assert connect().recv(1) == b""
    assert line() == "rejoined"
    after = descriptors(proc)
    assert {n: name for n, name in after.items() if name.startswith("socket:")} == {listener: initial[listener]}
    if mode != "threaded":
        assert not worker_fds.intersection(after), "epoll worker leaked fds"
    go()
    if mode != "threaded":
        # Before the first spawn in a fresh narrowed real-I/O group.
        until(lambda: parked(proc, listener, 2))
    d = connect()
    d.sendall(b"D")
    assert d.recv(1) == b"D" and d.recv(1) == b""
    return 0


def main(binary, mode):
    with contextlib.ExitStack() as stack:
        out = stack.enter_context(open("live-out", "w"))
        log = stack.enter_context(open(out.name))
        err = stack.enter_context(open("live-err", "w+"))
        arg = "trace" if mode == "trace-build" else mode
        server = stack.enter_context(probe_child([binary, arg], stdin=subprocess.PIPE, stdout=out, stderr=err))
        try:
            expected = drive(mode, server, log, stack)
            timeout = 3
            if expected == -signal.SIGABRT:
                # Keep the program deadline even if a piped core handler delays reaping.
                wait_for_program_exit(server, time.monotonic() + timeout)
                timeout = 7  # Separate reap budget, within probe.sh's limit on this driver.
            assert server.wait(timeout=timeout) == expected
            err.seek(0)
            diagnostic = err.read()
            if mode == "trace-build":
                assert "resumed accept owner" in diagnostic
                frames = [line.rsplit(maxsplit=1)[0] for line in diagnostic.splitlines() if line.startswith("  in ")]
                assert frames == ["  in live", "  in serve", "  in main"], frames
            else:
                assert not diagnostic
        except BaseException:
            err.seek(0)
            print(f"{binary} {mode}: exit {server.poll()}\n{Path(out.name).read_text()}{err.read()}", file=sys.stderr)
            raise


if __name__ == "__main__":
    main(*sys.argv[1:])

"""Bounded HTTP wire checks with the real server, a silent peer and SIGTERM."""
import contextlib
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import time

POLLIN = 0x001
RDHUP = 0x2000
GRACE_NS = 1_500_000_000  # main.kova


def until(check):
    end = time.monotonic() + 3
    while time.monotonic() < end:
        if result := check():
            return result
        time.sleep(0.002)
    raise AssertionError(f"timed out waiting for {check}")


def descriptors(proc):
    fds = {}
    for p in (proc / "fd").iterdir():
        try:
            fds[int(p.name)] = os.readlink(p)
        except FileNotFoundError:
            pass
    return fds


def registrations(proc, epoll):
    try:
        lines = (proc / "fdinfo" / str(epoll)).read_text().splitlines()
    except FileNotFoundError:
        return {}
    return {int(w[1]): int(w[3], 16) for line in lines if (w := line.split()) and w[0] == "tfd:"}


def recv_exact(peer, expected):
    data = b""
    while len(data) < len(expected):
        chunk = peer.recv(len(expected) - len(data))
        assert chunk, (expected, data)
        data += chunk
    assert data == expected, (expected, data)


def response(stream, status, body):
    line = stream.readline(256)
    assert line == b"HTTP/1.1 " + status + b"\r\n", line
    headers = {}
    for _ in range(16):
        line = stream.readline(1024)
        if line == b"\r\n":
            break
        assert line.endswith(b"\r\n"), line
        name, value = line[:-2].split(b":", 1)
        name = name.lower()
        assert name not in headers, headers
        headers[name] = value.strip()
    else:
        raise AssertionError("too many response headers")
    assert headers[b"content-length"] == str(len(body)).encode() and b"transfer-encoding" not in headers, headers
    assert stream.read(len(body)) == body
    return headers


def drive(server, log, upstream, stack, mode, workers):
    proc = Path(f"/proc/{server.pid}")
    line = until(log.readline)
    assert line.startswith("port "), line
    port = int(line.split()[1])

    def worker_ready():
        fds = descriptors(proc)
        epolls = [n for n, name in fds.items() if name == "anon_inode:[eventpoll]"]
        wakes = [n for n, name in fds.items() if name == "anon_inode:[eventfd]"]
        if len(epolls) == len(wakes) == workers:
            interests = [registrations(proc, epoll) for epoll in epolls]
            if any(len(set(wakes) & set(regs)) != 1 for regs in interests):
                return None
            listener, = (n for n, name in fds.items() if name.startswith("socket:"))
            if sum(listener in regs for regs in interests) == 1:
                return epolls, set(wakes), listener, fds
        return None

    epolls, wakes, listener, baseline = until(worker_ready)
    for fd in {*epolls, *wakes, listener}:
        del baseline[fd]
    # The signal thread, development watchdog and TSan background thread
    # already exist before any clients. Only the shared watcher may start another.
    def tids():
        return {int(p.name) for p in (proc / "task").iterdir()}

    modes = mode.split("-")
    watchdogs = int("dev" in modes)
    aux_threads = 1 + int("tsan" in modes) + watchdogs
    threads = until(lambda: current if len(current := tids()) == workers + aux_threads else None)

    def connect():
        peer = stack.enter_context(socket.create_connection(("127.0.0.1", port), timeout=3))
        stream = stack.enter_context(peer.makefile("rb"))
        return peer, stream

    def request(peer, path):
        peer.sendall(b"GET " + path + b" HTTP/1.1\r\nHost: test\r\n\r\n")

    def arms():
        combined = registrations(proc, watcher)
        for epoll in epolls:
            for fd, mask in registrations(proc, epoll).items():
                combined[fd] = combined.get(fd, 0) | mask
        return {fd: mask for fd, mask in combined.items() if fd not in wakes}

    def simultaneous():
        watches = registrations(proc, watcher)
        if len(watches) != 1:
            return False
        fd, mask = next(iter(watches.items()))
        return (fd != listener and fd not in wakes and mask & RDHUP and not mask & POLLIN
                and any(registrations(proc, epoll).get(fd, 0) & POLLIN for epoll in epolls))

    keep, wire = connect()
    for _ in range(32):
        keep.sendall(b"GET /ping HTTP/1.1\r\nHost: test\r\n\r\n" * 2)
        for _ in range(2):
            assert response(wire, b"200 OK", b"pong\n").get(b"connection") != b"close"
    watcher, = (n for n, name in descriptors(proc).items()
                if name == "anon_inode:[eventpoll]" and n not in epolls)
    flags, = (int(line.split()[1], 8) for line in (proc / "fdinfo" / str(watcher)).read_text().splitlines()
              if line.startswith("flags:"))
    assert flags & os.O_CLOEXEC
    threads = until(lambda: current if len(current := tids()) == workers + aux_threads + 1
                    and threads < current else None)
    # A reused connection keeps its disconnect watch between handlers.
    # It must be the very socket parked for the next request, not the listener.
    until(simultaneous)
    request(keep, b"/timer")
    response(wire, b"202 Accepted", b"timer\n")

    # Keep one connection parked per owner before any of them can retire.
    # The TIDs reported after drain must come from actual exchanges.
    primed = []
    for _ in range(workers - 1):
        peer, stream = connect()
        request(peer, b"/ping")
        response(stream, b"200 OK", b"pong\n")
        primed.append((peer, stream))
    until(lambda: all(set(registrations(proc, epoll)) - wakes - {listener} for epoll in epolls))
    for peer, stream in primed:
        stream.close()
        peer.close()
    wire.close()
    keep.close()
    until(lambda: set(arms()) == {listener})

    body, wire = connect()
    body.sendall(b"POST /echo HTTP/1.1\r\nHost: test\r\nExpect: 100-continue\r\n"
                 b"Content-Length: 5\r\n\r\n")
    assert wire.read(len(b"HTTP/1.1 100 Continue\r\n\r\n")) == b"HTTP/1.1 100 Continue\r\n\r\n"
    # Real ordinary body-read and non-reading watcher interests on the same fd.
    until(simultaneous)
    body.sendall(b"abcde")
    response(wire, b"201 Created", b"abcde")
    wire.close()
    body.close()
    until(lambda: set(arms()) == {listener})

    def downstream(path):
        front, wire = connect()
        request(front, path)
        peer, _ = upstream.accept()
        stack.enter_context(peer)
        peer.settimeout(3)
        recv_exact(peer, path)
        return front, wire, peer

    front, _, silent = downstream(b"/disconnect")
    until(lambda: len(arms()) == 3 and any(mask & RDHUP for mask in arms().values()))
    idle, idle_wire = connect()
    request(idle, b"/ping")
    response(idle_wire, b"200 OK", b"pong\n")
    # The silent peer never sends, and stays open until the handler drops it.
    # Give the watcher non-HTTP unread bytes before FIN: RDHUP must not consume them.
    front.sendall(b"unread")
    front.shutdown(socket.SHUT_WR)
    assert silent.recv(1) == b""
    until(lambda: len(arms()) == 2)

    _, finish_wire, finish_peer = downstream(b"/finish")
    _, cutoff_wire, cutoff_peer = downstream(b"/cutoff")
    until(lambda: len(arms()) == 6 and sum(bool(mask & RDHUP) for mask in arms().values()) == 2)
    assert tids() == threads
    sent = time.monotonic_ns()
    server.send_signal(signal.SIGTERM)
    assert idle_wire.read(1) == b""
    # Accept and the idle head retired; the two active exchanges are still
    # parked with their watchers. The root is now joining, not accepting.
    until(lambda: len(current := arms()) == 4 and listener not in current)
    finish_peer.sendall(b"Y")
    assert response(finish_wire, b"200 OK", b"finished\n")[b"connection"] == b"close"
    assert finish_wire.read(1) == b"" and finish_peer.recv(1) == b""
    assert cutoff_wire.read(1) == b"" and cutoff_peer.recv(1) == b""
    what, *owners = until(log.readline).split()
    owners = {int(tid) for tid in owners}
    assert what == "handlers" and len(owners) == workers and owners <= threads and server.pid in owners
    drained, cutoff_at = until(log.readline).split()
    # Timestamp the handler's return from its cancelled read, not our EOF
    # observation after reading the other exchange's response.
    assert drained == "drained" and int(cutoff_at) - sent >= GRACE_NS, cutoff_at
    baseline[watcher] = "anon_inode:[eventpoll]"
    assert not registrations(proc, watcher)
    assert descriptors(proc) == baseline, (descriptors(proc), baseline)
    # pthread_join can return just before the kernel removes the TID.
    survivors = (threads - owners) | {server.pid}
    until(lambda: (current := tids()) <= survivors and len(current) == len(survivors) - watchdogs)
    print(f"  exchange TIDs: {', '.join(map(str, sorted(owners)))}; fds and remote threads retired")
    server.stdin.write(b"X")
    server.stdin.flush()


def main(binary, mode, workers):
    with contextlib.ExitStack() as stack:
        app = stack.enter_context(socket.socket())
        app.bind(("127.0.0.1", 0))
        app.listen(2)
        app.settimeout(3)
        out = stack.enter_context(open("server.log", "w"))
        log = stack.enter_context(open(out.name))
        err = stack.enter_context(open("server.err", "w+"))
        server = stack.enter_context(subprocess.Popen(
            [binary, f"127.0.0.1:{app.getsockname()[1]}"], stdin=subprocess.PIPE, stdout=out, stderr=err))
        try:
            drive(server, log, app, stack, mode, int(workers))
            assert server.wait(timeout=3) == 0
            err.seek(0)
            assert not err.read()
        except BaseException:
            server.kill()
            server.wait()
            err.seek(0)
            print(f"{binary}: exit {server.returncode}\n{Path(out.name).read_text()}{err.read()}", file=sys.stderr)
            raise


if __name__ == "__main__":
    main(*sys.argv[1:])

#!/usr/bin/env python3
"""Bounded loopback idle/HTTP wake sanity check, not an open-loop benchmark.

Build with the desired CC: `kova build --release --out-dir=. tests/probes/epoll-idle/server/main.kova`.
Run e.g. `taskset -c 3 python3 -B tests/probes/epoll-idle/idle.py --idle 10000
-- taskset -c 2 ./main` (use different physical cores).
"""

import argparse
from contextlib import ExitStack, contextmanager
import ctypes
import http.client
import json
import os
from pathlib import Path
import re
import resource
import selectors
import signal
import socket
import subprocess
import sys
import tempfile
import time

PING = b"GET /ping HTTP/1.1\r\nHost: localhost\r\nAccept-Encoding: identity\r\n\r\n"


def wait_for_port(child, path):
    while True:
        if child.poll() is not None:
            raise RuntimeError(f"server exited before readiness: {child.returncode}")
        try:
            with path.open("rb") as ready:
                data = ready.read(32)
        except FileNotFoundError:
            data = b""
        if b"\n" in data or len(data) == 32:
            match = re.fullmatch(rb"([1-9][0-9]*) ([1-9][0-9]{0,4})\n", data)
            if match is None or int(match[2]) > 65535:
                raise RuntimeError("invalid readiness announcement (expected PID and port)")
            if int(match[1]) != child.pid:
                raise RuntimeError("server PID differs from launched PID; run the server directly or use exec")
            return int(match[2])
        time.sleep(0.01)


@contextmanager
def wall_timeout(seconds, message):
    def expired(_signum, _frame):
        raise TimeoutError(message)

    previous = signal.signal(signal.SIGALRM, expired)
    try:
        signal.setitimer(signal.ITIMER_REAL, seconds)
        yield
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        signal.signal(signal.SIGALRM, previous)


def terminate(signum, _frame):
    raise SystemExit(128 + signum)


def snapshot(pid):
    proc = Path('/proc') / str(pid)
    status = dict(line.split(':', 1) for line in (proc / 'status').read_text().splitlines() if ':' in line)
    return int(status['VmRSS'].split()[0]), int(status['Threads']), len(os.listdir(proc / 'fd'))


def reply(sock):
    with http.client.HTTPResponse(sock) as response:
        response.begin()
        if (response.status != 200 or response.version != 11 or response.will_close
                or response.headers.get_all("Content-Length") != ["5"]
                or response.headers.get_all("Content-Type") != ["text/plain"]
                or "Transfer-Encoding" in response.headers or "Content-Encoding" in response.headers
                or response.read() != b"pong\n"):
            raise RuntimeError("wrong or non-reusable /ping response")


def check(args, pid, port):
    cpu_clock = ctypes.c_int()
    err = ctypes.CDLL(None).clock_getcpuclockid(pid, ctypes.byref(cpu_clock))
    if err:
        raise OSError(err, os.strerror(err))
    with ExitStack() as stack:
        clients = []
        sel = stack.enter_context(selectors.DefaultSelector())
        width = min(args.idle, args.width)
        priming = time.monotonic()
        # In batches of `width`, so a loaded host's wakeup latency is paid per batch, not per socket.
        for first in range(0, args.idle, width):
            batch = [stack.enter_context(socket.create_connection(("127.0.0.1", port)))
                     for _ in range(min(width, args.idle - first))]
            for sock in batch:
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                sock.sendall(PING)
            for sock in batch:
                reply(sock)
                clients.append(sock)
                sel.register(sock, selectors.EVENT_READ)
        prime_s = time.monotonic() - priming
        if sel.select(0.2):
            raise RuntimeError("a primed idle socket is readable (unexpected bytes or EOF)")
        rss, threads, fds = snapshot(pid)
        if fds < args.idle:
            raise RuntimeError("too few server fds for all primed sockets")
        wave = [clients[i * args.idle // width] for i in range(width)]
        start = time.monotonic()
        before = time.clock_gettime_ns(cpu_clock.value)
        for _ in range(args.waves):
            for sock in wave:
                sock.sendall(PING)
            for sock in wave:
                reply(sock)
        cpu_ns = time.clock_gettime_ns(cpu_clock.value) - before
        elapsed = time.monotonic() - start
        # One request at a time: each must wake a server parked with nothing else in flight, so
        # a lost wakeup can't be rescued by another socket's event (batches above can mask one).
        count = min(args.idle, args.lone)
        lone = time.monotonic()
        for i in range(count):
            sock = clients[(i * args.idle + args.idle // 2) // count]
            sock.sendall(PING)
            reply(sock)
        lone_s = time.monotonic() - lone
        if sel.select(0):
            raise RuntimeError("a parked socket became readable during the checked waves")
        return {"idle": args.idle, "width": width, "waves": args.waves, "replies": width * args.waves,
                "prime_s": prime_s, "wave_s": elapsed, "lone": count, "lone_s": lone_s, "server_cpu_us_per_reply": cpu_ns / (1000 * width * args.waves),
                "idle_rss_kib": rss, "idle_threads": threads, "idle_fds": fds}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--idle", type=int, required=True)
    parser.add_argument("--width", type=int, default=64)
    parser.add_argument("--waves", type=int, default=24)
    parser.add_argument("--lone", type=int, default=1000, help="serial requests on parked sockets")
    parser.add_argument("--budget", type=int, default=120,
                        help="seconds for startup, priming, waves and shutdown together")
    parser.add_argument("command", nargs="+", help="server command and args after --")
    args = parser.parse_args()
    if not (1 <= args.idle <= 10000 and 1 <= args.width <= 128 and 1 <= args.waves <= 100
            and 0 <= args.lone <= 10000 and args.budget >= 1):
        parser.error("bounds: idle 1..10000, width 1..128, waves 1..100, lone 0..10000, budget >= 1")
    # Each process keeps one fd per connection. Leave room for the listener,
    # selector, readiness file, and other non-connection descriptors.
    needed = args.idle + 64
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    if soft != resource.RLIM_INFINITY and soft < needed:
        if hard != resource.RLIM_INFINITY and hard < needed:
            parser.error(f"{args.idle} idle connections need RLIMIT_NOFILE >= {needed}; hard limit is {hard}")
        try:
            resource.setrlimit(resource.RLIMIT_NOFILE, (needed, hard))
        except (OSError, ValueError) as err:
            parser.error(f"cannot raise RLIMIT_NOFILE from {soft} to {needed}: {err}")

    pressure = Path("/proc/pressure/cpu")
    signal.signal(signal.SIGTERM, terminate)
    psi_before = pressure.read_text().splitlines()[0]
    with tempfile.TemporaryDirectory(prefix="io-epoll-idle-") as tmp:
        ready = Path(tmp) / "ready"
        child = subprocess.Popen(args.command, env={**os.environ, "BENCH_READY_FILE": str(ready)},
                                 stdin=subprocess.DEVNULL, stdout=sys.stderr, start_new_session=True)
        try:
            # One deadline, no per-step timeouts: on a loaded host a single loopback reply can
            # take seconds, while a lost wakeup never answers and still fails here.
            with wall_timeout(args.budget, f"startup, priming, waves and shutdown exceeded {args.budget} s"):
                result = check(args, child.pid, wait_for_port(child, ready))
                shutdown = time.monotonic()
                child.send_signal(signal.SIGTERM)
                child.wait()
            if child.returncode != 0:
                raise RuntimeError(f"server shutdown status: {child.returncode}")
            result["shutdown_s"] = time.monotonic() - shutdown
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=1)
    print(json.dumps({**result, "cpu_psi_before": psi_before, "cpu_psi_after": pressure.read_text().splitlines()[0]}))


if __name__ == "__main__":
    main()

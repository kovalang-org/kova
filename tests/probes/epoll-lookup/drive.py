"""Unchanged http::serve and http::Client against ephemeral IPv4 loopback."""
import contextlib
import errno
import http.client
import os
import select
import signal
import socket
import subprocess
import sys


def exchange(port, upstream, path, host):
    body = f"response from {host}\n".encode()
    with contextlib.closing(http.client.HTTPConnection("127.0.0.1", port, timeout=3)) as front:
        front.request("GET", path)
        peer, addr = upstream.accept()
        with peer, peer.makefile("rb") as wire:
            peer.settimeout(3)
            assert addr[0] == "127.0.0.1"
            assert wire.readline(1024) == f"GET {path} HTTP/1.1\r\n".encode()
            headers = {}
            for _ in range(16):
                line = wire.readline(1024)
                if line == b"\r\n":
                    break
                name, value = line.split(b":", 1)
                headers[name.lower()] = value.strip()
            else:
                raise AssertionError("too many upstream headers")
            assert headers[b"host"] == f"{host}:{upstream.getsockname()[1]}".encode(), headers
            peer.sendall(b"HTTP/1.1 201 Created\r\nConnection: close\r\nContent-Length: "
                         + str(len(body)).encode() + b"\r\n\r\n" + body)
        with front.getresponse() as response:
            assert response.status == 201 and response.read() == body


def upstream_listener(stack):
    """A listener at 127.0.0.1 whose port is held, unlistened, at ::1 too.

    `localhost` may give ::1 first, and another program's IPv6 listener at the same port
    number (as NFS's lock daemons keep in the ephemeral range) would take the dial and
    answer or reset it. Held but not listening, ::1 refuses, and the dial goes on to
    127.0.0.1 as resolver order has it.
    """
    for _ in range(64):
        upstream = socket.socket()
        upstream.bind(("127.0.0.1", 0))
        held = None
        try:
            held = socket.socket(socket.AF_INET6)
            held.bind(("::1", upstream.getsockname()[1]))
        except OSError as e:
            if held is not None:
                held.close()
            if e.errno == errno.EADDRINUSE:
                upstream.close()
                continue
            # No IPv6 loopback: nothing listens there either.
            if e.errno not in (errno.EAFNOSUPPORT, errno.EADDRNOTAVAIL):
                raise
        else:
            stack.enter_context(held)
        stack.enter_context(upstream)
        upstream.settimeout(3)
        upstream.listen()
        return upstream
    raise AssertionError("no port free at both loopbacks")


def drive(binary, detached):
    with contextlib.ExitStack() as stack:
        upstream = upstream_listener(stack)
        app = subprocess.Popen([binary, str(upstream.getsockname()[1])], stdout=subprocess.PIPE)
        stack.callback(app.wait, 3)
        stack.callback(lambda: app.poll() is None and app.kill())
        stack.enter_context(app.stdout)

        def line(expected=None):
            # No buffered prereads: poll covers every byte, including both gate lines.
            buf = b""
            while not buf.endswith(b"\n"):
                assert len(buf) < 80 and select.select([app.stdout], [], [], 3)[0], buf
                byte = os.read(app.stdout.fileno(), 1)
                assert byte, (buf, app.poll())
                buf += byte
            if expected is not None:
                assert buf == expected + b"\n", (expected, buf)
            return buf

        prefix, port = line().split()
        assert prefix == b"port"
        port = int(port)
        exchange(port, upstream, "/named", "localhost")
        if detached:
            sock = stack.enter_context(socket.create_connection(("127.0.0.1", port), 3))
            sock.sendall(b"GET /hold HTTP/1.1\r\nHost: localhost\r\n\r\n")
            line(b"hold.fixture")
            line(b"native hold")
        # This exchange must finish while NSS remains blocked.
        exchange(port, upstream, "/numeric", "127.0.0.1")
        app.send_signal(signal.SIGTERM)
        if detached:
            line(b"drained before NSS")
            assert sock.recv(1) == b""
        assert app.wait(3) == 0
        assert not select.select([upstream], [], [], 0)[0], "unexpected late TCP connect"


drive(sys.argv[1], sys.argv[2] == "detached")

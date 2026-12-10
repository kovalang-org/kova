#!/usr/bin/env python3
# Usage: https_server.py PORT CHAIN_PEM KEY_PEM
# An HTTP/1.1 server over Python's `ssl` (OpenSSL, TLS 1.3 only) on 127.0.0.1:PORT, for
# openssl.sh's `keep` case: connections kept, two NewSessionTickets sent after each
# handshake (OpenSSL's default), so the client meets records that carry no answer while its
# first request goes. GET /chunked answers `onetwo` in two chunks, GET /connections the
# number of connections that sent a request, any other GET its path without the `/`, and a
# POST the length of its body. Prints `ready` once it listens.
import http.server
import socketserver
import ssl
import sys

port, chain, key = int(sys.argv[1]), sys.argv[2], sys.argv[3]
connections = set()


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def answer(self, body):
        self.send_response(200)
        self.send_header("content-length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        connections.add(self.client_address)
        if self.path == "/chunked":
            self.send_response(200)
            self.send_header("transfer-encoding", "chunked")
            self.end_headers()
            for part in (b"one", b"two"):
                self.wfile.write(b"%x\r\n%s\r\n" % (len(part), part))
            self.wfile.write(b"0\r\n\r\n")
        elif self.path == "/connections":
            self.answer(str(len(connections)).encode())
        else:
            self.answer(self.path[1:].encode())

    def do_POST(self):
        connections.add(self.client_address)
        body = self.rfile.read(int(self.headers["content-length"]))
        self.answer(str(len(body)).encode())


context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.minimum_version = ssl.TLSVersion.TLSv1_3
context.load_cert_chain(chain, key)
# Not http.server's HTTPServer: between binding and listening it looks up the host's name,
# which takes 20 s on some machines (a macOS runner), and a connection meanwhile is refused.
server = socketserver.TCPServer(("127.0.0.1", port), Handler)
server.socket = context.wrap_socket(server.socket, server_side=True)
print("ready", flush=True)
server.serve_forever()

---
id: network
title: TCP and Cryptography
section: recipes
summary: TCP connections and split halves, X.509 certificates, HMAC and signature verification, password hashing and checksums
aliases: [net, tcp, socket, dns, tls, crypto, x509, certificate, secret, hmac, signature, argon2id, password, checksum, crc32, crc32c, adler32]
---

# TCP and Cryptography

- [TCP](#tcp): Open a connection or listen and accept through `std::net`.
- [Length-Prefixed Frames](#length-prefixed-frames): Use `stream::read_exact` for a fixed-size field, not one `read`.
- [Testing TCP](#testing-tcp): Run both TCP peers inside the same simulated world.
- [Certificates](#certificates): Read and verify certificates with `std::x509`.
- [Keys and Verification](#keys-and-verification): Authenticate with HMAC or verify public-key signatures.
- [Passwords](#passwords): Hash and verify passwords with the password API.
- [Checksums](#checksums): Use a checksum for accidental corruption, not authentication.

## TCP

`try net::Connection.open(address, io)` opens a TCP connection. Write the address as `"host:port"`, with brackets around an IPv6 address, as in `"[::1]:443"`. Host name lookup and connection setup use the supplied `io`'s limits. `net::Listener.open` and `listener->accept(io)` serve TCP.

Read and write through one connection, or use `(own conn).split()` to get `net::Halves` with `reader` and `writer` fields for separate tasks. Dropping the writer ends the stream for the peer; dropping both halves closes the socket. See `kova doc http-tls#direct-tls` to secure a TCP connection with TLS.

## Length-Prefixed Frames

For a four-byte big-endian length followed by a body, use `stream::read_exact` for both reads. Null at the header ends the frame loop normally. After the header, even a close before the first body byte is `UnexpectedEof`. Bound the length before allocating; an empty body needs no read.

```kova
import std
import std::stream

pub fn read_frame(from: mut std::Reader, io: std::Io) ?List<u8>!std::IoError {
    var header = [4]u8.filled(0)
    let got: ?[]u8 = try stream::read_exact(mut from, mut header, io)
    if got == null {
        return null
    }
    let n: usize = usize(u32.from_big_endian(got))
    if n > 64 * 1024 {
        return std::IoError.TooLarge
    }
    var body = List<u8>.filled(n, 0)
    if (try stream::read_exact(mut from, mut body, io)) == null {
        return std::IoError.UnexpectedEof
    }
    return body
}
```

## Testing TCP

Open a listener on port 0 with `sim.io()` and read `.port()` before moving the listener into a task. Run a peer in the same `taskgroup` on the simulated network. The peer requests a `std::Stop` when it's done so the server's accept loop exits and the group can join.

Simulated TCP buffers writes without waiting for the peer to read. Use a real socket to test what happens when a slow reader fills the send buffer, including write timeouts caused by that wait.

```kova
import std
import std::net
import std::testing

fn serve_byte(listener: own net::Listener, stop: std::Stop, io: std::Io) !std::IoError {
    var incoming: net::Listener = own listener
    let io_accept: std::Io = io.until(stop)
    for {
        var conn: net::Connection!std::IoError = incoming->accept(io_accept)
        if conn.error == std::IoError.Cancelled && stop.requested() {
            return
        }
        if conn.error != null {
            return conn.error
        }
        try conn->write([42], io)
    }
}

fn check_byte(port: u16, stop: std::Stop, io: std::Io) !std::IoError {
    var conn = try net::Connection.open("127.0.0.1:${port}", io)
    var buf: [1]u8 = [0]
    let got: ?[]u8 = try conn->read(mut buf, io)
    testing::expect(got != null)
    testing::expect(buf[0] == 42)
    stop.request()
}

test "read a byte over TCP" (sim: testing::World) {
    let io: std::Io = sim.io().within(1s)
    let listener = try net::Listener.open("127.0.0.1:0", io)
    let port: u16 = listener.port()
    let stop = std::Stop.new()
    taskgroup (io) {
        try spawn serve_byte(own listener, stop, io)
        try spawn check_byte(port, stop, io)
    }
}
```

## Certificates

`x509::Certificate.parse(der)` reads DER; `x509::parse_pem(text)` reads PEM certificates. Parsing is not verification. `x509::verify(chain, roots, name, at)` verifies against supplied trust roots for the given name and `std::Timestamp`, so verification need not read a clock itself.

## Keys and Verification

`crypto::Secret.from(bytes)` copies key bytes into a secret whose cleanup wipes its storage; `crypto::Secret.random(n, io)` draws a key through `io`. Use `key.hmac(algorithm, message)` to produce a tag and `try key.verify_hmac(algorithm, message, tag)` to verify the entire tag. Don't compare tags with `==`. For other secret byte comparisons use `crypto::constant_time_equal`.

A secret prints as `crypto::Secret(hidden)`, even inside another value, with `:?` or `:#?`, and in test failures. To read the bytes, call `key.bytes()`. That view and the original input print normally, so keep both out of logs and panic messages.

For authenticated encryption, `crypto::AeadKey.new(algorithm, bytes)` makes a key. `key.seal(nonce, aad, plaintext)` includes the tag; `try key.open(nonce, aad, sealed)` checks it before returning the plaintext. Never reuse a 12-byte nonce with the same key. For key derivation see `kova doc crypto::Secret.hkdf`.

For public-key signatures, construct a `crypto::PublicKey` with `rsa`, `p256` or `p384` and call `try key.verify(algorithm, message, signature)`. The `crypto::SignatureAlgorithm` value names the signature family, hash and encoding.

## Passwords

Store the Argon2id record returned by `try crypto::hash_password(password, io)`, not a fast digest. `crypto::verify_password(password, stored)` succeeds without a value or returns an error. `try crypto::password_needs_rehash(stored)` tells you whether a stored record needs updating; check it after a successful verification. The library chooses the salt and work factors and bounds the cost it accepts from a stored record.

## Checksums

`checksum::crc32(bytes)`, `checksum::crc32c(bytes)` and `checksum::adler32(bytes)` are checksums, not authentication. For pieces, create `checksum::Crc32.new()`, `checksum::Crc32c.new()` or `checksum::Adler32.new()`, call `h->update(piece)` for each, then read `h.digest()`.

Adler-32 is zlib’s checksum. Prefer CRC-32C for new formats.

```kova
import std::checksum
import std::testing

test "checksum two pieces" {
    var h = checksum::Crc32c.new()
    h->update("1234")
    h->update("56789")
    testing::expect(h.digest() == checksum::crc32c("123456789"))
}
```

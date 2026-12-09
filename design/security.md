# Security: TLS, cryptography and certificates

Part of the [design brief](README.md). Related: [Effects and cleanup](effects.md) (`std::Io`, `std::IoError`, `net`, clocks, `std::random`), [HTTP](http.md) (the client over `https://`), [C ABI](c-abi.md) (the vendored C), [Encoding](encoding.md#stdchecksum) (`std::checksum`, for accidental corruption).

## TLS

- **The protocol and the certificates are written in Kova, and the primitives are vendored C, formally verified where a verified one exists.** The TLS 1.3 and 1.2 client state machines, X.509 parsing, chains and host names are Kova. AES-GCM on x86-64 Linux, ChaCha20-Poly1305, X25519, P-256, RSA and the hashes come from HACL\* and fiat-crypto, and ML-KEM-768 from mlkem-native (proved free of out-of-bounds access and overflow). All of it is built with `std` through `c::` ([C ABI](c-abi.md)). This is the shape of Rust's rustls and OCaml's ocaml-tls. A peer's bytes are parsed by memory-safe code, and a primitive's constant time rests on vendored C, proved but for the one below, rather than on a compiler `kova` doesn't control.
- **Where a target has no verified implementation of a primitive TLS needs, `std` computes on secrets with constant-time C that is tested, not proved.** That is AES-GCM off x86-64 Linux: BearSSL's bitsliced AES and its GHASH by integer multiplication, which look up no table by a secret and branch on none, with GCM over them in `std`'s own C. It is tested against the specification's examples, Wycheproof and another implementation. Without it those targets would offer ChaCha20-Poly1305 alone, which 107 of 707 top hosts refuse ([Costs accepted](#costs-accepted)).
- **`std` has a TLS client and no server.** A program fetches `https://`, and a server stays plain HTTP behind a proxy that holds the certificate ([HTTP](http.md)). No proxy makes a program's outgoing calls for it, while one in front of a server is common practice. The server side also carries most of the risk: a private key that lives as long as the process, signing that must not leak it through timing, and a handshake any peer can start, parsed in the process that serves every request, where one panic ends them all ([Errors](errors.md#costs-accepted)). Zig's and Odin's standard libraries also ship only a client. A server side can come later without changing any program, because the call that makes a connection names its side.
- **A layer is done when outside test suites pass, never on its writer's word.** The protocol runs against BoringSSL's BoGo client tests and against `openssl s_server`. Certificates run against x509-limbo and in differential runs against Go and OpenSSL. The primitives run against Wycheproof, and a fuzzer runs the parsers on peer bytes. The suites are opt-in, fetched pinned and checksummed, and never kept in the repository.
- **A client connection is `tls::Connection.client(conn, name, roots, io)`.** It takes over (`own`) a `net::Connection` the program opened, checks the certificate for `name` (a host name, or an IP address matched against the certificate's addresses), trusts `roots`, and checks validity at the time of `io`'s world. Like `net::Connection`, it is a `std::Reader` and a `std::Writer`.
- **Every failure is a `std::IoError`, so `try` passes it on unwrapped.** A refused certificate is `CertificateUntrusted`, `CertificateExpired` (whose text names a wrong clock as the usual cause) or `CertificateWrongName`. Any other failure of the handshake or a record is `TlsFailed`, after sending the alert that tells the peer why. A kind holds no reason, so which rule refused isn't shown.
- **close_notify goes out only through `(own conn).close(io)`.** A connection dropped without it simply closes, and the peer reads a truncation. A drop has no `io`, and a write at a drop would wait with no limit. A peer that ends without close_notify is `Reset`.
- **There is no `split()`.** One task reads and writes the connection, because what it reads may owe the peer a reply (a KeyUpdate, an alert). A line protocol that also writes to a TLS connection reads lines into its own buffer, since a `std::BufferedReader` would take the connection for good.
- **Every wait goes through the `io` it is given.** A handshake under `io.within(d)` or `io.until(stop)` ends with `TimedOut` or `Cancelled`. A record is read whole before it is opened, so a stopped read leaves the connection as it was. A write a stop ends partway leaves the connection good only for closing.
- **The client offers what Go 1.26 offers, in Go's order.** TLS 1.3 comes first. TLS 1.2 is used when the server chooses it, and only with ECDHE and an AEAD. The cipher suites are AES-128-GCM, AES-256-GCM and ChaCha20-Poly1305, and the groups X25519MLKEM768, X25519 and P-256. There is no CBC, RSA key exchange, compression, session resumption, early data or renegotiation, and a request for a client certificate is answered with an empty one. KeyUpdate is sent and answered with no call of the program's, before a key's record limit.
- **Key exchange offers the hybrid X25519MLKEM768 first, with X25519 beside it.** Traffic recorded today stays readable to a later quantum computer, and no program asks for a confidentiality property, so a choice left to programs would never be made. Go 1.24+, Chrome, Firefox and OpenSSL 3.5 offer it by default.
- **AES-GCM runs everywhere but on an x86-64 Linux CPU without the instructions of its verified assembly (AES-NI, PCLMULQDQ, AVX and MOVBE). There the client offers ChaCha20-Poly1305 alone.** A server that refuses that is `TlsNeedsAesGcm`, a kind of its own whose text names the CPU and, in a VM, the fix: give the VM the host's CPU type. A program that runs on one machine never panics on the next.
- **The trusted roots are a value.** `tls::Roots.system(io)` reads the bundle `SSL_CERT_FILE` names, or else the first of the usual Linux files. `tls::Roots.parse_pem(text)` holds a program's own roots, and `roots->add_pem(text)` adds one beside the system's.
- **`std::http`'s client speaks `https://` over this client** ([HTTP](http.md)). Its `ClientConfig.roots` is null by default, meaning the system's roots, read at the client's first `https://` request. A program's test points the client at a plain `http://` fake, with the base URL as a parameter. No handshake a program can test completes on a simulated world, because `std` has no server side to sign one. On a simulated world the client holds no roots, so every `https://` request is `CertificateUntrusted`, which tests the error paths.

## Certificates

- **`std::x509` is public, with only what the client and the outside suites' harnesses call**: `x509::Certificate.parse(der)`, `x509::parse_pem(text)`, a certificate's fields and views of its DER, and `x509::verify(chain, roots, name, at)`. The time `at` is a `std::Timestamp` ([Clocks](effects.md#clocks)) and a parameter, so a test can check a chain at any time. The client takes the time from `time::now(io)`, so `sim.set_now` reaches it. The harnesses that run x509-limbo and the differential against Go are programs outside `std`, as Go's `crypto/x509` is public.

## Cryptography

- **`std::crypto` is public, with one name per job, and the algorithm is a value only where it is chosen.**
  - A plain digest is named and fixed-size: `crypto::sha256(b)` is a `[32]u8`, and likewise `sha384`, `sha512`, `sha1` and `md5`. A digest in pieces is `crypto::Sha256.new()`, `h->update(b)`, `h.digest()`.
  - `crypto::HashAlgorithm` names the hash of a keyed or negotiated job. It is not called `Hash`, because `std::Hash` is a map key's hash and a Kova name never means two things.
  - A keyed job is a function of its key, with the algorithm as an argument: `key.hmac(alg, m)` and `try key.verify_hmac(alg, m, tag)`, which checks only a whole tag. `==` on an HMAC is an error whose fix is `verify_hmac`, and `crypto::constant_time_equal` covers other secrets. HKDF is `secret.hkdf(alg, salt, info, n)`.
  - A signature is checked by its key. A `crypto::PublicKey` is made only by constructors that validate it (`rsa`, `p256`, `p384`). `try key.verify(crypto::SignatureAlgorithm.EcdsaSha256Raw, message, signature)` takes one flat name per family, hash and form, as X.509's identifiers and JOSE's `alg` do, and no name exists for a SHA-1 signature.
  - Key material is a `crypto::Secret`, on the heap, whose cleanup wipes it. A move copies only the pointer, so no copy is left behind. `Secret.random(n, io)` draws through `io`, so a simulated world makes the same keys every run.
  - `crypto::CryptoError` kinds say each cause. An unusable AES-GCM is an error, not a panic. Peer bytes never panic; a caller's wrong lengths do.
- **P-384 is checked in Kova over fiat-crypto's verified field arithmetic**, because HACL\* has no P-384 and Let's Encrypt's and Google's ECDSA chains are signed with it. It uses a complete group law (Renes, Costello and Batina, as Go's `nistec`) and runs in variable time, since every input is public. A verify takes about twice the time of Go's or OpenSSL's, a few milliseconds per handshake.

## Passwords

- **Passwords are stored as Argon2id PHC records**: `crypto::hash_password(pw, io)`, `crypto::verify_password(pw, stored)` and `crypto::password_needs_rehash(stored)`. A program can't choose the salt or the cost, and there is no raw derivation. Records are written at RFC 9106's second profile (64 MiB, 3 passes, 4 lanes). A stored record's cost is bounded before any work, so one record can't exhaust a server. A fast digest, even salted, is not for passwords.

## Costs accepted

- **TLS has no outside audit**, so nobody else should rely on it yet, and the project answers its own CVEs.
- **A program can't serve HTTPS itself.** A proxy in front holds the certificate. The hop from the proxy to the program is plain HTTP, so the two share a machine or a private network, and the client's address arrives in a header the proxy sets.
- **The verified C is frozen, and not all of it is proved.** HACL\* takes only fixes, so what it lacks is ours to add around it: P-384's group law, RSA PKCS#1 v1.5, and AES-GCM off x86-64 Linux. Its P-256 proofs rest on lemmas still admitted.
- **AES-GCM off x86-64 Linux has no proof.** Its constant time rests on BearSSL's design and review, and its correctness on tests; it is also far slower than the verified assembly, about 170 MB/s against 6 GB/s on one x86-64 core, which a TLS client's traffic can afford.
- **An x86-64 Linux CPU without the verified assembly's instructions has no AES-GCM.** An old CPU, or a VM's default CPU type, offers only ChaCha20-Poly1305, and a server that refuses it fails the handshake with `TlsNeedsAesGcm`. In one survey that was 107 of the 707 top hosts, Azure's and Microsoft 365's among them.
- **A third vendored library's fixes have to be followed (mlkem-native), and the ClientHello is 1,222 bytes longer**, so it no longer fits one packet once the host name passes 31 bytes.
- **A TLS 1.2 server with a P-384 key is refused by OpenSSL's rules**, because this client offers no P-384 key exchange.

## Alternatives considered

| Idea | Why not |
|---|---|
| TLS through the system's OpenSSL | Cross-compiling and static binaries get harder, and its parsers are the memory-unsafe code most of its worst bugs came from. |
| TLS through a vendored C library, as V vendors mbedTLS | About 130,000 lines of C would parse a peer's bytes in the process, where a slip is memory corruption, not a panic, and its security fixes would be ours to follow. Look again if `std` must serve HTTPS before its own server side exists. |
| AES-GCM off x86-64 Linux through each processor's own AES instructions | An implementation per architecture to vendor and test, where portable C serves every target. ARMv8's would come where measured ([Not yet](#not-yet)). |
| One crypto value for every job, with a `Digest` result, as in ring and WebCrypto | The length moves to run time, and `HashAlgorithm.Sha256.digest` says no more than `sha256`. |
| A type per crypto algorithm only, as in Rust and Zig | A choice stored at run time needs an enum. |

### Not yet

- **TLS's server side**, a certificate and key held by the program under `http::serve`. It would come if programs must serve HTTPS without a proxy. It needs a key that lives as long as the process, signing in constant time, and a handshake parser exposed to any peer.
- **ML-KEM-768 encapsulation.** It comes with the server side, or with a test's own peer that answers the hybrid share.
- **TLS primitives written in Kova**, as Go's are. This needs wide multiplies, SIMD with shuffles and lane conversions ([SIMD vectors](expressions.md#simd-vectors)), and a timing test (dudect) run per compiler and target.
- **TLS client certificates, then session resumption**, when a program needs them. Client certificates come first, since a server that asks for one can't be reached at all.
- **The portable AES-GCM on an x86-64 Linux CPU without AES-NI**, so that every machine offers AES-GCM. It would come with a server or a user that needs AES-GCM on such a CPU.
- **AES-GCM through ARMv8's AES instructions**, where a measurement shows the portable C costs a program time it notices.

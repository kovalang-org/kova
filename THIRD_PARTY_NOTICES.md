# Third-party notices

Kova is licensed under Apache-2.0 WITH LLVM-exception ([LICENSE](LICENSE)). The parts below come from other projects and keep their own licences. Each licence text is in the tree beside the code it covers; this file is the index.

## In the repository

| Part | Where | Licence | Licence text | Source and version |
| --- | --- | --- | --- | --- |
| [Aro](https://github.com/Vexu/arocc), the C front end that reads `c.h` | `vendor/aro/` | MIT | [vendor/aro/LICENSE](vendor/aro/LICENSE) (Zig's, under which Zig 0.17.1 ships this copy) | [vendor/aro/README.md](vendor/aro/README.md), with Kova's patches |
| [mimalloc](https://github.com/microsoft/mimalloc), the bundled heap | `vendor/mimalloc/` | MIT | [vendor/mimalloc/LICENSE](vendor/mimalloc/LICENSE) | 2.2.7, [vendor/mimalloc/README.kova.md](vendor/mimalloc/README.kova.md), with Kova's patches |
| [HACL\*](https://github.com/hacl-star/hacl-star), with karamel's headers and Vale's assembly, for `std::crypto` | `lib/std/crypto/hacl/` | MIT (generated code); Apache-2.0 (the rest) | [LICENSE.txt](lib/std/crypto/hacl/LICENSE.txt) (MIT), [LICENSE](lib/std/crypto/hacl/LICENSE) (Apache-2.0) | [lib/std/crypto/VENDOR.md](lib/std/crypto/VENDOR.md) |
| [fiat-crypto](https://github.com/mit-plv/fiat-crypto), P-384 arithmetic | `lib/std/crypto/fiat/` | MIT OR Apache-2.0 OR BSD-1-Clause | [LICENSE-MIT](lib/std/crypto/fiat/LICENSE-MIT), [LICENSE-APACHE](lib/std/crypto/fiat/LICENSE-APACHE), [LICENSE-BSD-1](lib/std/crypto/fiat/LICENSE-BSD-1) | [lib/std/crypto/VENDOR.md](lib/std/crypto/VENDOR.md) |
| [BearSSL](https://bearssl.org), constant-time AES and GHASH | `lib/std/crypto/bearssl/` | MIT | [LICENSE.txt](lib/std/crypto/bearssl/LICENSE.txt) | 0.6, [lib/std/crypto/VENDOR.md](lib/std/crypto/VENDOR.md) |
| [mlkem-native](https://github.com/pq-code-package/mlkem-native), ML-KEM-768 | `lib/std/crypto/mlkem/` | Apache-2.0 OR ISC OR MIT | [LICENSE](lib/std/crypto/mlkem/LICENSE) | 2.0.0, [lib/std/crypto/VENDOR.md](lib/std/crypto/VENDOR.md) |
| [musl](https://musl.libc.org)'s `libm`, for `std::math` | `lib/std/math/musl/` | MIT; Sun Microsystems' and Arm Limited's notices are kept in the files that carry them | [COPYRIGHT](lib/std/math/musl/COPYRIGHT) | 1.2.5, [lib/std/math/VENDOR.md](lib/std/math/VENDOR.md) |
| [Monocypher](https://monocypher.org)'s Argon2, for password storage | `lib/std/password_kdf/monocypher/` | BSD-2-Clause OR CC0-1.0 | [LICENCE.md](lib/std/password_kdf/monocypher/LICENCE.md) | 4.0.3, [lib/std/password_kdf/VENDOR.md](lib/std/password_kdf/VENDOR.md) |

## Taken from Zig when `kova` is built

`kova` is built with Zig 0.17.1, and the build takes these from Zig's installation rather than from this repository:

- Zig's standard library, compiled into `kova`, and compiler-rt: MIT, © Zig contributors.
- musl's C library and headers, linked into the static programs `kova` writes for Linux: MIT, © Rich Felker et al.
- The Linux kernel's user-space API headers, read by `c.h` when building for Linux: GPL-2.0 WITH Linux-syscall-note, which allows programs to include them without the GPL applying to the program.

Their licence texts are those in Zig's distribution. A release of `kova` ships them beside the binary.

## In the programs `kova` builds

A program built by `kova` contains Kova's own standard library and runtime, which the LLVM exception lets you distribute without attribution. Where a program links them, it also contains musl's C library, mimalloc, and, when it uses the corresponding `std` module, the code listed above for `std::math`, `std::crypto` (also reached through `std::x509` and `std::tls`) and password storage. All of these are under permissive licences that require keeping their copyright notices in what you distribute.

## Benchmarks and tests

Not part of `kova` or of the programs it builds:

- `bench/lox/`: Lox interpreters in the design of [Crafting Interpreters](https://craftinginterpreters.com): MIT, [bench/lox/LICENSE](bench/lox/LICENSE).
- `bench/mandelbrot/`, `bench/nbody/`, `bench/spectralnorm/`, `bench/trees/`: ports of [Computer Language Benchmarks Game](https://benchmarksgame-team.pages.debian.net/benchmarksgame/) programs: BSD-3-Clause, the `LICENSE` in each directory.
- `bench/ape/`: ports of [ape](https://github.com/AaronCQL/ape), a task-board tool, with its embedded text (`framework/`) and test data copied unchanged: MIT, the `LICENSE` in each port's directory.
- `bench/raytrace/`: the final scene of [Ray Tracing in One Weekend](https://raytracing.github.io): CC0-1.0.
- Test vectors from [Project Wycheproof](https://github.com/C2SP/wycheproof) (Apache-2.0) and public root certificates (such as ISRG Root X2) appear in tests. The TLS conformance suites the tools fetch (BoringSSL's, x509-limbo, Wycheproof) are downloaded when run, not kept here.

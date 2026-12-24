# Kova

**The native language for agent swarms. Build dozens of worktrees with sub-second edit loops at a fraction of the RAM and disk. Memory-safe, no GC, direct C interop, and as fast as C.**

> [!IMPORTANT]
> Kova is experimental. The syntax and standard library may change without notice. Currently, only Linux (x86-64, arm64) and macOS (Apple silicon) are supported. See [Status](#status).

## Quick Start

Install the latest release:

```sh
curl -fsSL https://raw.githubusercontent.com/kovalang-org/kova/main/install.sh | sh
```

Run it again to update: running commands keep the version they started with. To uninstall, delete `~/.local/bin/kova`, then `~/.kova`.

Then, write and run a program:

```sh
kova init hello && cd hello
kova run    # Hello, Kova!
kova test
```

**For agents**: start at `kova doc`, which contains all the docs necessary to write idiomatic Kova.

## The Problem

Languages created pre-AI were made for a single human writer, developing and waiting on a single build. Meanwhile, most of the newer languages targeted at agent writers focus on how to make them write better (esoteric syntax, token-saving tricks, or proofs). We think that as agents continue to get smarter and cheaper, these are the wrong things to optimise for.

Running a swarm of agents exposes three limits that even smarter agents cannot fix:

1. **Resource-hungry compilers limit work**: compilers that saturate CPU/RAM/disk limit how many agents you can actually run in parallel on a single machine.
2. **Long build/test time slows agent velocity**: large codebases take up to minutes on existing languages just to compile, and tests run even longer.
3. **Review becomes the bottleneck**: agents write more diffs than people can read, and languages with many ways to do the same job make every diff slower to review.

## The Solution

Kova optimises the whole stack (formatter, compiler, test runner, language design etc.) around running a swarm of agent writers on a single machine, each with their own git worktrees and dev loops (edit, build, test):

- **Lightweight native builds**: custom compiler backend and linker, without relying on LLVM.
- **Cached builds and tests**: an edit has only what it can affect checked and compiled again, an unchanged program isn't built again, and a passed test reruns only when a change reaches its code.
- **Tight dev loop, strict release gate**: dev builds format your code and treat errors in unreached code as warnings, so tests still run mid-refactor; `--release` turns the warnings into errors.

All of that, in a complete native language:

- **C speed with checks on**: release builds match C across 9 measured workloads, even with integer overflow and bounds checks on.
- **Memory safety without GC or lifetime annotations**: simplified single-owner value semantics with borrow checking; anything unchecked is marked with `c::` or `ptr::`.
- **Structured concurrency without coloured functions**: plain blocking code runs on epoll fibers (Linux) or native threads (macOS); no `async`/`await`.
- **Deterministic simulation tests**: `testing::World` simulates disk, network, clocks and task scheduling from a seed; a failing test prints the exact command to replay it.
- **Direct C interop**: `import c` reads a plain `c.h` header (no bindings or `unsafe` blocks); `export fn` builds a C library together with its header.
- **One binary, no toolchain**: `kova` is the formatter, checker, test runner, package manager and docs; pure Kova programs build without any other external deps, and `--target` cross-compiles to any supported platform.
- **Batteries-included standard library**: HTTP server/client, TLS 1.3/1.2 client, X.509, crypto/Argon2id, JSON, SIMD vectors, RE2 regex, files, processes, flags, and more.
- **Offline docs with cross-language search**: agents learn how to write Kova directly from `kova doc`; built-in lexical search allows agents to find concepts easily.

For the full design rationale and tradeoffs behind every decision, see [design/README.md](design/README.md).

## What Kova Looks Like

Kova is designed for agents to write and for humans to review.

### For The Human Reader

```rust
fn (c: mut Cache)->load(path: String, io: std::Io) !std::IoError {
    // `io`: explicit IO capability given to `open`
    var file = try fs::FileReader.open(path, io)

    // `->`: `file` is mutated when `read_all` is called
    let body: String = try file->read_all(64 * 1024, io)

    // `own`: `body` is moved into `put`
    c.entries->put(path.clone(), own body)

    // `try`: the `print` function may fail
    try stdout::print("cached ${c.entries.len()} files\n", io)
}
```

Kova maximises information locality, allowing readers to understand the intent without having to jump to another file:

- **`.` reads, `->` mutates**: no need to read the method definition to know whether a call modifies state.
- **Moves and copies are explicit**: non-plain data moves with `own` and copies/allocates with `.clone()`; plain data (primitives, and structs of them) always copies freely.
- **No hidden effects or control flow**: no exceptions, mutable globals, or default arguments; if a function doesn't take `std::Io`, it cannot do I/O (aside from C calls, which are marked with `c::`).
- **Errors are shown clearly**: the `try` keyword shows where errors might occur.

### For The Agent Writer

Kova enforces one canonical way per job. Take the following snippet:

```rust
import std
import std::stdout

fn shout(s: String) String {
    return s + "!"
}

fn main(io: std::Io) !std::IoError {
    try stdout::print(shout("hello"), io)
}
```

Running `kova check` shows the exact fix that's needed:

```console
$ kova check shout.kova
shout.kova:5:14: error[string-join]: `+` doesn't join strings: a new `String` is made by interpolation, which allocates where it is written
        return s + "!"
                 ^
  fix: write `"${s}!"`

1 error
```

Running `kova check --apply=string-join shout.kova` applies the fix automatically. Because the compiler enforces one style, every agent writes the same Kova that you eventually review.

## Benchmarks

### Build Performance

This benchmark spawns 16 concurrent git worktrees of a 50K-line program on a 12-thread machine. Each worktree runs tests and makes 20 edits with a test run after each, using each language's default commands.

| | Kova | C++ | Rust | Zig | Go | Blood |
| --- | --- | --- | --- | --- | --- | --- |
| Wall time | **7.79 s**<br>(1×) | 252 s<br>(32×) | 68.6 s<br>(8.81×) | 101 s<br>(13×) | 411 s<br>(53×) | 43.0 s<br>(5.52×) |
| CPU time | **85.5 s**<br>(1×) | 2,860 s<br>(33×) | 778 s<br>(9.10×) | 1,130 s<br>(13×) | 4,640 s<br>(54×) | 483 s<br>(5.65×) |
| Peak memory | **0.951 GiB**<br>(1×) | 11.9 GiB<br>(13×) | 4.65 GiB<br>(4.89×) | 2.37 GiB<br>(2.49×) | 4.98 GiB<br>(5.24×) | 4.42 GiB<br>(4.64×) |
| Disk (uncompressed) | **35.3 MiB**<br>(1×) | 962 MiB<br>(27×) | 2,140 MiB<br>(61×) | 10,200 MiB<br>(288×) | 6,490 MiB<br>(184×) | 1,930 MiB<br>(55×) |
| Disk (btrfs, zstd) | **4.05 MiB**<br>(1×) | 188 MiB<br>(46×) | 980 MiB<br>(242×) | 14,600 MiB<br>(3,614×) | 891 MiB<br>(220×) | not read |

Reading worktrees one at a time counts data they share more than once. Blood's do share data, so its total in the last row is not read; Zig's couldn't be checked, so its total there may be too high.

For methodology and reproduction steps, see [SWARM-HEADLINE.md](bench/results/SWARM-HEADLINE.md) and [bench/build_compare/REPORT.md](bench/build_compare/REPORT.md#50k-development-loop).

### Runtime Performance

This benchmark takes the geometric mean across 9 different workloads (`sort`, `map`, `lru`, `trees`, `sieve`, `raytrace`, `nbody`, `spectralnorm`, `mandelbrot`), all written as idiomatic code using only the standard library *without* any fine tuning.

| | Kova | C | C++ | Rust | Zig | Go |
| --- | --- | --- | --- | --- | --- | --- |
| CPU time | 1× | 1.06× | 1.13× | 1.00× | **0.98×** | 1.51× |
| Peak memory | 1× | 1.59× | 1.68× | 1.59× | **0.73×** | 1.93× |

For methodology and reproduction steps, see [HEADLINE.md](bench/results/HEADLINE.md).

## Built with Kova

- **[kstash](https://github.com/kovalang-org/kstash)**: an embedded Kova and C library for caching build artifacts on disk, safe to share between many processes on one machine. With 12 build processes sharing one cache, its cache work per edit was ~3× faster than SQLite and ~1.2× faster than LMDB, while writing 23–43× fewer bytes.
- **[raft](https://github.com/kovalang-org/raft)**: the Raft consensus library from [etcd-io/raft](https://github.com/etcd-io/raft), ported to Kova. About 30 agents that had never seen Kova before wrote the port in parallel in about 2 hours, learning it from `kova doc` and the compiler's errors.

## Status

- **Experimental**: breaking changes are expected before v1.
- **Platforms**: Linux (x86-64, arm64) and macOS (Apple silicon). Windows is planned.
- **Not security-audited**: `std::tls` is Kova's own implementation, on top of vendored C crypto primitives: formally verified HACL\*, fiat-crypto, Vale, and mlkem-native, plus constant-time BearSSL AES-GCM and SHA-Intrinsics' SHA-256 on arm64.
- **Issues only, no PRs for now**: bug reports are the most helpful, especially valid programs that fail to build and compiler errors that suggest a wrong fix. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Docs

- [docs/overview.md](docs/overview.md): language guides and recipes served by `kova doc`.
- [bench/README.md](bench/README.md): benchmark suite, results, and how to reproduce them.
- [design/README.md](design/README.md): Kova's design and every language decision with its tradeoffs.

## License

Licensed under Apache-2.0 WITH LLVM-exception ([LICENSE](LICENSE)). Vendored third-party code keeps its own licence ([THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)).

# Kova

**A native systems language for agents to write and humans to review. Memory-safe, C-class speed, and light enough for dozens of parallel builds on one machine.**

> [!IMPORTANT]
> Kova is experimental: syntax and standard library APIs change without notice. Currently, only Linux (x86-64, arm64) and macOS (Apple silicon) are supported. See [Status](#status).

Kova's goals are, in priority order:

1. **Fast and efficient builds**: native compiler backend/linker (no LLVM) with low CPU/RAM/disk usage, allowing many agents to build efficiently across multiple git worktrees simultaneously.
2. **Optimised for agent writers and human readers**: strict formatter and checker enforce one canonical way of writing and reading code.
3. **C-class runtime performance**: runtime speed goals close to C, with safety checks in release builds (integer overflow, bounds etc.).
4. **Direct C interop with no separate runtime**: import C libraries directly into Kova, or export C ABI compatible libraries.

With 16 tasks running concurrently on one 12-thread machine, Kova finishes ~8.5x faster than Rust and 51x faster than Go, using at least 13x less disk space. See [Benchmarks](#benchmarks).

## Quick Start

Install the latest release:

```sh
curl -fsSL https://raw.githubusercontent.com/kovalang-org/kova/main/install.sh | sh
```

Then, write and run a program:

```sh
kova init hello && cd hello
kova run    # Hello, Kova!
kova test
```

**For agents**: start at `kova doc`, which contains all the docs necessary to write idiomatic Kova.

## The Problem

Existing languages were designed for a single human writer waiting on a single build, which leads to the following issues when using swarms of agent writers:

1. **Resource-hungry compilers limit work**: compilers that saturate CPU/RAM/disk limit how many agents you can actually run in parallel on a single machine.
2. **Long build/test time slows agent velocity**: large codebases take up to minutes on existing languages just to compile, and tests run even longer.
3. **Optimising for writing is at odds with optimising for reading**: existing languages optimise for writing and have multiple different ways to do a similar job, making reviews much more difficult.

## The Solution

Kova optimises the whole stack (formatter, compiler, test runner, language design etc.) around running a swarm of agent writers on a single machine, each with their own git worktrees and dev loops (edit, build, test):

- **Lightweight native builds**: custom compiler backend and linker without relying on LLVM.
- **Incremental builds and test runs**: dev builds and tests are cached efficiently, and reruns only when affected by code changes.
- **Tight dev loop, strict release gate**: dev builds format your code and treat errors in unreached code as warnings, so tests still run mid-refactor; `--release` turns the warnings into errors.

All of that without giving up what systems code actually needs:

- **Memory safety without GC or lifetime annotations**: simplified single-owner value semantics with borrow checking; anything unchecked is marked with `c::` or `ptr::`.
- **Structured concurrency without coloured functions**: plain blocking code runs on epoll fibers (Linux) or native threads (macOS); no `async`/`await`.
- **Deterministic simulation tests**: `testing::World` simulates disk, network, clocks and task scheduling from a seed; tests which fail provide the exact command to replay it.
- **Direct C interop**: `import c` reads a plain `c.h` header (no bindings or `unsafe` blocks); `export fn` builds a C library together with its header.
- **One binary, no toolchain**: `kova` is the formatter, checker, test runner, package manager and docs; pure Kova programs build without any other external deps, and `--target` cross-compiles to any supported platform.
- **Batteries-included standard library**: HTTP server/client, TLS 1.3/1.2 client, X.509, crypto/Argon2id, JSON, SIMD vectors, RE2 regex, files, processes, flags, and more.
- **Offline docs with cross-language search**: agents learn how to write Kova directly from `kova doc`; in-built lexical search allows agents to find concepts easily.

For the full design rationale and tradeoffs behind every decision, see [design/README.md](design/README.md).

## What Kova Looks Like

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

Kova's goal is to maximise information locality, allowing readers to understand the intent without having to jump to another file:

- **`.` reads, `->` mutates**: no need to read the method definition to know whether a call modifies state.
- **Moves and copies are explicit**: non-plain data moves with `own` and copies/allocates with `.clone()`; plain data (primitives, and structs of them) always copies freely.
- **No hidden effects or control flow**: no exceptions, mutable globals, or default arguments; if a function doesn't take `std::Io`, it cannot do I/O (aside from C calls, which are marked with `c::`).
- **Errors are shown clearly**: the `try` keyword shows where errors might occur.

### For The Agent Writer

Kova enforces one canonical way per job, and gives the exact fix where possible. Take the following snippet, which contains syntax errors:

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

Running `kova check --apply=string-join shout.kova` applies the fix automatically. The same goes for habits from other languages: `while`, `x++`, `let mut` and `a ? b : c` are all compile errors that show the Kova way, and every automatic fix is checked by the compiler's own test suite.

Because the compiler enforces one style, every agent writes the same Kova that you eventually review.

## Benchmarks

### Build Performance

This benchmark runs 16 tasks concurrently in separate git worktrees on one 12-thread machine, all working on the same ~50K LOC program (501 tests, standard library only).

Each task creates a worktree, runs tests, and makes 20 edits with a test run after each, using each tool's default commands (`kova test`, `cargo test`, `go test ./...`, `zig build test`, CMake with CTest). Disk is what the 16 worktrees and the tools' caches hold at the end of those edits.

Median of 3 rounds, lower is better:

| 16 tasks at once | Kova | Rust | Go | Zig | C++ |
| --- | --- | --- | --- | --- | --- |
| Wall time till last task | **8.03 s**<br>(1×) | 68.6 s<br>(8.55×) | 411 s<br>(51×) | 101 s<br>(13×) | 252 s<br>(31×) |
| CPU time, all tasks | **90.2 s**<br>(1×) | 778 s<br>(8.63×) | 4,640 s<br>(51×) | 1,130 s<br>(12×) | 2,860 s<br>(32×) |
| Peak memory, all processes | **1.08 GiB**<br>(1×) | 4.65 GiB<br>(4.29×) | 4.98 GiB<br>(4.60×) | 2.37 GiB<br>(2.19×) | 11.9 GiB<br>(11×) |
| Disk, all tasks (uncompressed) | **71.7 MiB**<br>(1×) | 2,140 MiB<br>(30×) | 6,490 MiB<br>(91×) | 10,200 MiB<br>(142×) | 962 MiB<br>(13×) |
| Disk (btrfs, zstd) | **11.1 MiB**<br>(1×) | 980 MiB<br>(89×) | 891 MiB<br>(80×) | 14,600 MiB<br>(1,322×) | 188 MiB<br>(17×) |

Method, fairness notes, step-by-step and release-build numbers, and reproduction commands: [SWARM-HEADLINE.md](bench/results/SWARM-HEADLINE.md) and [bench/build_compare/REPORT.md](bench/build_compare/REPORT.md#50k-development-loop).

### Runtime Performance

Kova compiles straight to native code with its own backend and linker.

Kova's release builds (`kova build --release`), with runtime checks on, run even with Zig and Rust across all 9 single-input workloads with a hand-written C port (`sort`, `map`, `lru`, `trees`, `sieve`, `raytrace`, `nbody`, `spectralnorm`, `mandelbrot`): on the geometric mean of the workloads, Zig takes 1.00× Kova's CPU time and Rust 1.02×. C takes 7% more, C++ 14% more and Go 1.53×. Every program is the ordinary one in its language, with its standard library only and nothing tuned ([how the ports are written](bench/README.md#how-ports-are-written)).

| Geometric mean of 9 workloads | Kova | C | C++ | Rust | Zig | Go |
| --- | --- | --- | --- | --- | --- | --- |
| CPU time | **1×** | 1.07× | 1.14× | 1.02× | **1.00×** | 1.53× |
| Peak memory | 1× | 0.99× | 1.05× | 0.98× | **0.44×** | 1.21× |

Per workload the spread is wide: the other languages take from 0.43× Kova's CPU time (Zig's sieve, on its standard bit set) to 3.72× (Go's sort), and Kova is faster than each of them on 5 to 8 of the 9 workloads and slower on 1 to 3. Zig's low peak memory comes mostly from two things: its programs need no C library, so on the four numeric workloads its process holds under 1 MiB where the others hold about 2–4 MiB, and its sieve stores a bit per number where Kova's stores a byte (6.55 MiB against 48.2 MiB).

Method, per-workload tables, build flags, what each language checks at run time, and variance across rounds: [HEADLINE.md](bench/results/HEADLINE.md).

## Status

- **Experimental**: breaking changes are expected before v1.
- **Platforms**: Linux (x86-64, arm64) and macOS (Apple silicon). Windows is planned.
- **Not security-audited**: `std::tls` is Kova's own implementation, on top of vendored C crypto primitives: formally verified HACL\*, fiat-crypto, Vale, and mlkem-native, plus constant-time BearSSL AES-GCM on arm64.
- **Issues only, no PRs for now**: bug reports are the most helpful, especially valid programs that fail to build and compiler errors that suggest a wrong fix. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Docs

- [docs/overview.md](docs/overview.md): language guides and recipes served by `kova doc`.
- [bench/README.md](bench/README.md): benchmark suite, results, and how to reproduce them.
- [design/README.md](design/README.md): Kova's design and every language decision with its tradeoffs.

## License

Licensed under Apache-2.0 WITH LLVM-exception ([LICENSE](LICENSE)). Vendored third-party code keeps its own licence ([THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)).

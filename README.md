# Kova

**A native systems language for agents to write and humans to review. Memory-safe, C-class speed, and light enough for dozens of parallel builds on one machine.**

> [!IMPORTANT]
> Kova is experimental: syntax and standard library APIs change without notice. Currently, only Linux (`x86-64`, `arm64`) and macOS (Apple silicon) are supported. See [Status](#status).

Kova's goals are (in priority order):

1. **Fast and efficient builds**: native compiler backend/linker (no LLVM) with low CPU/RAM/disk usage, allowing many agents to build efficiently across multiple git worktrees simultaneously.
2. **Optimised for agent writers and human readers**: strict formatter and checker enforce one canonical way of writing and reading code.
3. **C-class runtime performance**: runtime speed goals close to C, with safety checks in release builds (integer overflow, bounds etc.).
4. **Direct C interop with no separate runtime**: import C libraries directly into Kova, or export C ABI compatible libraries.

With 16 tasks running concurrently on one 12-thread machine, Kova finishes ~3x faster than Rust and 18x faster than Go, using at least 20x less disk space. See [Benchmarks](#benchmarks).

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

- **Lightweight native builds**: own compiler backend and linker (no LLVM); only code reached by a test or `main` gets compiled.
- **Incremental test runs**: `kova test` caches test runs and only reruns tests that are affected by code changes.
- **Tight dev loop, strict release gate**: `kova check` auto-formats (zero-config, diff-friendly), and treats errors in unreached code as warnings so tests still run mid-refactor; `--release` turns them into errors; `--sanitize` (ASan/LSan/UBSan) and `--sanitize=thread` (TSan) are also supported (requires `clang`).

All of that without giving up what systems code actually needs:

- **Memory safety without GC or lifetime annotations**: simplified single-owner value semantics with borrow checking that also rules out data races; overflow and bounds checks stay on in release builds; anything unchecked is marked with `c::` or `ptr::` on the line.
- **Structured concurrency without coloured functions**: plain blocking code runs on epoll fibers (Linux) or native threads (macOS); no `async`/`await`.
- **Deterministic simulation tests**: `testing::World` simulates disk, network, clocks and task scheduling from a seed; a failing test prints the exact command to replay it.
- **Direct C interop**: `import c` reads a plain `c.h` header (no bindings or `unsafe` blocks); `export fn` builds a C library together with its header.
- **One binary, no toolchain**: `kova` is the formatter, checker, test runner, package manager and docs; pure Kova programs build without any other external deps, and `--target` cross-compiles to any supported platform.
- **Batteries-included standard library**: HTTP server/client, TLS 1.3/1.2 client, X.509, crypto/Argon2id, JSON, SIMD vectors, files, processes, flags, and more.
- **Offline docs with cross-language search**: agents learn how to write Kova directly from `kova doc`; in-built lexical search allows agents to find concepts easily.

For the full design rationale and tradeoffs behind every decision, see [design/README.md](design/README.md).

## What Kova Looks Like

### For The Human Reader

Every notation shows something that a reviewer would otherwise have to look at another file for. No notation means nothing special is happening.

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

- **`.` reads, `->` mutates**: no need to jump to a method definition to know whether a call modifies state.
- **Moves and copies are explicit**: non-plain data moves with `own` and copies/allocates with `.clone()`; plain data (primitives, and structs of them) always copies freely.
- **No hidden effects or control flow**: no exceptions, mutable globals, or default arguments; if a function doesn't take `std::Io`, it cannot do I/O (aside from C calls, which are marked with `c::`).
- **Potential errors are shown clearly**: the `try` keyword shows where errors might occur.

### For The Agent Writer

Kova enforces one canonical way per job, and gives the exact fix where possible:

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

Each task creates a worktree, runs tests, and makes 20 edits with a test run after each, using each tool's default commands (`kova test`, `cargo test`, `go test ./...`).

Median of 3 rounds, lower is better:

| 16 tasks at once | Kova | Rust | Go |
| --- | --- | --- | --- |
| Wall time till last task | **22.8 s**<br>(1×) | 67.7 s<br>(2.96×) | 402 s<br>(18×) |
| CPU time, all tasks | **265 s**<br>(1×) | 773 s<br>(2.92×) | 4,560 s<br>(17×) |
| Peak memory, all processes | **2.61 GiB**<br>(1×) | 4.51 GiB<br>(1.73×) | 5.15 GiB<br>(1.98×) |
| Disk, all tasks (uncompressed) | **114 MiB**<br>(1×) | 2.17 GiB<br>(20×) | 6.42 GiB<br>(58×) |
| Disk (btrfs, zstd) | **10.6 MiB**<br>(1×) | 999 MiB<br>(94×) | 970 MiB<br>(91×) |

_Note 1_: Go still wins a single-task release build (`0.13 s` vs Kova's `0.88 s` and Rust's `11.6 s`) since `go build` reuses cached dev packages rather than running a separate release optimiser.

_Note 2_: The Rust baseline is a single crate with no dependencies (workspaces rebuild less per edit, while real dependencies add per-worktree compile time and disk). `kova test` also replays pure tests across worktrees when reachable code is unchanged.

Full single-task, release-build, step-by-step numbers, fairness notes, and reproduction commands: [SWARM-HEADLINE.md](bench/results/SWARM-HEADLINE.md) and [bench/build_compare/REPORT.md](bench/build_compare/REPORT.md#50k-development-loop).

### Runtime Performance

Kova compiles straight to native code with its own backend and linker.

Across all 9 single-input workloads with a hand-written C port (`sort`, `map`, `lru`, `trees`, `sieve`, `raytrace`, `nbody`, `spectralnorm`, `mandelbrot`), release builds (`kova build --release`) are within ~4% of hand-written C (`clang -O2`) on the median workload:

| Median of 9 workloads | Kova | C | Rust | Go |
| --- | --- | --- | --- | --- |
| CPU time | 1× | **0.96×** | 1.03× | 1.55× |
| Peak memory | 1× | **0.96×** | 1.01× | 1.31× |

_Note_: Kova keeps its runtime checks on in these builds (integer overflow, bounds, narrowing conversions, shift amounts, division by zero). Rust and Go release builds wrap on integer overflow, and C does not have any checks at all.

Full per-workload tables, build flags, and variance across rounds: [HEADLINE.md](bench/results/HEADLINE.md).

## Status

- **Experimental**: breaking changes are expected before v1.
- **Platforms**: Linux (`x86-64`, `arm64`) and macOS (Apple silicon). Windows is planned.
- **Not security-audited**: `std::tls` is Kova's own implementation, on top of vendored C crypto primitives: formally verified HACL\*, fiat-crypto, Vale, and mlkem-native, plus constant-time BearSSL AES-GCM on arm64.
- **Issues only, no PRs for now**: bug reports are the most helpful, especially valid programs that fail to build and compiler errors that suggest a wrong fix. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Docs

- [docs/overview.md](docs/overview.md): agent-facing language guides and recipes served by `kova doc`.
- [bench/README.md](bench/README.md): benchmark suite, full results, and how to reproduce them.
- [design/README.md](design/README.md): who Kova is for, goals, principles, and every language decision with its tradeoffs.

## License

Licensed under Apache-2.0 WITH LLVM-exception ([LICENSE](LICENSE)). Vendored third-party code keeps its own licence ([THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)).

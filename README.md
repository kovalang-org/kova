# Kova

**Ridiculously fast to compile *and* run. A memory-safe native programming language with a tiny build footprint. First-class C interop. No GC. No LLVM.**

<p align="center">
<a href="bench/build_vs_run/README.md">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="bench/results/build-vs-run/chart-dark.svg">
  <img src="bench/results/build-vs-run/chart-light.svg" width="640" alt="Compile speed against run speed of JSON filters written in Kova, C, Rust, Go and Blood, relative to jq. kjq, written in Kova, compiles 68x faster than jq and runs 14x faster. The times are in the first table under Benchmarks.">
</picture>
</a>
</p>

JSON filtering with `kjq` (Kova), `jq` (C), `jaq` (Rust), `gojq` (Go) and `bjq` (Blood). Speed by wall time relative to `jq`, using cold release builds. See [Benchmarks](#benchmarks).

> [!IMPORTANT]
> Kova is in early beta: the syntax and standard library may have breaking changes. Linux, macOS, Windows, and WASM are currently supported. See [Status](#status).

## Quick Start

**Install on macOS (Apple silicon) or Linux (x86-64, arm64)**:

```sh
curl -fsSL https://kovalang.org/install.sh | sh
```

**Install on Windows 11 (x86-64, arm64) or Windows Server 2025 (x86-64)**:

```powershell
irm https://github.com/kovalang-org/kova/releases/latest/download/install.ps1 | iex
```

**Write and run a program**:

```sh
kova init hello
cd hello
kova run    # Hello, Kova!
kova test
```

**For agents**: start at `kova doc`, which contains all the docs necessary to write idiomatic Kova.

## Features

- **Lightweight native builds**: custom compiler backend and linker, without relying on LLVM.
- **Cached builds and tests**: large development builds reuse unchanged code. On Linux, macOS and Windows, an unchanged native build can reuse the whole executable, even in release mode. Development tests can reuse a pass when their inputs are unchanged; tests with live I/O always run.
- **Tight dev loop, strict release gate**: dev builds format your code and treat errors in unreached code as warnings, so tests still run mid-refactor; `--release` turns the warnings into errors.
- **Native speed with checks on**: release builds match C across 9 small workloads, even with integer overflow and bounds checks on. Real programs do well too: `kjq` runs 14x faster than `jq` on 38 public benchmarks, and `kmark` 2x faster than `md4c`.
- **Memory safety without GC or lifetime annotations**: simplified single-owner value semantics with borrow checking; anything unchecked is marked with `c::` or `ptr::`.
- **Structured concurrency without coloured functions**: plain blocking code runs on epoll fibers (eligible Linux programs) or native threads (including macOS and Windows); no `async`/`await`.
- **Deterministic simulation tests**: `testing::World` simulates disk, network, clocks and task scheduling from a seed; a failing test prints the exact command to replay it.
- **First-class C interop**: `import c` reads a plain `c.h` header (no bindings or `unsafe` blocks); `export c fn` builds a C library together with its header.
- **One install, no separate toolchain**: `kova` is the formatter, checker, test runner, package manager and docs; pure Kova programs build without any other external deps, and `--target` cross-compiles them for Linux, macOS, Windows and browsers.
- **Batteries-included standard library**: HTTP server/client, TLS 1.3/1.2 client, X.509, crypto/Argon2id, JSON, SIMD vectors, RE2-style regex, files, processes, flags, and more.
- **Offline docs with cross-language search**: `kova doc` contains all the guides and the standard library reference; its search knows terms from other languages, so `goroutine` finds the concurrency docs.

For the story behind it, see [Why Kova](https://kovalang.org/why/). For the full design rationale and tradeoffs behind every decision, see [design/README.md](design/README.md).

## Syntax

### Nothing Is Hidden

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

Every line shows what it changes, what it moves and where it can fail. No need to open another file to find out:

- **`.` reads, `->` mutates**: no need to read the method definition to know whether a call modifies state.
- **Moves and copies are explicit**: non-plain data moves with `own` and copies/allocates with `.clone()`; plain data (primitives, and structs of them) always copies freely.
- **No hidden effects or control flow**: no exceptions, mutable globals, or default arguments; if a function doesn't take `std::Io`, it cannot do I/O (aside from C calls, which are marked with `c::`).
- **Errors are shown clearly**: the `try` keyword shows where errors might occur.

### One Way Per Job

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

Running `kova check` shows you the fix:

```console
$ kova check shout.kova
shout.kova:5:14: error[string-join]: `+` doesn't join strings: a new `String` is made by interpolation, which allocates where it is written
        return s + "!"
                 ^
  fix: write `"${s}!"`

1 error
```

Running `kova check --apply=string-join shout.kova` applies the fix automatically. Because the compiler enforces one style, everyone's code ends up looking the same.

## Benchmarks

Kova 0.3.3 on an AMD Ryzen 5 8600G (12 logical CPUs) running Fedora 43.

### Real Programs

This benchmark builds and runs three programs written in Kova against their equivalent in other languages: [kjq](https://github.com/kovalang-org/kjq) (JSON filtering), [kmark](https://github.com/kovalang-org/kmark) (Markdown to HTML), and [kvt](https://github.com/kovalang-org/kvt) (terminal emulation). Times are wall time. Cold release builds had four CPUs available, runs one.

For methodology and reproduction steps, see [bench/build_vs_run/README.md](bench/build_vs_run/README.md).

#### JSON Filtering

Run is the geometric mean of 38 filters: 30 from [jaq](https://github.com/01mf02/jaq)'s benchmarks, 5 from [zq](https://github.com/Enriquefft/zq)'s, and 3 from [Blood](https://github.com/anomalyco/blood)'s.

| Program | Language | Compile | Run[^wrong] | Correct / 38 |
| --- | --- | --- | --- | --- |
| [**kjq**](https://github.com/kovalang-org/kjq) | Kova | **0.178 s** (1x) | **0.027 s** (1x) | 38 |
| [jaq](https://github.com/01mf02/jaq) | Rust | 23.7 s (133x) | 0.174 s (6.37x) | 38 |
| [bjq](https://github.com/anomalyco/blood/tree/dev/apps/bjq) | Blood | 14.9 s (84x) | 0.063 s (2.30x) | 37 |
| [jq](https://github.com/jqlang/jq) | C | 12.2 s (68x) | 0.369 s (14x) | 37 |
| [gojq](https://github.com/itchyny/gojq) | Go | 1.06 s (5.93x) | 0.372 s (14x) | 37 |

[^wrong]: A wrong answer costs at least the slowest correct time for that test, so skipping hard tests doesn't help. If we only count the 35 tests everyone gets right, kjq is still the fastest: 2.2x faster than bjq and 14x faster than jq.

#### Markdown to HTML

Run is 25 conversions of the [Pro Git](https://github.com/progit/progit) book in all its languages, similar to [cmark](https://github.com/commonmark/cmark)'s own benchmark.

| Program | Language | Compile | Run |
| --- | --- | --- | --- |
| [**kmark**](https://github.com/kovalang-org/kmark) | Kova | **0.068 s** (1x) | **0.317 s** (1x) |
| [bmd](https://github.com/anomalyco/blood/tree/dev/apps/bmd) | Blood | 3.28 s (48x) | 0.431 s (1.36x) |
| [md4c](https://github.com/mity/md4c) | C | 2.01 s (29x) | 0.672 s (2.12x) |
| [pulldown-cmark](https://github.com/pulldown-cmark/pulldown-cmark) | Rust | 4.82 s (71x) | 0.731 s (2.31x) |
| [md4x](https://github.com/unjs/md4x) | Zig | 7.74 s (113x) | 0.847 s (2.68x) |
| [goldmark](https://github.com/yuin/goldmark) | Go | 0.567 s (8.30x) | 1.53 s (4.83x) |

#### Terminal Emulation

Run is the geometric mean of all 12 workloads in [vtebench](https://github.com/alacritty/vtebench), the Alacritty terminal's benchmark suite. kvt skips output that has scrolled out of the scrollback before anyone reads it; the final screens are the same.

| Program | Language | Compile | Run |
| --- | --- | --- | --- |
| [**kvt**](https://github.com/kovalang-org/kvt) | Kova | **0.079 s** (1x) | **0.019 s** (1x) |
| [blood-vt](https://github.com/anomalyco/blood/tree/dev/pkg/vt) | Blood | 4.54 s (58x) | 0.119 s (6.21x) |
| [libghostty-vt](https://github.com/ghostty-org/ghostty) | Zig | 34.9 s (443x) | 0.133 s (6.95x) |
| [foot](https://codeberg.org/dnkl/foot) | C | 2.22 s (28x) | 0.242 s (13x) |
| [alacritty_terminal](https://github.com/alacritty/alacritty/tree/master/alacritty_terminal) | Rust | 7.12 s (90x) | 0.284 s (15x) |
| [cvt](https://github.com/charmbracelet/cvt) | Go | 1.36 s (17x) | 1.01 s (53x) |

### Build Performance

This benchmark spawns 16 concurrent git worktrees of a 50K-line program using all 12 logical CPUs. Each worktree runs tests and makes 20 edits with a test run after each, using each language's default commands.

| | Kova | C++ | Rust | Zig | Go | Blood |
| --- | --- | --- | --- | --- | --- | --- |
| Wall time | **4.63 s**<br>(1x) | 252 s<br>(54x) | 68.6 s<br>(15x) | 101 s<br>(22x) | 411 s<br>(89x) | 38.9 s<br>(8.40x) |
| CPU time | **44.5 s**<br>(1x) | 2,860 s<br>(64x) | 778 s<br>(17x) | 1,130 s<br>(25x) | 4,640 s<br>(104x) | 423 s<br>(9.51x) |
| Peak memory | **0.845 GiB**<br>(1x) | 11.9 GiB<br>(14x) | 4.65 GiB<br>(5.51x) | 2.37 GiB<br>(2.81x) | 4.98 GiB<br>(5.90x) | 3.90 GiB<br>(4.61x) |
| Disk (uncompressed) | **40.4 MiB**<br>(1x) | 962 MiB<br>(24x) | 2,140 MiB<br>(53x) | 10,200 MiB<br>(252x) | 6,490 MiB<br>(161x) | 642 MiB<br>(16x) |

For methodology and reproduction steps, see [SWARM-HEADLINE.md](bench/results/SWARM-HEADLINE.md) and [bench/build_compare/REPORT.md](bench/build_compare/REPORT.md#50k-development-loop).

### Runtime Performance

This benchmark takes the geometric mean across 9 workloads run on one CPU (`sort`, `map`, `lru`, `trees`, `sieve`, `raytrace`, `nbody`, `spectralnorm`, `mandelbrot`), all written as idiomatic code using only the standard library. Where a language has two ordinary ways to write something, its program may use the faster one.

| | Kova | C | C++ | Rust | Zig | Go | Blood |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Wall time | **1x** | 1.15x | 1.23x | 1.10x | 1.07x | 1.65x | 1.23x |
| Peak memory | 1x | 1.53x | 1.63x | 1.53x | **0.70x** | 1.86x | 1.46x |

For methodology and reproduction steps, see [HEADLINE.md](bench/results/HEADLINE.md).

## Built with Kova

- **[kova](src)**: in a [cold release build](bench/build_compare/README.md#the-compiler-itself), the self-hosted compiler (v0.3.0, 451,216 lines of Kova) built in 5.24 seconds, 92x faster than the Zig version (v0.1.0).
- **[kjq](https://github.com/kovalang-org/kjq)**: the jq language in pure Kova, 14x faster than [jq](https://github.com/jqlang/jq) on 38 public benchmarks. It passes all 879 test cases in jq's own test files.
- **[kvt](https://github.com/kovalang-org/kvt)**: the fastest terminal emulator core for JavaScript and C. 48x faster than [@xterm/headless](https://www.npmjs.com/package/@xterm/headless) in Node.js, 7x faster than [libghostty-vt](https://github.com/ghostty-org/ghostty) natively.
- **[kmark](https://github.com/kovalang-org/kmark)**: a Markdown parser, 2x faster than [md4c](https://github.com/mity/md4c). CommonMark by default, with GitHub's tables, task lists and footnotes as an option.
- **[kstash](https://github.com/kovalang-org/kstash)**: an embedded Kova and C library for caching build artifacts on disk, safe to share between many processes on one machine. With 12 build processes sharing one cache, its cache work per edit was ~3x faster than SQLite and ~1.2x faster than LMDB, while writing 23–43x fewer bytes.
- **[raft](https://github.com/kovalang-org/raft)**: the Raft consensus library from [etcd-io/raft](https://github.com/etcd-io/raft), ported to Kova. About 30 agents that had never seen Kova before wrote the port in parallel in about 2 hours, learning it from `kova doc` and the compiler's errors.

## Status

- **Experimental**: breaking changes are expected before v1.
- **Platforms**: Linux and Windows on x86-64 and arm64, macOS on Apple silicon, and WASM for browsers. Kova also builds [libraries for Android and iOS](design/c-abi.md#building-and-linking).
- **Not security-audited**: `std::tls` is Kova's own implementation, on top of vendored C crypto primitives: formally verified HACL\*, fiat-crypto, Vale, and mlkem-native, plus C that isn't verified: SHA-Intrinsics' SHA-256 in the CPU's instructions and, off x86-64 Linux, constant-time BearSSL AES-GCM.
- **Issues and PRs welcome**: bug reports are the most helpful, especially valid programs that fail to build and compiler errors that suggest a wrong fix. For a big change, open an issue first. See [CONTRIBUTING.md](CONTRIBUTING.md).

## Docs

- [kovalang.org/docs](https://kovalang.org/docs/) and [kovalang.org/reference](https://kovalang.org/reference/): the language guides and the standard library reference, also served offline by `kova doc`.
- [bench/README.md](bench/README.md): benchmark suite, results, and how to reproduce them.
- [design/README.md](design/README.md): Kova's design and every language decision with its tradeoffs.

## License

Licensed under Apache-2.0 WITH LLVM-exception ([LICENSE](LICENSE)). Vendored third-party code keeps its own licence ([THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)).

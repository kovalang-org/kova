# Kova

**A systems language for the way code gets written now: many agents write it, and people review it.**

> Kova is experimental. The syntax and the standard library change without notice. It runs on x86-64 and arm64 Linux and on macOS with Apple silicon. See [Status](#status).

> **This README is a draft.** Every part that isn't final is marked **Placeholder**, with what will replace it: the install links, which work once the first release is published.

## Why another language

A coding agent works in a loop: edit, build, run the tests, read the errors, repeat. A single task can take hundreds of builds. The reason to use agents is to run many of them at once, for example a dozen worktrees on one machine, each running its own loop.

Compilers were designed for one person waiting on one build. In a swarm of agents, three things change:

- **Build time sets the pace.** Every agent waits for every build, so a second per build is a second added to each turn of every loop.
- **Build cost limits the swarm.** The CPU and memory one build needs, multiplied by the number of agents, decides how many agents one machine can run.
- **The writer and the reader are different.** The agent writes from habits it learned in C, Rust, Go and TypeScript, and it writes whatever the language allows. A person reviews the result as a diff, with no compiler or IDE at hand.

Kova is designed around that loop. It keeps what systems programmers need: native code, no garbage collector, a C ABI and speed close to C.

## Many agents, one machine

In this test, agents work on one 51,000-line program, each on its own task in its own git worktree, on one 12-thread machine. A task adds its worktree and runs the program's 501 tests, then makes 20 edits and runs the tests after each one; each test run makes a dev build of the code its tests reach. Each value is the median of three rounds and, in brackets, relative to Kova's. Lower is better; the lowest in each row is bold.

| 16 tasks at once | Kova | Rust | Go |
| --- | --- | --- | --- |
| Time to the last task | **22.8 s**<br>(1×) | 67.7 s<br>(2.96×) | 402 s<br>(18×) |
| CPU time, all tasks | **265 s**<br>(1×) | 773 s<br>(2.92×) | 4,560 s<br>(17×) |
| Peak memory, all processes | **2.61 GiB**<br>(1×) | 4.51 GiB<br>(1.73×) | 5.15 GiB<br>(1.98×) |
| Disk, all tasks (uncompressed) | **114 MiB**<br>(1×) | 2.17 GiB<br>(20×) | 6.42 GiB<br>(58×) |
| Disk (btrfs, zstd) | **10.6 MiB**<br>(1×) | 999 MiB<br>(94×) | 970 MiB<br>(91×) |

The btrfs row is what this machine's disk holds for the same files after compression (zstd:1, blocks shared between files counted once). The generated program repeats much of its code, so Kova's files compress more than a real program's would: [disk notes](bench/results/SWARM-HEADLINE.md#disk-at-k16).

| 1 task | Kova | Rust | Go |
| --- | --- | --- | --- |
| Time | **9.29 s**<br>(1×) | 18.3 s<br>(1.97×) | 25.5 s<br>(2.75×) |
| CPU time | **10.4 s**<br>(1×) | 34.4 s<br>(3.30×) | 260 s<br>(25×) |
| Peak memory, processes | **235 MiB**<br>(1×) | 336 MiB<br>(1.43×) | 348 MiB<br>(1.48×) |

At the end of its task, each agent makes one release build. Go wins that step: `go build` has a single build mode, and the test runs have already compiled and cached almost every package, so it mostly links. Kova and Rust run their optimisers over the whole program.

| Release build, 1 task | Kova | Rust | Go |
| --- | --- | --- | --- |
| Time | 0.878 s<br>(1×) | 11.6 s<br>(13×) | **0.128 s**<br>(0.15×) |
| Peak memory, processes | 218 MiB<br>(1×) | 978 MiB<br>(4.49×) | **55.9 MiB**<br>(0.26×) |

The program is generated from one spec into each language, with the standard library only, and each tool runs its default commands: `kova test` and `kova build --release`, `go test ./...` and `go build`, `cargo test` and `cargo build --release`. Time runs until the last task has run its tests after its 20th edit; the release build is timed apart. CPU time counts every command of every task up to then. Peak memory is the most memory the tasks' processes held at once, read every 5 ms, without the kernel's cache of the files they read and write; the whole group's peak, file cache included, is in [the full tables](bench/build_compare/REPORT.md#50k-development-loop). Disk is what the worktrees and each tool's cache outside them (Go's `GOCACHE`) hold at the end, uncompressed. Each tool skips passing tests its own way: `kova test` reruns only the tests that reach changed code, and a new worktree replays what the main checkout passed; `go test` replays a package whose tests and inputs are unchanged, per directory, so a new worktree runs them all; `cargo test` runs them all every time.

Caveats: the Rust program is one crate, which rebuilds more per edit than a workspace of crates would. No version has dependencies, which each new Rust worktree would compile again. And Kova's authors wrote this benchmark. Each step of a task, the fairness notes in full and the commands to rerun it: [the run's page](bench/results/SWARM-HEADLINE.md) and [the build comparison](bench/build_compare/README.md).

## Runs close to C

Kova compiles to native code with its own backend and linker. The programs below are release builds (`kova build --release`) with runtime safety checks on: array bounds, integer overflow and handles to removed entries. Each workload is the same program written in Kova, hand-written C (Clang `-O2`), Rust and Go; these are all nine workloads that have a C version. On the median workload, C takes 0.96× Kova's CPU time, Rust 1.03× and Go 1.55×; their peak memory is 0.96×, 1.01× and 1.31× Kova's.

Each value is the median of three rounds and, in brackets, relative to Kova's. Lower is better; the lowest in each row is bold.

**CPU time**

| Workload | Kova | C | Rust | Go |
| --- | --- | --- | --- | --- |
| `sort` | 625 ms<br>(1×) | 555 ms<br>(0.89×) | **461 ms**<br>(0.74×) | 2,172 ms<br>(3.48×) |
| `map` | 373 ms<br>(1×) | **326 ms**<br>(0.87×) | 611 ms<br>(1.64×) | 577 ms<br>(1.55×) |
| `lru` | 582 ms<br>(1×) | **380 ms**<br>(0.65×) | 416 ms<br>(0.72×) | 1,079 ms<br>(1.86×) |
| `trees` | **752 ms**<br>(1×) | 839 ms<br>(1.12×) | 929 ms<br>(1.24×) | 1,998 ms<br>(2.66×) |
| `sieve` | **910 ms**<br>(1×) | 990 ms<br>(1.09×) | 1,011 ms<br>(1.11×) | 1,140 ms<br>(1.25×) |
| `raytrace` | **227 ms**<br>(1×) | 228 ms<br>(1.00×) | 230 ms<br>(1.01×) | 445 ms<br>(1.96×) |
| `nbody` | 313 ms<br>(1×) | 271 ms<br>(0.86×) | **183 ms**<br>(0.59×) | 291 ms<br>(0.93×) |
| `spectralnorm` | 488 ms<br>(1×) | **478 ms**<br>(0.98×) | 513 ms<br>(1.05×) | 511 ms<br>(1.05×) |
| `mandelbrot` | 523 ms<br>(1×) | **502 ms**<br>(0.96×) | 541 ms<br>(1.03×) | 547 ms<br>(1.05×) |
| Median | 1× | **0.96×** | 1.03× | 1.55× |

**Peak memory**

| Workload | Kova | C | Rust | Go |
| --- | --- | --- | --- | --- |
| `sort` | 126 MiB<br>(1×) | **116 MiB**<br>(0.92×) | 117 MiB<br>(0.92×) | 255 MiB<br>(2.03×) |
| `map` | 86.0 MiB<br>(1×) | **67.3 MiB**<br>(0.78×) | 118 MiB<br>(1.38×) | 110 MiB<br>(1.28×) |
| `lru` | 11.5 MiB<br>(1×) | **8.17 MiB**<br>(0.71×) | 12.9 MiB<br>(1.13×) | 26.0 MiB<br>(2.27×) |
| `trees` | 34.2 MiB<br>(1×) | **33.6 MiB**<br>(0.98×) | 34.1 MiB<br>(1.00×) | 44.7 MiB<br>(1.31×) |
| `sieve` | **48.2 MiB**<br>(1×) | 49.2 MiB<br>(1.02×) | 49.6 MiB<br>(1.03×) | 98.0 MiB<br>(2.03×) |
| `raytrace`, `nbody`, `spectralnorm`, `mandelbrot` | 2.18–2.25 MiB<br>(1×) | 2.05–2.16 MiB<br>(0.94–0.99×) | 2.10–2.26 MiB<br>(0.95–1.03×) | 2.02–3.11 MiB<br>(0.89–1.43×) |
| Median | 1× | **0.96×** | 1.01× | 1.31× |

The four workloads in one row hold almost no data: each program's peak is the process's own baseline. Differences under 2% are within the spread between rounds. How each language was built, what it checks at run time and each ratio's spread between rounds: [the run's page](bench/results/HEADLINE.md).

## Errors that teach the language

An agent learns Kova from the compiler's errors. Wherever a Kova rule goes against a habit an agent brings from another language, the error names the fix:

```kova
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

`kova check --apply=string-join shout.kova` makes that edit itself. Kova allows one way to do each job, so every agent writes code in the same style, and that style is the one a reviewer learns.

## Code that reads in a diff

A reviewer sees what a line does on the line itself. Three lines from one program:

```kova
let n: usize = try parse_count(args[2])        // `try`: this call can fail, and the error leaves the function
c.entries->remove(old)                         // `->`: this call changes c.entries
return Lru{ entries: own entries, limit: n }   // `own`: entries moves here and isn't copied
```

There are no hidden values: no implicit globals, no default arguments, no exceptions. A function can be understood from its own body and the signatures it calls.

## Try it

> **Placeholder: no release is published yet,** so the links below don't work until the first one is. Until then, build from source with Zig 0.17.1: `zig build` at the repository root writes `zig-out/bin/kova`.

Each line downloads the release for one platform and unpacks it into `kova-<platform>/` in the current directory:

```sh
# Linux on x86-64
curl -fsSL https://github.com/kovalang-org/kova/releases/latest/download/kova-linux-x86_64.tar.gz | tar xz
# Linux on arm64
curl -fsSL https://github.com/kovalang-org/kova/releases/latest/download/kova-linux-arm64.tar.gz | tar xz
# macOS on Apple silicon
curl -fsSL https://github.com/kovalang-org/kova/releases/latest/download/kova-macos-arm64.tar.gz | tar xz
```

Put that directory on your `PATH`, then make a package and run it:

```console
$ export PATH="$PWD/kova-linux-x86_64:$PATH"
$ kova init hello && cd hello && kova run
initialized package hello
Hello, Kova!
```

Programs in Kova alone need nothing else installed: no Zig, no C compiler. Linux needs glibc 2.34 or later (Ubuntu 22.04, Debian 12, RHEL 9 and later), macOS 15 or later. The macOS build isn't notarized yet: download it with `curl` as above, not with a browser, whose downloads macOS refuses to run until they are.

Then point your agent at `kova doc`. It prints the language overview, the list of guides and how to look up any standard library function. That's all an agent needs to start.

## Status

- **Experimental.** Breaking changes are allowed until a first release.
- **Platforms:** x86-64 and arm64 Linux, and macOS on Apple silicon. Windows will come later, with no date set.
- **Not audited.** The TLS protocol code in `std::tls` is Kova's own. The cryptographic primitives it uses are vendored, formally verified C (HACL\*, fiat-crypto, Vale, mlkem-native). Don't rely on it for security yet.
- **Issues only, no pull requests:** see [CONTRIBUTING.md](CONTRIBUTING.md).

## More

- [design/](design/README.md): who Kova is for, its goals, and every design decision with its reasons and costs.
- [docs/](docs/): the guides that `kova doc` prints.
- [bench/](bench/README.md): the benchmarks and how to run them.

Licensed under Apache-2.0 WITH LLVM-exception ([LICENSE](LICENSE)). Vendored code keeps its own licence: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

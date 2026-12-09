# Kova

**A systems language for the way code gets written now: many agents write it, and people review it.**

> Kova is experimental. The syntax and the standard library change without notice. It runs on x86-64 and arm64 Linux and on macOS with Apple silicon. See [Status](#status).

> **This README is a draft.** Every part that isn't final is marked **Placeholder**, with what will replace it: the build comparison, the runtime figures and the install links, which work once the first release is published.

## Why another language

A coding agent works in a loop: edit, build, run the tests, read the errors, repeat. A single task can take hundreds of builds. The reason to use agents is to run many of them at once, for example a dozen worktrees on one machine, each running its own loop.

Compilers were designed for one person waiting on one build. In a swarm of agents, three things change:

- **Build time sets the pace.** Every agent waits for every build, so a second per build is a second added to each turn of every loop.
- **Build cost limits the swarm.** The CPU and memory one build needs, multiplied by the number of agents, decides how many agents one machine can run.
- **The writer and the reader are different.** The agent writes from habits it learned in C, Rust, Go and TypeScript, and it writes whatever the language allows. A person reviews the result as a diff, with no compiler or IDE at hand.

Kova is designed around that loop. It keeps what systems programmers need: native code, no garbage collector, a C ABI and speed close to C.

## Builds as fast as Go's

> **Placeholder: this whole section.** The numbers come from an earlier run on an older compiler, and the comparison's programs, method and raw data aren't in this repository yet. The section will be rewritten from a new run, which also measures many worktrees of one project, each with its own edit. Until then, treat the heading and every figure below as unconfirmed.

In this test, 16 agents each build their own copy of the same 10,000-line program at the same time, on one 12-thread machine. The figure is the time until the last build finishes:

| 16 builds at once (placeholder figures) | Kova | Go | Rust |
| --- | --- | --- | --- |
| New project, development build | **0.37 s** | 1.9 s | 2.4 s |
| One-line edit, development build | **0.36 s** | 0.52 s | 0.50 s |
| One-line edit, optimised build | **1.3 s** | 0.52 s | 28.4 s |
| Memory, all 16 builds, development edit | **0.8 GiB** | 0.6 GiB | 1.0 GiB |

Kova keeps no incremental cache: every build compiles the whole program, so a new worktree costs the same as an edit, and there is no stale build state to go wrong. Go reaches its edit times by reusing a package cache; its optimised edit build is faster than Kova's. Rust's optimised builds cost 20 times as much.

The programs were generated from one spec into all three languages, use only each language's standard library, and are built with each toolchain's default commands. Fairness notes, method and raw data will be in [bench/](bench/README.md).

## And runs as fast as C

Kova compiles to native code with its own backend and linker. In the measured optimised builds, runtime safety checks stay on: array bounds, integer overflow and handles to removed entries.

> **Placeholder: the three figures below.** They summarise an earlier run and don't all match the current [results](bench/RESULTS.md). They will be restated from the next full run, with the rows each figure covers named.

- **About as fast as hand-written C:** the median workload takes 1.04× the time of C compiled by Clang `-O2`. Across nine workloads the range is 1.0–1.6×.
- **About as fast as Rust:** the median is 0.98× Rust's time.
- **Faster than Go** on most workloads.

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

Programs in Kova alone need nothing else installed: no Zig, no C compiler. Linux needs glibc 2.34 or later (Ubuntu 22.04, Debian 12, RHEL 9 and later), macOS version 14.4 or later. The macOS build isn't notarized yet: download it with `curl` as above, not with a browser, whose downloads macOS refuses to run until they are.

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

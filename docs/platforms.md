---
id: platforms
title: Building for Another Platform
section: tooling
summary: kova build --target=OS-ARCH for x86-64 and arm64 Linux and Apple-silicon macOS, what each needs on the building machine, the targets line of kova.toml, kova check for any target, and where the outputs go
aliases: [target, cross, cross-compile, cross-compilation, platform, os-arch, goos, goarch, arm64, aarch64, macos, darwin, apple-silicon]
---

# Building for Another Platform

- [Targets](#targets): Name a platform `os-arch`; `kova build --help` lists those this machine builds for.
- [What a Package Is For](#what-a-package-is-for): `targets = ["linux-x86_64"]` in `kova.toml` names its targets.
- [Building](#building): `kova build --target=macos-arm64` writes `kova-out/macos-arm64/<mode>/`.
- [Programs with C](#programs-with-c): C for another Linux needs `clang` and `ld.lld`, on Linux or a Mac; C for macOS needs a Mac.
- [Checking](#checking): `kova check --target=OS-ARCH` checks for any target without building.
- [A Page](#a-page): `kova run` serves a program for a browser, with the files of the package's `web/`.
- [Tests and Runs](#tests-and-runs): Run tests and programs on a machine of their target.

## Targets

A target is named `os-arch`. Kova makes code for three:

| Target | Platform |
|---|---|
| `linux-x86_64` | Linux on x86-64 |
| `linux-arm64` | Linux on arm64 (AArch64) |
| `macos-arm64` | macOS 15 or later on Apple silicon |

Without `--target`, a command builds for the machine it runs on, unless the package [says it is for others](#what-a-package-is-for). `kova` builds for all three, on Linux and on a Mac. `kova build --help` lists the targets this machine builds for and what each needs here. A name that isn't one, such as `linux-amd64` or `darwin-arm64`, is an error that lists the valid names. `kova check` also takes `macos-x86_64`, `windows-x86_64`, `windows-arm64` and `browser-wasm`, which have no code generation yet.

## What a Package Is For

A package that works on some platforms only says so at the top of its `kova.toml`:

```toml
name = "tray"
version = "0.1.0"
targets = ["macos-arm64"]
```

- The package is for the targets listed and no others. Without the line it doesn't say, and builds for any target.
- Each item is one of the names above, `windows-x86_64` and the other checked ones included. An unknown name, a name listed twice and an empty list are errors (`manifest-value`).
- Without `--target`, a command builds for this machine if the line lists it. If it doesn't and lists one target, the command takes that one: on Linux, `kova check` checks `tray` for macOS and `kova build` writes `kova-out/macos-arm64/dev/`. If it lists several, pass `--target` (`package-target`). `kova run` and `kova test` need a machine the line lists.
- `--target` with a target the line leaves out is an error (`package-target`). Add the target to the line if the package works there.
- A dependency must be for every target your package lists, or, if your package has no line, for the one being built. If its own `targets` leaves one out, the error (`package-target`) names both lines. A dependency without the line is accepted, and a name in its line that this `kova` doesn't know is ignored.

## Building

```sh
kova build --release --target=macos-arm64
scp kova-out/macos-arm64/release/app mac:
```

- `kova build --target=OS-ARCH` writes into `kova-out/OS-ARCH/<mode>/`, so a build for another platform never replaces this machine's `kova-out/<mode>/`. `--out-dir=DIR` writes into `DIR`, as for any build.
- A program of pure Kova needs nothing but `kova`: Kova's own linker writes it. A Linux program is a static executable that runs on any Linux of its architecture. A macOS program links only the system library every Mac has and is signed as Apple silicon requires, so a copy runs as it is.
- A C library (`lib<name>.a` and `lib<name>.so`, or `lib<name>.dylib` on macOS) and `--sanitize` builds are made on a machine of their target, which has their C compiler, C library and sanitizer runtimes; for another target they are an error that says so. A C library or a sanitized program for macOS is built on a Mac.

## Programs with C

A program that imports `c`, or has `[c]` sources, compiles that C for its target and links it there (`kova doc c-abi#linking`).

- **Another Linux:** Clang compiles the C, and LLD links it with the C library `kova` carries into a static executable, so `clang` and `ld.lld` must be on the `PATH` (packages `clang` and `lld`); `$CC` may name another Clang. On a Mac, Apple's `clang` serves, and `ld.lld` comes from Homebrew's `lld` (`brew install lld`), which Xcode lacks. A `[c] libs` library has no copy for another target, so a program that links one is built on a machine of its target.
- **macOS:** Apple's linker links it, on a Mac. From Linux the build is an error that says to build it on a Mac.

## Checking

`kova check --target=OS-ARCH` checks a package as it would build for that target: the same rules, with the C types of that target. A module whose `c.h` includes the C library's headers is checked only where `kova` has that target's headers: it has those of every Linux target, on Linux and on a Mac, macOS's on a Mac alone, Windows' where a MinGW-style Clang is installed, and a browser's where the Emscripten SDK is. Without macOS's headers such modules are left out with a note naming them.

`browser-wasm` is the one target whose sizes have 32 bits: `usize` and `isize` hold what a `u32` and an `i32` do there, so a length times a large number can overflow. In a package whose `targets` lists it, a size written as a number must fit 32 bits in every check (`literal-range`): write `usize.MAX` for the last value, or use `u64`.

C for `browser-wasm` is Emscripten's: a pointer, `size_t` and `long` take 4 bytes there. A `c.h` that includes only headers `kova` has, as `<stddef.h>` and `<stdint.h>`, needs nothing else. For the C library's headers `kova` asks the `emcc` on the `PATH` where they are; without one the error (`c-header`) says how to install the [Emscripten SDK](https://emscripten.org/docs/getting_started/downloads.html), and no module is left out. A struct that holds a `long double` crosses only by its address.

C for Windows is MinGW's, as Clang compiles it. For the C library's headers and Windows' own (`<windows.h>`), `kova` asks the first of `$CC`, `x86_64-w64-mingw32-clang` (`aarch64-…` for `windows-arm64`) and `clang` that has them. [llvm-mingw](https://github.com/mstorsjo/llvm-mingw/releases) is the toolchain it is tested with: add its `bin` at the end of the `PATH`. `CC="zig cc"` works too. Without one the error (`c-header`) says so, and no module is left out.

What a page can't have is an error where it is used (`target-lacks`):

```text
error[target-lacks]: `fs::FileReader.open` isn't available on `browser-wasm`: a page has no files
```

- That is files, standard input, sockets and servers, processes, the terminal, the environment and `main`'s `args`, signals (`Stop.on`), simulated worlds (`testing::World`), and in `std::crypto` whatever works with a secret key: `AeadKey`, `hmac`, `hkdf`, key exchange and `constant_time_equal`. Hashes, passwords, `PublicKey.verify` and `std::random` are there, and so is all other code of `std`.
- The other way round, `std::browser` is there for a page alone: for any other target `import std::browser` is this error, and so is a call into a dependency that leads there ([javascript.md](javascript.md#the-page)).
- `kova doc` says it of each function, as `kova doc fs::FileReader.open` does.
- A use in a dependency is an error only if your package leads to it, and is told on your line that does. Keep code that needs the desktop in a package of its own, which the page's package doesn't use.

Tasks, channels, locks and `time::sleep` work in a page as on a desktop, on the page's one thread:

- Waiting needs a browser with WebAssembly's JavaScript Promise Integration: Chrome 137, Firefox 153, Safari 27, or later. A program that never waits runs in older ones too; one that does ends there with an error that says so.
- `io.cpu()` tasks take turns on that thread too, so a `taskgroup (cpu)` is no faster than a loop. The page draws and answers between tasks and while they wait. A single long computation holds it: split the work into tasks, or ask `cpu.cancelled()` in a loop of a task, which gives the page a turn every few milliseconds.
- Up to 1,500 tasks can wait at once, and one more is a panic: `limit: n` on a `taskgroup` keeps fewer.
- A task has at least 128 KiB for its locals, and C that it calls at least 64 KiB. Keep a large array on the heap, in a `List`.

## A Page

`kova build` and `kova run` for `browser-wasm` aren't open yet, and say so: they are described here as they will be.

In a package with `targets = ["browser-wasm"]`, or with `--target=browser-wasm`, `kova run` builds the program and serves its page:

```text
$ kova run
serving http://127.0.0.1:24135/ until Ctrl-C
```

- Paste the address into the browser’s address bar or open a bookmark. Links from other sites are refused. What the program prints, a panic, and an error that nobody caught show in the terminal too.
- Reload the page after an edit: the program is built again first. If it has errors, they are in the terminal.
- The package’s path picks the port. Moving the folder or running a second copy can change the address, so the browser sees different storage. Renaming the package in `kova.toml` doesn’t change it.
- Only this machine can open it. Other local users can too. Ports can be reused, so use a separate browser profile for a page you don’t trust.
- A page's program has no arguments, so `--` is an error. A [library for JavaScript](javascript.md#the-module) has no program: import its `app.js` in a page of yours.

Put a page's own files into the folder `web/` beside `kova.toml`:

```text
kova.toml
src/game.kova
web/index.html
web/star.png
```

- `web/index.html` is the page. It starts the program with `<script type="module" src="app.js"></script>`; for C that draws, put a `<canvas id="canvas"></canvas>` before it. Without an `index.html` there is a plain page.
- C opens the files by the same path as on a desktop, as `web/star.png`: all of `web/` is loaded before `main` starts.
- Files and folders whose names start with a dot are left out. A symbolic link is an error, and so are the names reserved for the program and its runtime: `app.js`, `app.wasm`, `app.c.js`, `browser.mjs` and `js`. Use exactly `index.html` for the page. These names are reserved even with different capital letters.

`kova build --release` writes the page into `kova-out/browser-wasm/release/`: `index.html`, `app.js`, the program (`app.wasm`, or `app.c.js` with C) and the files of `web/`. A program in `cmd/NAME/` stands in a folder `NAME/`.

To deploy, run `kova build --release --out-dir=dist` with a **new, empty folder** and copy it to a web server. A build lists the files it wrote. It doesn’t delete other files, even those from an earlier build. `kova run` uses a fresh folder each time.

## Tests and Runs

`kova test` and `kova run` run code on the machine they run on, so `--target` there names this machine's own target, or [`browser-wasm`](#a-page). For another platform, build the program with `kova build --target=OS-ARCH`, copy it to a machine of that target and run it there; run the tests with `kova test` on such a machine.

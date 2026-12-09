---
id: platforms
title: Building for Another Platform
section: tooling
summary: kova build --target=OS-ARCH for x86-64 and arm64 Linux and Apple-silicon macOS, what each needs on the building machine, kova check for any target, and where the outputs go
aliases: [target, cross, cross-compile, cross-compilation, platform, os-arch, goos, goarch, arm64, aarch64, macos, darwin, apple-silicon]
---

# Building for Another Platform

- [Targets](#targets): Name a platform `os-arch`; `kova build --help` lists those this machine builds for.
- [Building](#building): `kova build --target=macos-arm64` writes `kova-out/macos-arm64/<mode>/`.
- [Programs with C](#programs-with-c): C for another Linux needs `clang` and `ld.lld`, on Linux or a Mac; C for macOS needs a Mac.
- [Checking](#checking): `kova check --target=OS-ARCH` checks for any target without building.
- [Tests and runs](#tests-and-runs): Run tests and programs on a machine of their target.

## Targets

A target is named `os-arch`. Kova makes code for three:

| Target | Platform |
|---|---|
| `linux-x86_64` | Linux on x86-64 |
| `linux-arm64` | Linux on arm64 (AArch64) |
| `macos-arm64` | macOS 14.4 or later on Apple silicon |

Without `--target`, a command builds for the machine it runs on. `kova` builds for all three, on Linux and on a Mac. `kova build --help` lists the targets this machine builds for and what each needs here. A name that isn't one, such as `linux-amd64` or `darwin-arm64`, is an error that lists the valid names. `kova check` also takes `macos-x86_64`, `windows-x86_64` and `windows-arm64`, which have no code generation yet.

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

`kova check --target=OS-ARCH` checks a package as it would build for that target: the same rules, with the C types of that target. A module whose `c.h` includes the C library's headers is checked only where `kova` has that target's headers: it has those of every Linux target, on Linux and on a Mac, macOS's on a Mac alone, and none of Windows'. Such modules are left out with a note naming them.

## Tests and runs

`kova test` and `kova run` run code on the machine they run on, so `--target` there names this machine's own target alone. For another platform, build the program with `kova build --target=OS-ARCH`, copy it to a machine of that target and run it there; run the tests with `kova test` on such a machine.

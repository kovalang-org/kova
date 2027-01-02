---
id: cli
title: The kova Command
section: tooling
summary: kova init, add, check, test, run, build and lsp, dev vs --release, flags, exit codes, and what a build writes
aliases: [cli, lsp, language server, commands, init, build, run, check, test, format, formatter, release, debug, sanitize, asan, tsan, seed, apply, flags, exit code, library, cc]
section_aliases:
  flags: ["cli#sanitize"]
  build-outputs: ["modules#module-files"]
---

# The kova Command

- [Commands](#commands): `kova --help` lists commands; `kova doc` starts the guides.
- [Editors](#editors): Run `kova lsp` in a trusted folder.
- [Init](#init): Start a package with `kova init`.
- [Add](#add): Record a Git or local dependency with `kova add`.
- [Targets](#targets): Name a package, a target inside it, or a standalone `.kova` file.
- [Flags and Exit Status](#flags-and-exit-status): Put program arguments after `--`; a usage error exits 2.
- [Documentation Lint](#documentation-lint): Check public API comments and links with `kova doc --lint`.
- [Dev and Release](#dev-and-release): Dev checks may rewrite source; `--release` does not.
- [Flags](#flags): Select tests, skip cached passes, apply fixes or turn on sanitizers.
- [Release Settings](#release-settings): `--release` optimizes and keeps runtime checks unless `kova.toml` sets `checks = false`.
- [Build Outputs](#build-outputs): Look in `kova-out/` for executables and C libraries.

One binary makes packages, formats, checks, tests, runs, builds and prints docs. It runs on Linux and Windows (x86-64 and arm64) and Apple-silicon macOS, and builds for the machine it runs on unless `--target` or the package’s `targets` selects another platform (`kova doc platforms`).

## Commands

```text
kova init  [--name=NAME] [dir]         make a package in place
kova add   <dependency>...             add or upgrade dependencies
kova check [flags] [path]             format and check; generates no code
kova test  [flags] [path…]            select, list or run tests
kova run   [flags] [path] [-- args…]   check, build temporarily, then run the program or serve the page
kova build [flags] [path] [--out-dir=DIR]  check, then write a program, page or library
kova doc   [flags] [name]             read language guides and API docs
kova lsp                             serve editors over stdin and stdout
kova version                         print the version and commit of the compiler (also --version)
```

`kova --help`, `kova -h` and `kova help` print usage on stdout and exit 0. To ask for a command's usage, put the command after any of these forms (`kova help test`), or put `--help` or `-h` after the command (`kova test --help`). `add`, `build`, `doc` and `lsp` have usage of their own: `kova build --help` lists the platforms this machine builds for. With no command, an unknown command or a missing required argument, Kova prints usage on stderr and exits 2. Other usage errors print one line with a correction, not the usage page.

`kova version` prints the release and the commit the compiler was built from, as `kova 0.1.0 (commit 1a2b3c4d5e6f)`, with `, modified` after the commit when it was built from sources with uncommitted changes. A bug report names both.

## Editors

Set your editor’s language server command to `kova lsp`. If it asks separately, the executable is `kova`, the argument is `lsp` and the transport is stdio. Start it only in a folder you trust: checks can read dependencies and C headers outside the folder and start the C compiler.

Checks use cached dependencies only. If one is missing, choose **Fetch dependencies** from the quick fixes. This runs Git to fill the cache, then checks the package again.

The server reads open files from the editor, including unsaved changes. It reports errors and warnings as you type. New errors on the line you’re editing wait until you pause for half a second, edit another line or save. Quick fixes and document formatting return edits to the editor; the server never rewrites your source. Formatting changes layout, not types. Only local `file:` documents are supported.

It also answers hover, go to definition, find references, symbol search, completion with missing imports, parameter help and rename. **Rename** checks the whole package with the new name before it edits anything. It refuses if a name would change its meaning or an error could hide a use, and says why. Doc comments and serialized keys keep the old name. A fix-all on save (`source.fixAll.kova`) writes the marks and types a development check would.

If the package needs another platform, set `kova.target` in an editor that supports workspace configuration. Use a value accepted by `--target`, such as `linux-arm64`. By default the compiler selects the platform as for `kova check`.

## Init

`kova init http-proxy` creates the directory if missing and prints the package name `http_proxy`. With no directory it uses the working directory. Use `--name=NAME` to choose a different lowercase `snake_case` name, not a keyword or a [reserved package name](modules.md#imports). It refuses a directory that already contains `kova.toml` or `src/`, or is inside `testdata/`.

`init` writes `kova.toml` and moves loose `.kova` files into `src/`, listing the moves. Source files must be regular files with valid names; a symlink or a name that needs fixing stops `init` before any move. If initialization fails after a move, `init` tries to put all moved files back without overwriting anything. If it can't, it tells you where the files remain. With no loose sources it creates a hello program and a passing test, or only the test if `cmd/<name>/` already holds a program of the package's name. It leaves `c.h` and `.gitignore` alone. See `kova doc modules#packages` for the layout.

## Add

`kova add` finds the nearest `kova.toml` from the working directory and writes a dependency line without changing the rest of the file. Give it the library’s Git URL, optionally followed by `@version`, or a local directory such as `../lib`. The name of a listed dependency upgrades it, and `json@2.1.0` asks for that version. Several arguments are applied together, all or none. See `kova doc modules#dependencies`.

## Targets

- With no path, `check`, `test`, `run` and `build` start at the working directory. A directory inside a package, or a `.kova` file beneath `src/`, finds the package at the nearest `kova.toml`. If the root is not your working directory, Kova names it on stderr.
- `kova check src/cache/item.kova` checks the whole `cache` module and its imports. `kova check src/cache` includes submodules too. Both check the manifest, including `public`, but skip layout errors in unrelated directories. `kova build` under `src/` still builds the package, including its programs in `cmd/`.
- `cmd/<name>/` or a `.kova` file in it selects that program and its imports. `kova run cmd/migrate -- --dry-run` runs only `migrate`, and `kova test cmd/migrate` runs only its tests. For `test`, a `.test.kova` path under `src/` or `cmd/` selects just that file. Selecting `cmd/` checks, tests or builds every program there; `run` lists the available programs instead. For selection examples, see `kova doc tests#test-files`.
- From the package root, `check` and `test` include the programs in `cmd/`, and `build` writes their executables beside the package's other outputs. `run` starts the root module's `main`, or lists the `cmd/` programs if there is no root `main`.
- A `.kova` file outside a package's `src/` and `cmd/` is standalone. `kova run hello.kova -- a b` runs it with arguments `a` and `b`. Either `hello.kova` or `hello.test.kova` names the same pair. Both paths select the program by its name and target words. Only `check` and `test` read the test file. A standalone file imports only the standard library; use a package if it needs C or other sources.
- A missing path, a file that isn't `.kova`, or a path inside `testdata/` is an error. A directory outside a package needs a `kova.toml`; to run a single file there, name the file instead.
- `kova doc` finds the nearest package from the working directory. Outside a package it serves the guides and standard library. It takes no directory argument: change directory to inspect another package. Use `kova doc --list` for signatures, `kova doc --json` for structured output, or add `std` to either to export only the standard library's API.

## Flags and Exit Status

Flags go before or after the path, as in `kova run app --release -- input.txt`. Write flag values with `=`, as in `kova test --seed=7`. Program arguments always follow `--`, even when no target path is given: `kova run -- input.txt`.

The program inherits your working directory. Its output and exit status are its own once it starts; Kova prints its diagnostics on stderr. Before it starts, or for other commands, 0 means success, 1 means an error, a failed test or a narrowed selection with no tests, 2 means bad usage, and 125 means a native code generation decline. If a test failed and code generation also declined, `kova test` reports both and exits 1.

A decline, a crash of `kova` itself, or an error that says it is a bug in kova: report it at https://github.com/kovalang-org/kova/issues with the source, the command and what `kova version` prints.

`cannot-check`: the compiler can't check that statement yet, and your code may be right; report it with the lines around it, or write it another way.

Git dependencies are fetched when missing from the machine cache (`kova doc modules#dependencies`).

## Documentation Lint

Run `kova doc --lint` in your package. It warns about missing module overviews, missing doc comments on public declarations, and unresolved backticked qualified links in those comments. It checks the root module and any modules listed in `public`. Add a `//` comment directly above a declaration or its marks; for a module overview, put a `//` comment block followed by a blank line before the module's primary file's first `import` or declaration (a licence header may come first, set off by a blank line; a block starting `Copyright`, `SPDX-License-Identifier` or `Licensed` is never the overview).

Every public type, function, constant and interface requirement needs a doc comment, with two exceptions: struct fields and enum variants, which the type's own doc explains, and a method that implements a requirement of an interface its type names after `implements`, which the requirement's doc covers. `kova doc` shows a type's fields, variants and requirements in declaration order, each with its doc under it.

Links can name symbols from your package, `std`, and cached direct dependencies. Use a module's full path or the name bound by an import in the same file. Lint never fetches or rewrites files. If a dependency is missing from the cache, run `kova check` from the package to fetch it, then retry lint. Lint exits 1 on warnings or if it cannot finish, and 0 when clean. Ordinary builds don't check documentation.

## Dev and Release

There are two modes. No flag is development; `--release` is the production build and treats warnings as errors.

| | dev (no flag) | `--release` |
|---|---|---|
| Unformatted files | rewritten in place and listed (`formatted  main.kova`) | `format` error; no automatic reformatting |
| Missing `->`, `mut` or `own` | written when unambiguous (`marked  main.kova:3:7 ->`) | error naming the required mark; no automatic edit |
| `let`/`var` missing a required type annotation | type written after a clean check (`typed  main.kova:4:10 usize`) | `untyped-local` error; no automatic type insertion |
| Warnings (unused names, `unchanged-mut`, ...) | printed; the build continues | errors |
| Body errors in code no `main`, export or (in `check` and `test`) test reaches | warnings | errors |
| `debug_print` | allowed | `debug-print-release` |
| Generated code | fast to compile | optimised |

- `check`, `run`, `test` and `build` can edit your sources even if another error stops the command. For CI or a read-only tree use `--release`.
- Kova writes the marks a signature requires, including `own` only when it can tell you’re done with the value. Fix declaration errors and shadowed names first. Inside `${…}` in a string, write the marks yourself. Kova never changes `let` to `var`, changes a parameter, corrects a mark you wrote or adds `.clone()` or `try`.
- Reread files listed as `formatted`, `marked`, `typed` or `added` (an import) before making a scripted edit. Positions show where each pass made its edits. The formatter has no options; the layout rules are in `kova doc syntax#formatting`.
- A source rewrite replaces the file as a whole instead of truncating it in place.
- A function or test body with an error does not also report warnings.
- `kova check --release` checks every function body but does not lower it to native code. A native code generation decline only shows up in a command that compiles code, such as `kova test --release` for tests or `kova build --release` for a program.
- `kova test --release` runs the tests in optimised code.
- `kova build` and `kova run` don't read `.test.kova` files: an error, a warning or odd spacing in one shows only in `kova check` and `kova test`. A build doesn't report unused private names if the module has tests that may run on this target, since a test may use them. Run `kova check --release` before you ship.

## Flags

| Flag | Commands | Does |
|---|---|---|
| `--release` | all four | release mode (above) |
| `--name=NAME` | `test` | select tests with this exact name, including matches in different modules; repeat for more names |
| `--list` | `test` | list the selected test files and names without building or running them |
| `--no-cache` | all four | check and build everything again though nothing changed, and skip the fallback standard library declarations cache; `test` also skips the pass cache |
| `--seed=N` | `test` | set the hash seed of every test and the seed of each simulated test (`kova doc tests#seeds`) |
| `--sanitize` | `test`, `run`, `build` | link with Clang's AddressSanitizer, LeakSanitizer and UBSan |
| `--sanitize=thread` | `test`, `run`, `build` | link with ThreadSanitizer instead |
| `--out-dir=DIR` | `build` | write outputs directly into `DIR`, relative to the working directory |
| `--target=OS-ARCH` | all four | check or build for another platform (`kova doc platforms`); `test` and `run` take only this machine's, or `browser-wasm` (`kova doc platforms#a-page`) |
| `--internal-symbols` | `build --release` | keep function names in an executable from the built-in linker; dev includes them by default |
| `--internals=std::module` | `test`, `run`, `build`, `check --apply` | let test files access the module's private declarations (`--internals=std` for `List`'s fields). On `test`, `run` and `build`, show the module's own panic sites and development trace frames |
| `--std=DIR` | `check` | read standard library sources from `DIR` |
| `--fixes` | `check`, `test` | try suggested edits separately and report the results without applying them; incompatible with `--apply` |
| `--apply=code,...` | `check` | apply the compiler's edit fixes for those diagnostic codes |

- Sanitizers need `clang`. `test` and `run` execute the sanitized program; `build` only writes it. On macOS, Apple's AddressSanitizer has no LeakSanitizer, so `--sanitize` reports no leaks there.
- `--apply` repeats check-and-edit for up to 50 passes and prints what it applied, each diagnostic of a named code that is left, and a summary such as `passes 2, applied 6, left 0, 2 other errors`, counting the errors of other codes the last check found. It edits files even with `--release`. It exits 1 while any error is left, of a named code or another, as `kova check` would; 0 means the files check clean. Example: `kova check --apply=untyped-local,own-missing`
- Environment: `CC` picks the system C compiler (`kova doc c-abi#linking`). `KOVA_CACHE=0` checks and builds everything again though nothing changed and keeps no standard library declarations for other targets. A build for this machine uses the prebuilt ones all the same. `KOVA_CACHE_MIB` sets the machine cache budget in MiB (default 4096); evicted dependencies are fetched again. `KOVA_TEST_FRESH=1` has `test` alone run and build everything again.
- Later runs: on Linux, macOS and Windows, `kova build` can reuse an unchanged program where it was written, even with `--release` or less than 64 KiB of source. This works for one program from a package, built for this machine. On Windows it requires a standard installation and a pure Kova program: no C, libraries or system linker. If the compiler can't verify the inputs and the executable, it builds again. Use `--no-cache` to force a fresh build.
- The cache is in `$XDG_CACHE_HOME/kova/` if set, otherwise `%LOCALAPPDATA%\kova\cache` on Windows or `~/.cache/kova/` on Linux and macOS. For a package with at least 64 KiB of source, a development `check`, `build`, `run` or `test` keeps what it found and the machine code it made there. A later one redoes only what an edit can have changed. That goes for whole packages: with a path to a part of one, `--name` or `--seed`, `check` and `test` neither use nor keep any of it. Its output, exit code and products are those of a run with `--no-cache`. The worktrees of a git repository share what is kept; each clone has its own. Where the directory can't be written, every run is a whole one.

## Release Settings

Release keeps runtime checks and optimizes for speed. The manifest of the package being built can turn the checks off for its release builds, dependencies included:

```toml
[release]
checks = false
```

Integer overflow then wraps, as `+%` does (`i64.MIN / -1` is `i64.MIN`), and every other failed check (an index, a narrowing conversion, a shift amount, a division by zero) is undefined behaviour, as in C. A `panic(…)` stays, and so does `std::HandleMap`'s panic on a stale handle, which every build keeps. `kova build --release` and `kova run --release` read it; development builds and `kova test`, with `--release` too, keep every check. A dependency's `[release]` has no effect. `optimize` and `min_cpu` are not built yet (`not-built`).

## Build Outputs

`kova build` writes to `kova-out/<mode>/` beside `kova.toml` or beside the standalone file, or to `kova-out/<os-arch>/<mode>/` for another platform (`--target`). The mode is `dev` or `release`, with `-sanitize` or `-sanitize-thread` appended for sanitizer builds. Kova adds a `.gitignore` containing `*` to `kova-out/` if it doesn't have one. With `--out-dir=DIR`, Kova writes directly into that directory, without adding a mode subdirectory or ignore file.

Native outputs are named after `name` in `kova.toml` (or the standalone file name without `.kova`):

- **Program** (root module has `fn main`): the executable `<name>` (`<name>.exe` on Windows).
- **Desktop C library** (no `main`, and an `export c fn` in any module): `lib<name>.a`, `lib<name>.so` (`lib<name>.dylib` on macOS) and `<name>.h`. For Windows the three files are `<name>.lib` (an import library), `<name>.dll` and `<name>.h`. The header declares the exports and the types they name; its first lines give the link flags, as `// Link lib<name>.a with -lm, or lib<name>.so.` See `kova doc c-abi#exports`.
- **Program in `cmd/<name>/`**: the executable `<name>` (`<name>.exe` on Windows), beside the package's own outputs. `<name>` may be the package's name if the root module has no `fn main`.
- **Kova-only library with no programs**: `kova build` checks it and exits 0 without writing outputs. Use it through `[deps]` in another package.

For Android and iOS library outputs, see `kova doc platforms#mobile-libraries`. For `browser-wasm`, a program builds to a folder for a web server (`kova doc platforms#a-page`). A JavaScript library builds to `app.js`, `app.wasm` and `app.d.ts` (`kova doc javascript#the-module`).

Kova prepares all outputs before publishing them under a lock on the destination directory. Concurrent builds publish one at a time. Use a separate output directory if you need to keep the result of a particular build. Standard output lists just the written paths, one per line, relative to your working directory. Output paths can't contain newlines. Diagnostics and source rewrite notices go to standard error. When building one native program, use `bin=$(kova build --release cmd/migrate)` and run `"$bin"` if the build succeeds. From a package's parent, `kova build app` writes `app/kova-out/dev/app` when the package and its folder are both named `app`.

An unsanitized native program without C or exports links with Kova's built-in linker and needs no C toolchain. A native program that imports `c`, lists C libraries, sources or macOS frameworks, exports functions, or is sanitized links with the system C compiler. The import decides, not its use: a program whose `import c` nothing uses links that way too (and is told so by `unused-import`).

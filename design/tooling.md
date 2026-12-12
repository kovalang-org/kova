# Tooling and tests

Part of the [design brief](README.md). Related: [Builds](build.md#compilation) (native tiers and run paths), [Control flow and forms](control-flow.md) (the forms the formatter writes).

## Tooling

- **The language is Kova: its files are `.kova`, its command `kova`.** One word for all three, learned once, as Go's `go` and `.go`. A name, not an acronym: Finnish *kova*, hard; the Slavic root *kov-*, to forge, metal.
- **The compiler answers questions** (planned): the type of an expression, the callers of a function, the tests that reach a function, the operations on a type. The demand-driven build already knows each. The signature and docs of a symbol come from `kova doc`.
- **`kova doc` serves the language guides, recipes and package API docs** ([Documentation](doc.md)).
- **All errors are reported at once**, as structured output with suggested fixes.
- **A rule that refuses code that would otherwise compile stays only when its fix gives the same result for every input.** Nothing silences a rule, so one that guesses what the writer meant leaves a writer who meant the code as written only a worse spelling of it. Two forms do one job, in the sense of [One way per job](README.md#principles), only where they agree on every input; where they differ, both compile and their docs say how. A form Kova doesn't have, as Go's `filepath.Base(p)`, fails anyway, and its rule only words the error. [Strings](strings.md#alternatives-considered), [Effects](effects.md#alternatives-considered) and [HTTP](http.md#alternatives-considered) list refusals this rules out, as `s.split("\n")`, a span on the calendar clock and a literal `content-length` header.
- **A fix that writes code is an edit**: the text it puts in place of what, with the import and the `io` it needs. The test suite applies every edit and checks the result, so a fix that doesn't compile is a failing test, not a bad suggestion shipped. A fix that offers two ways, or needs a value it can't know (`n` in `xs->reserve(n)`), stays words.
- **A name a fix binds is written nowhere else in its function**, so an applied fix never causes `shadowing` and a reader never meets two meanings of one name: `let b_ptr2 = …` where the function declares a `b_ptr` further down.
- **A fix for an unknown name offers the nearest names by spelling, at most three**, never the whole set it chose from: one close name is what the writer needs, and a list that grows with `std` tells nothing. Rust and Go do the same.

### Formatting

- **One formatter, no options, built into the compiler.** A file's layout depends only on its code and a fixed width of 100 columns; it ignores how the writer broke lines. The same code written by two agents is the same text, and a reader learns one form. The writer keeps comments, and one blank line between statements, or between constants in a row, where it left any; other declarations are always one blank line apart.
- **In development mode, each command that checks a file formats it first and rewrites it if needed.** Formatting is the one fix the compiler can apply alone, so an agent never spends a retry on it. The command lists the files it rewrote, since the agent's copy of them is stale.
- **The formatter never changes meaning.** Before writing it confirms the new text parses to the same tree with the same comments. A file that doesn't parse is left alone.
- **A rewritten file is replaced whole or not at all.** Every source rewrite and every file `kova build` writes goes to a temporary file that is synced and renamed over the old one, so a crash or a full disk leaves the old file, never a truncated one.
- **A file `kova` can't read or write is reported with its path, the operation and a fix**, as other command-line errors are, with no diagnostic code: the writer fixes the machine, not the program.
- **Nothing is aligned in columns.** Field types, `=` signs and trailing comments follow what is on their own line, so a longer name changes one line of a diff, not its neighbours.
- **A block always breaks**: `{` ends its line, each statement has its own, `}` starts the last. An empty block is `{}`.
- **A `struct` or `enum` declaration has one field or variant to a line**, and a variant's fields are one to a line too.
- **A `match` always breaks across its outer braces, and the formatter owns arm braces.** A single simple statement that fits stays inline, `Op.Add => return 1`; a wrapped statement, a block statement or several statements take `{ … }`; an empty arm is `Pattern => {}`. Grouped alternatives follow the list rule below, the last ending in `=>`.
- **A list broken across lines has one item to a line and a comma after each, the last included**; a list on one line has none. Adding an item changes one line of a diff. A struct literal is a list, like a call's arguments: `ParseError{ at: pos, got: c }` stays on its line when it fits.
- **A call whose one argument is an array literal hugs it**: `([` and `])` stay on the call's lines and the literal breaks at its own brackets. `List<T>.from([…])` is the usual way to fill a list, and without the hug it costs two lines and an indent. Go's composite literals and Prettier's last-argument hug read the same.
  ```
  var users = List<User>.from([
      User.new("eve", 2, 10, false),
      User.new("bob", 1, 5, true),
  ])
  ```
- **A broken expression leads each line with its operator** and breaks at its loosest operators first, so the layout shows which operator binds tighter.
- **Two or more consecutive method calls stay on one line when they fit.** Otherwise the receiver starts the chain and each call starts a new line with `.` or `->`, breaking its arguments only if they still don't fit. Fields and indexes separate runs of calls: `a.b.c()` is a single call on `a.b`. A broken chain gets parentheses unless it can use delimiters that already enclose it, as in a call's arguments or inside index brackets. A leading `try` stays before the chain. When the chain is a call statement without `try`, only the receiver of the final call goes inside the parentheses so the final call remains a statement. This rule does not break lines inside string interpolation holes.
- **Parentheses around a whole value belong to the formatter**: it adds them where a `let` value must break and removes them where it fits. A loop header past the width breaks inside such parentheses, as a long `if` condition does. Parentheses around part of an expression are the writer's, and stay.
- **A range bound that is a binary expression is written in parentheses**: `(a + b)..<n`, not `a + b..<n`. The `+` is spaced and `..<` isn't, so without them `b` looks grouped with `n`. Kova requires parentheses wherever precedence misleads ([`??`, bitwise operators, `&&` beside `||`](expressions.md#literals-operators-and-expressions)).
- **`taskgroup (io) {` has a space before `(`**, as `test "…" (io) {` does, setting a block header apart from a call.
- **A `let` or `var` whose value is a literal given a type is written with the type on the name**: `let z = u8(5)` becomes `let z: u8 = 5`. A conversion of anything but a literal, `u32(count)`, is work and stays. Writers type either form; readers see one.

### Typed locals

- **A `let` or `var` shows its type after its name, unless its value, after `try`, starts with exactly that type or is a string or `bool` literal**: `let n: usize = xs.len()`, `let raw: Map<String, String> = try load(path)`, but `let user = User.new(name)`, `var seen = Set<u32>.new()`, `let w = u16(n)`, `let done = false`. Why: a reviewer reads a diff with no compiler, and after a plain call the type lives in a signature the diff may not hold. With the rule, the left edge of a body lists names and types, and a changed result type shows at every local that holds it. An alias or a C typedef of the type counts as the type: `let p = Scores.new()` (an [open question](#open-questions)). A loop's item shows none. A read-only view is not marked, since in a program that compiles it behaves as a copy would; a writable view carries `mut` in its type, as parameters do: `let slot: mut Slot = mut m.slots[i]`.
- **The check writes a missing type, not the formatter.** A development command that checks a package and finds no error writes each missing type, spelled as the file spells types, adds an import if one is needed, formats, checks again and only then writes the file and lists it. The layout stays a function of the text alone; a type depends on other modules' signatures and dependency versions, which a formatter shouldn't read. A package with an error gets no types, since a type beside an error may be the error's. A type the file can't name stays unwritten. A `[]u8` local whose value is `s.bytes()` becomes `let b: []u8 = s` (an [open question](#open-questions)).
- **An inserted type for an arithmetic, bitwise or logical expression keeps an alias when every operand uses that same alias, the result has the same underlying type, and the alias is in scope.** With `type Vec3 = f64x4`, `-a` uses `Vec3` when `a` does, and `a + b` uses `Vec3` when both operands do. Mixing `Vec3` with `f64x4` or another alias for it uses `f64x4`. Comparisons use `bool` or the appropriate SIMD mask, never an operand's alias.
- **A written type is the writer's: automatic type insertion never replaces it.** One its value no longer has is a `type-mismatch` whose fix writes the value's type. A silent refresh would turn a deliberate `let total: u64 = sum(xs)` into a `u32` that overflows.
- **A fix writes a `let`'s type by the same rule**, in its words and its edit, so no fix shows what `untyped-local` refuses. Where the type can't be known yet, as in a parser's fix, the `let` stays untyped.

### Modes and warnings

- **There are two modes, and one flag chooses.** With no flag a command is a development build: the fast tier, and warnings that don't stop it. With `--release` it is the production build: the optimising tier, [manifest settings](build.md#release-settings), and warnings are errors. No other flag changes how strict the compiler is. `check --release` asks whether a package would ship without generating code. A dependency's warnings are its author's: a build shows only its errors ([Packages](modules.md#packages)).
- **Release mode skips automatic source rewrites.** An unformatted file is one `format` error at the first line the formatter changes, showing that line before and after and how many more lines change: the fix is to run the formatter, and nobody applies a whole diff by hand. A missing required local type is an `untyped-local` error with an edit fix. `kova check --release --apply=code,...` can still apply edits for the named diagnostic codes, and `kova build --release` still writes build outputs.
- **`kova check --apply=code,...` applies the edits of the named codes, then answers as `kova check` would.** It checks and edits for up to 50 passes, then prints each file it changed, each diagnostic of a named code left and why, and a summary, `passes 2, applied 6, left 0, 2 other errors`, which counts the errors of other codes the last check found. It exits 1 while any error is left, of a named code or another, by `kova check`'s rule for the mode: with `--release` a warning is one. A script or an agent reads exit 0 as "the files check clean"; an apply that leaves them failing, even by an error its edits made of another code, must not say otherwise.
- **A warning is code that compiles and is probably unfinished.** In a development build the program still builds and its tests run. The warnings:
  - A local, loop counter, pattern binding or import never read; a `var` assigned and never read; an `import c` in a file that names no `c::`.
  - A parameter never read. One whose signature is fixed from outside, as a callback's, is named `_`. In `main` the parameters are its own choice, so an unread one is left out; so is an `io` a C wrapper never reads ([C ABI](c-abi.md)).
  - A function, constant, struct or enum with no `pub` that nothing in its module refers to, tests included. Two functions that call only each other count as used; one that calls only itself doesn't. An unread field is not reported: a type is built up a field at a time.
  - A `var` that never changes, which is a `let`.
  - A `mut` parameter that never changes, `unchanged-mut`. One only written counts as changed, as does one whose pointer field goes to a C parameter without `const` ([C ABI](c-abi.md#a-c-handle)).
  - An `own` parameter never moved, assigned or borrowed with `mut` or `->`, whose type, unless a type parameter, neither implements `std::Cleanup` nor holds a value that does, `unused-own`: the caller gave the value up for nothing. A drop that does something, as closing a channel, is a use, and an `export fn`'s `own` frees what C gives up, so those stay quiet.
  - A statement after a `return`, `break`, `continue`, `panic(…)` or a `for { }` no `break` leaves; only the first in a block.
- **A function or test with an error gives no warnings**, because the error may hide the use; an error reported as a warning because no test or `main` reaches the function counts ([Compilation](build.md#compilation)). An unused function, type or import is reported only when no file of its module has an error.

### Commands

```
kova init  [--name=NAME] [dir]
kova add   <git-url>[@version] | <dep>[@version] | <path>
kova check [flags] [path]
kova test  [flags] [path] [--name=NAME] [--list] [--no-cache]
kova run   [flags] [path] [-- args…]
kova build [flags] [path] [--out-dir=DIR] [--target=OS-ARCH]
kova doc   [flags] [name]
kova version
```

- **Eight commands, one job each.** `check`, `test`, `run` and `build` work on a [target](#targets); `init` and `add` write a package's files; `doc` reads documentation; `version` prints the compiler's version. There is no `fmt`, since every check formats; no `clean`, since outputs sit in one folder and the machine cache keeps its own quota and hashes each dependency it uses; and no `install`, `remove` or watch mode.
- **`kova run` runs a program.** Its output and exit status are the program's; Kova's diagnostics go to standard error; the program sees its own name as its first argument, and the caller's working directory as its own. Go has both `go run` and `go build`, and so does Kova ([Run paths](../src/design/build.md#run-paths)).
- **The program's arguments follow `--`, always:** `kova run -- in.txt`, `kova run cmd/migrate -- --dry-run`, `kova run hello.kova -- in.txt`. The separator keeps the compiler's flags and target apart from the program's arguments without looking at which files exist.
- **`kova build` writes what its target produces** into [`kova-out/`](#build-outputs): the package's program or [C library](c-abi.md#building-and-linking), and each program in its `cmd/`. A Kova library with none of these has nothing to write: `build` checks it, says that a Kova library is used through `[deps]`, and exits 0.
- **`kova init [dir]` makes a package** in `dir`, created if missing, or in the working directory. It refuses a folder that already holds a `kova.toml` or a `src/`. The package's name is `--name`, or the folder's name in `snake_case` (`http-proxy` gives `http_proxy`), printed either way; a name that is still not a module's, or is reserved, is an error that names `--name`.
- **`init` adopts what is there.** The `.kova` files directly in the folder move into `src/`, listed. Every name and collision is checked first, so a refusal moves nothing. Only a folder with no `.kova` file gets the template, a `main` that prints a line and a test that passes, which pass `kova check --release` and `kova test`. Files it moved get no invented `main`, which would turn a library into a program. It never edits `.gitignore` ([Build outputs](#build-outputs)).
- **The word is `init`, not `new`:** the command works in place, in a folder that may already hold files, as `git init`, `go mod init`, `zig init` and `uv init` do. Cargo's `new` creates a folder and refuses an existing one.
- **`kova add` is the one way to write a `[deps]` line** ([Packages](modules.md#packages)); a Git line with no hash is an error whose fix is `kova add`.
  - `kova add <git-url>[@version]` fetches the package, takes the line's key from the dependency's own `kova.toml` and writes the line with its hash. With no version it takes the newest tag of the form `vX.Y.Z`, compared as numbers; other tags are ignored. Before writing anything, it refuses a package whose root module declares `main`, and a URL that differs from the one another package in the graph uses for the same dependency.
  - `kova add <dep>@<version>` changes the version an existing line asks for, the minimum the build may select.
  - `kova add <dep>`, or an existing dependency's URL with no version, changes nothing: it prints the version the line asks for, the version the build selects, and the newest tag, or that it couldn't look while offline. Run twice, `add` does nothing the second time.
  - Offline, an explicit version already in the machine cache is added; a new dependency with no version is an error.
  - `kova add ../lib` takes the name from the local library's manifest and writes a `path` line relative to the manifest of the package being edited. A relative argument starts at the working directory. Giving a listed path dependency's name prints its path.
  - Adding a local directory can replace the Git line for its package; giving a Git URL can switch it back. The rest of the manifest, comments included, is kept.
- **`kova doc` reads the documentation of the nearest package**, found as a target's is; outside a package it serves `std` and the guides. It takes no folder and has no `-C`: a writer changes directory, as for every other command.
- **`kova version` and `kova --version` print the version.** `--help`, `-h` and `help` print usage on stdout and exit 0, alone or before a command (`kova help test`); the flags also work after a command (`kova test --help`); a command with usage of its own (`build`, `doc`) prints it. Kova prints usage on stderr and exits 2 when the command is absent or unknown, or a required argument is missing.
- **A command another toolchain spells differently is an error that names Kova's:** `new` gives `init`, `fmt` gives `check`, `install` gives `build --release --out-dir=DIR`, `get` and `update` give `add`, `remove` gives deleting the `[deps]` line, `-run`, `-k` and `--filter` give `--name=`, `-o` gives `--out-dir=`, `kova hello.kova` gives `kova run hello.kova`, and a path ending in `/...` gives the path without it: a package is its whole tree.
- **A native code generation decline names the blocker and exits 125 unless a test failed.** If both happen, `kova test` reports both and exits 1. There is no other backend to fall back to.
- **`test`, `run` and `build` accept `--sanitize` or `--sanitize=thread`**, which need Clang ([Sanitizers](build.md#sanitizers-and-the-checking-heap)).
- **`--target=os-arch` checks or builds for another platform**, named as a package's [`targets`](modules.md#platform-differences) line names it: `linux-x86_64`, `linux-arm64`, `macos-arm64`. `check` takes every target, with code generation or not. `build` takes those this machine makes code for: from Linux or a Mac all three, a program of pure Kova for each with nothing else installed, C for another Linux through Clang and LLD, C for macOS only on a Mac. A C library and sanitized code build only on a machine of their target, which has their C compiler, C library and sanitizer runtimes. Go chooses the target by environment variables (`GOOS`, `GOARCH`), Cargo and Zig by a flag with a triple; Kova's is a flag, as every other choice of a build is, and takes the `os-arch` name, since the C library and the rest follow from it. Outputs go to their own [folder](#build-outputs).
- **`kova build --help`, the same text as `kova help build`, lists the targets this machine builds for**, each with what it needs here, and an unknown or unsupported `--target` is an error whose fix lists the valid names: those `check` takes for `check`, those this machine builds for otherwise. There is no `kova targets` command: Rust (`rustc --print target-list`), Go (`go tool dist list`) and Zig (`zig targets`) list dozens to hundreds of targets, Kova three, which fit beside the flag. So `build` and `doc` have usage of their own; the other commands share the general one.
- **`run` and `test` run code on the machine they run on**: their `--target` takes only its own target, and for another the error says to build with `kova build --target` and run the program, or `kova test`, on a machine of that target. Running another target's programs through an emulator or a remote machine, as Go's `go_$GOOS_$GOARCH_exec` and Cargo's `target.<triple>.runner` do, is a setting of Kova's own test suite alone, not public: a second way to run programs, and one more setting to learn, before any user has asked to test for a target they have no machine of ([Not yet](#not-yet)).
- **`debug_print(expr)` writes a value to standard error while debugging.** It is a built-in statement, as `panic(…)` is: no import, no `io`, a line of its own, no value. It writes `file:line: <expression> = <value>` with the value as a literal, so a string is quoted and an error union shows what it holds, to the real standard error even under a simulated `Io`. Every `--release` command rejects it, a dependency's too; it isn't erased from a release build, which would then behave differently from what was tested. So the call-site guarantee ([Effects](effects.md#effects)) is a release build's. The name says both words, as Zig's `std.debug.print` and Swift's `debugPrint`.
- **Tests, a fuzzer and debug-checked contracts are built in** (planned: the fuzzer and contracts).

### Targets

- **A command works on a target: a package, one program in its `cmd/`, or a standalone file.** A path names it, and no path means `.`. A path that doesn't exist is an error.
- **The package is the nearest `kova.toml` at or above the path** ([Packages](modules.md#packages)), so every command works from anywhere in a package, `docs/` included, as `git` and `cargo` do. When the package's folder isn't the working directory, the command prints `package <name> at <dir>` on standard error: a development command rewrites files there.
- **What each path means:**

| Path | `check` | `test` | `run` | `build` |
|---|---|---|---|---|
| the package's folder, or a folder in it outside `src/` and `cmd/` | the package: `src/` and every program in `cmd/` | every test of the package and of its programs | the package's program; with none, an error that lists those in `cmd/` | every program and library the package produces |
| a folder or `.kova` file under `src/` | the package | that module and those below it; a `.test.kova` file, its tests alone | the package's program | as for the package |
| `cmd/<name>/`, or a file in it | that program and what it imports | that program's tests | that program | that program |
| `cmd/` | every program in it | their tests | an error that lists them | every program in it |
| a `.kova` file elsewhere in a package, or with no package above it | the standalone file | its `.test.kova` file's tests | it | it |

- **Every other path is an error.** A folder with no package above it gives one that names a file, as `kova run hello.kova`, or `kova init`; a path in a `testdata/` folder, or a file that isn't `.kova`, gives one too.

- **A standalone file is `x.kova`, `x.test.kova`, or both, with a package root module's rules, named `x`.** It imports `std` alone: no dependencies, no other file, and no `import c`, whose error names `kova init`. A program that needs a second file is a package, and `kova init` makes one from loose files. A folder of `.kova` files with no manifest is no target: it would be a second way to write a package, without dependencies, `public` or `cmd/`, and a folder of scripts would put every script's `main` in one module.
- **A command checks what its target holds, and no more.** `check` of the package checks every module and every program, each `main` a root of what is [reached](build.md#compilation); `test` of the package runs every test and no program; `run` and `build` of one program check what that program reaches, so a broken example doesn't stop `kova run cmd/server`. A development rewrite touches only the files the command checked, and lists each.

### Build outputs

- **`kova build` writes into `kova-out/<mode>/` beside `kova.toml`, or beside a standalone file.** The modes are `dev`, `release`, `dev-sanitize`, `release-sanitize`, `dev-sanitize-thread` and `release-sanitize-thread`. A program is named after its package, its folder in `cmd/` or its file; a C library writes `lib<name>.a`, `lib<name>.so` (`lib<name>.dylib` on macOS) and `<name>.h`. A build for another target than the machine's own (`--target`) writes `kova-out/<os-arch>/<mode>/`, so it never replaces the machine's own build, which a script may be about to run.
- **Each mode has its own folder, so the path shows what ships.** A sanitized or development build never replaces the release binary a script is about to copy.
- **`kova-out/` holds a `.gitignore` of `*`**, written with the folder. A package then needs no ignore line, a standalone file's build doesn't show in version control either, and no command edits a file the writer owns. The name is `kova-out`, not `out`: C projects and many programs write an `out/` of their own, and no module can be named with a hyphen. Zig's `zig-out/` is the same choice.
- **`--out-dir=DIR` writes the outputs straight into `DIR`**, relative to the working directory, with no mode folder and no `.gitignore`.
- **A build puts its outputs in place as a set, or not at all.** Each is written privately first, then all are moved into place under a lock on the destination, so two builds into one folder, from two worktrees sharing an `--out-dir` say, never leave the header of one beside the library of the other. A later build may replace what an earlier one wrote: a job that must keep one build uses an `--out-dir` of its own.
- **`build` prints only the paths it wrote on standard output**, one per line, relative to the working directory, once every output is in place; its diagnostics go to standard error. So `bin=$(kova build --release)` works, and a script or a grader needn't guess the name.

### Flags and exit status

- **A flag that takes a value is written `--flag=value`, and only so.** `--sanitize` takes an optional value and the path is optional, so in `kova test --sanitize thread` the next word could be either. A value written as a separate word gets a one-line correction (`--seed 7` gives `--seed=7`), and an unknown flag names the nearest.
- **Flags go anywhere before `--`**, before or after the path: `kova run app --release -- a b` is `kova run --release app -- a b`. Every command has one flag-placement rule; as in Cargo, `--` already separates program arguments. Refusing flags after the `run` path would catch the Go habit of putting program arguments there without `--`, but would make `run` the only exception.
- **Exit status: 0 success; 1 an error, a failed test, or a test selection that ran none; 2 bad usage; 125 a code generation decline.** Once `kova run` starts the program, its status is the program's, so a script that must tell a build failure from the program's own 1 builds first, then runs the output.

### Output used by repository tools

Use the exit status when it answers the question. For artifacts, read successful `build` stdout as the LF-terminated relative paths described above; in particular a single-program build returns one executable path. Never infer it from the layout of `kova-out/`. Benchmarks that still compare with old compilers detect the public `--out-dir=DIR` flag in `--help`; only compilers predating the flag use the old working-directory convention. `tools/kova_output.py` owns the Python readers and provides the same readers to shell probes. Code that explicitly tests what a user sees (help, diagnostics, replay commands and snapshots) can still assert the displayed text.

- **Tests:** for the single-line test names used by tools, stdout reports one row per test that ran or hit the cache, after any `formatted` or `typed` notices from a development check and its warnings, which end in their count (`2 warnings`). `pass`, `FAIL` or `cached`, then two spaces, introduce the source path and the quoted name. The six-space-indented lines below are data, not verdicts: captured output, panic or error details, up to 16 development error-trace sites and other context can be added there without changing the framing. Keep the trace in backend comparisons; omit it only when reusing a development snapshot for a release test. A failed row can end with a four-space-indented `replay: ` command; comparisons across invocations ignore it. The last line reports attempted, passed and failed counts, with an optional cached count (also included in passed). A scoped run reports `N of M tests (SCOPE): …` and can omit zero failures. Compare counts as counts, not by reconstructing the summary sentence. A successful empty run is not evidence that a test passed. The internal `--internal-test-fragments` probe emits `native selected test: N emitted fragments` on stderr; probes that request it read the count separately from the report.
- **Diagnostics:** for decisions about a rejection, use the status and the severity/code in a located `file:line:column: error[code]:` or `warning[code]:` header, not the sentence following it. The internal check-batch driver already supplies codes and status as JSON lines. Exit 125 means a native decline; its `native test/run/build blocked` diagnostic carries the reason and, for a declined test root, an optional tab-separated test identity. Do not infer a decline from incidental wording without the status.
- **Incidental output:** a leading `package NAME at PATH` notice on stderr identifies a package found from outside its root. It is neither a diagnostic code nor program output. The shared helper strips it only when comparing results for that package. The helper leaves other stderr alone. A panic's reason and optional source site can be read from its `panic:` detail; frames are additional details, not additional failures.

`fast` routes a change to the CLI output writers or the shared reader to one live smoke per consumer lane, not the full lanes: a differential seed, a scoped core/LLVM test, one benchmark build and executable check, one checked-heap probe fixture, one docs diagnostic and scoped output through the soundness and native acceptance readers. Update the shared reader and its tests together when changing this framing.

## Tests

- **Tests live in `.test.kova` files** beside the code they test. A `test` block anywhere else doesn't compile.
- **A test file sees the whole module**, since a module has no file-private scope. Nothing in an ordinary file can refer to a test file, so helpers that build fake servers or a simulated `Io` can't leak into production code.
- **The runner supplies the real OS, a simulated world, or neither:** `(io: std::Io)` reaches the real OS; `(sim: testing::World)` gets a fresh simulated world, freed at the end; a test may take no parameter. Any other parameter is `test-parameter`.
- **Tests run at once, those that take the real `std::Io` included, each in a process of its own, as many as the CPUs `kova` may use** (on Linux its CPU affinity, which `taskset` sets). A process shares no memory, environment, working directory or signal state with another, so what tests running at once share is the host's: its files and its ports. A test makes its own of each at little cost (`fs::mkdtemp`, port 0), so no test needs a word to run beside the others, and Cargo runs a crate's tests at once by default too. A test that does gets the same verdict whichever tests run beside it, and its pass can be reused alone. The report lists the tests in file and source order, whichever ends first, so a run's output is the same text every time. A suite of 72 tests that each run `git` takes 7.0 s one at a time and about 2.5 s at once on 12 CPUs. A run with a per-test time limit runs one test at a time: its watch reaps every process the run adopts.
- **A test still running after 60 seconds is named on standard error**, `test src/cache/lru.test.kova: "evicts the oldest" has been running for over 60 seconds`, and again at 120, 240 and each doubling, while the report on standard output waits for it. The report lists results in file and source order, so one long test holds back every result after it, and a hung one showed nothing at all: a slow test of a library port ran 21 minutes with no output. The results before it show as soon as they are known. The line ends no test and changes no verdict, so the report is the same text on a fast machine and a slow one; it goes to standard error, beside the report, so a script reading the report never sees it. Cargo prints the same notice after 60 seconds; Go's `go test` instead ends a run after 10 minutes by default. Whether a run has a default time limit is an open question (below).
- **The tests of one run share their address layout, never memory.** A run loads its tests' code once and forks each test from a process that holds it, so the tests one worker runs find the code, the libraries, the heap and the stack at the same addresses, which the run's selection decides; a test is still a process of its own, and nothing one test does reaches another but through the host's files and ports. That is enough: Cargo, `go test` and `zig test` run a package's tests in one process, memory and all, and an address is a live input: a test that can observe one (formatting a pointer, raw pointers) never reuses a pass, so a layout's sameness can't make a pass mean more than a fresh run would.
- **A simulated test takes its world as a plain read-only parameter, and calls its methods with `.`:** `sim.set_env(…)`, `sim.set_now(…)`, `sim.signal(…)`, `sim.stdout()`. The world is state built for sharing, as a channel is ([Concurrency](concurrency.md)): every `io` view of it and every task on it reaches it, in seeded turns. `->` would claim the world alone, which no test has while a task group runs on it, so a signal can reach a running server from the test's body.
- **A simulated disk is set up through the normal API**, an `fs::FileWriter` opened and written. Fixture methods cover only what a program doesn't set itself, such as its environment.
- **A test's seed is fixed per test, derived from its name**, so a cached pass stays valid and a failure repeats. Every test hashes with it, whatever it takes, so a `.hash()` gives the same value on every run and a test that uses a `Map` can reuse its pass; a program outside `kova test` keeps the system's seed ([Collections](collections.md)). A simulated world takes it too. `--seed=N` gives every test that seed instead and is never cached. A failed simulated test prints its seed, and a failed test's replay command carries `--seed=N` when the run was given it, so the replay hashes as the run did. In a world the seed decides the order of the world's tasks and the bytes `std::random` draws. It never moves a clock: the fake clock moves only when every task waits. It never makes a call fail ([Effects](effects.md#effects)). A world reports 3 CPUs by default, so multi-worker paths and uneven chunks are exercised.
- **`kova test` can reuse a development test's pass.** The compiler still checks and builds the selection. A hit shows `cached` instead of `pass` on the test's line and counts towards both `passed` and `cached` in the summary. `--no-cache` (or `KOVA_TEST_FRESH=1` for scripts) skips reading and writing passes, as do `--release`, `--seed=N`, sanitizers, the checking heap, and an environment that sets a variable of the loader or the allocator (`LD_*`, `DYLD_*`, `MALLOC_*`, `MIMALLOC_*`, `GLIBC_TUNABLES`) or one of `kova`'s internal ones (`KOVA_INTERNAL_*`, but those that only have the compiler write a report), which can change what a test runs without changing what it is sent. Failures are never stored; a test that expects a panic is stored only if the panic matched.
- **Only tests proved independent of live inputs can reuse a pass.** A test taking `std::Io` or reaching `debug_print` or a `c::` call always runs. The same goes for other host-dependent operations, such as formatting a pointer's address, and images that load foreign code, run from an executable file, or reach package raw-pointer operations that could observe or change process memory. A simulated test reuses a pass only when its module has no `testdata` entry and that absence is known. Even an empty directory or a dangling link rules out reuse: caching a world that starts with fixtures would require keying the relative paths, directory entries, file bytes and link targets of the very snapshot the test reads.
- **A test's key is what it can run**: the code and data its entry reaches, all the code it can run though its process holds the other tests' too, the entry, its capability, seed and whether a panic note is asked for, plus the expected panic prefix, compiler build, installed runtime and inherited resource limits such as stack size. A test that can reuse a pass observes nothing outside its key, so a pass is reused only where a fresh run would be the same run. An edit reruns the tests whose reached code it changes, and no other; adding a test, narrowing the selection or copying the package elsewhere leaves the other passes alone. What the compiler makes for a test's code (an anonymous function's body, a task's callbacks, an interface's table, a type's equality, hash, clone and display) is named from what it is for, never from a running count, so adding a function, a type or an implementation elsewhere leaves them alone too. The code that frees values is the exception: one body frees every kind of value the image frees, so code that frees a new kind reruns every test that frees a value. Where the selection defines a name twice, every test is sent the whole selection and none reuses a pass. A test that reaches a function of `std`'s C always runs, though the tests beside it don't: its library is opened by path, which the key would have to hash and pin as it does the runtime's file, for few tests (`std::math`, `std::crypto`). A panic caused by resource exhaustion is not reusable, even if it matched. Runtime output, including error traces, is not part of the key or the stored pass. The cache is disposable and shares the machine cache's size limit.
- **A test's name is unique in its module**, because a report names a test by it.
- **A failed `testing::expect` ends its test and names the line of the call**, with both sides' values where it compares two.
- **`testing::expect(a op b)`, with `op` one of `==`, `!=`, `<`, `<=`, `>` and `>=` at the top of its argument, shows both sides when it fails**: the condition's text, then each side's text and its value in its literal form, the values in one column. A literal side, or a variant with no fields, as `ParseError.Empty`, shows only in the condition, its value its text. The sides are evaluated once each, left to right, as the comparison alone evaluates them, and it takes whatever the operator takes, a slice beside a `List`, an optional beside a value; any other condition fails as `expect failed`. Formatting happens only on a failure, so a pass costs the comparison. Swift Testing's `#expect(a == b)` and pytest's `assert` do the same. Why: one form compares any two values and says how they differ, so a test needs no second assertion to be read when it fails.
  ```
  expect failed: u.next_entries() == tt.wentries
    u.next_entries(): [Entry{ term: 1, index: 2 }]
    tt.wentries:      []
  ```
- **`testing::expect(r.error == e)` checks the error a result holds**, and a failure shows `r.error: null` for a value, or the other error. Where `e` is an error, not a `?E` that may be null, the check fails wherever `r` holds a value, so it may read the error of a call whose value a line can't drop, as an `fs::Lock`, an `fs::Draft` or a `#must_use` function's: where it passes, there is no value to drop. Any other read of such a call's `error`, `!=`, `== null`, a comparison inside another or outside `expect`, drops a value where it passes, and is refused as one. Why: one form compares an error as it compares anything else, and binding a lock only to drop it after the check would take a `hold` block for nothing.
- **`testing::expect_near(got, want, tolerance)` compares two `f64`s within an absolute tolerance.** The dry run's programs wrote `abs(a - b) < 1e-9` by hand, and a float result is rarely another library's exact digits ([`std::math`](expressions.md#stdmath)). A relative tolerance is a division the writer adds where the scale varies.
- **`testing::expect_wire(value, text)` pins a type's wire form**: the value writes exactly that compact JSON and reads back equal ([Encoding](encoding.md#jsonvalue-and-the-wire-test)).
- **No rule chooses between `if !c { panic("…") }` and `testing::expect(c)` in a test file.** They differ outside a test, so both stay.
- **A test that expects a panic says so in its header, with the start of the message:** `test "a stale handle panics on write" panics "the handle is stale" { … }`. It passes only if it ends in a panic whose message starts with the string; the location is never compared, so moving a line breaks no test. The string is required and not empty: `panics ""` would pass on any panic, a failed `expect` in the setup among them, as Rust's bare `#[should_panic]` does. It is in the header, not a `testing` function, because a panic can't be caught ([Panics](errors.md#panics)): the process ends, and a test runs in a process of its own. `panics` is a word only there.
- **A `test` block may `try` any error type.** An error that leaves fails the test and is printed in full, as a literal, with the `try` it left through. Development builds then show its recorded sites, before the replay command.
- **A failed test prints values in their literal form**, never through a type's own `format` ([Strings and slicing](strings.md)): a string in quotes with its escapes, a `List` as its items in brackets. A test's `debug_print` lines always show, passed or failed.
- **`kova test` selects tests by path and by name.** A path narrows to a module and those below it, or to one `.test.kova` file ([Targets](#targets)). `--name=NAME` keeps the tests named exactly `NAME`; one name in two modules runs both. A name is a sentence, with spaces and punctuation, so `--name` takes no wildcard: a group of tests is a path. A line number, `lru.test.kova:42`, would pick another test once an edit moved the lines; a name doesn't move.
- **A selection that runs no test fails**, naming up to three of the nearest names, so a rerun of a renamed test can't pass on nothing. A package with no tests passes. A narrowed run's summary says what it covered: `3 of 41 tests (src/net): 3 passed`.
- **A failed test prints the command that reruns it alone:** its `.test.kova` file, its name quoted for the shell, its seed when it takes a `testing::World` or the run was given `--seed=N`, and the flags that change how it runs, as `--release` and `--sanitize`, with paths from the working directory.
- **`kova test --list` prints `file: name` in file and source order**, without building or running tests. The file is relative to the package root regardless of the working directory, or the bare test file name for a standalone pair. Only line breaks in the name are escaped. It reads like a compiler's `file:line: message` and Cargo's `name: test`; split at the first `: `, which cannot be in a lowercase `snake_case` source path. A tab splits as reliably but reads worse; names alone, as in `go test -list`, can't tell two modules' same-named tests apart.
- **A module's test data lives in a `testdata/` folder in the module's folder.** It is never a module, and nothing in it is compiled or formatted, `.kova` files included, so an input with a deliberate error is safe there. A test that takes the real `std::Io` runs in its module's folder, so the relative path `testdata/in.json` finds the file however `kova test` was started, as in Go. A simulated world starts with the module's `testdata/` at `/work/testdata`, read-only. The copy keeps symbolic links with their original target text and never follows them on the host. In the simulated world a fixture link whose target is outside the copied tree resolves to nothing. A link within the tree behaves as in a real-Io test, so tests can exercise link handling; skipping links would silently change what the test sees. `testdata` is Go's name, which writers already reach for, and no module would want it.

```
src/cache/
  lru.kova            the code
  lru.test.kova       its tests, plus helpers only tests use
  testdata/           files its tests read: never compiled
```

```rust
test "precedence" { … }  // no parameter: cannot reach the OS, pass is cached

test "retry backs off" (sim: testing::World) {  // fake files, network and clock, seeded from the name
    let io: std::Io = sim.io()
    let start = time::monotonic(io)
    try fetch_with_retry("http://x", io)
    testing::expect(time::monotonic(io) - start == 700ms)
}  // simulated, so still cached

test "writes a real file" (io: std::Io) {  // asks for the real OS: always runs
    …
}

test "a stale handle panics on write" panics "the handle is stale" {  // passes only if it panics with it
    var m = std::HandleMap<u64>.new()
    let h = m->add(1)
    m->clear()
    m->at(h).* = 2
}
```

## Costs accepted

- `check` rewrites source files: an agent's remembered copy goes stale, and a command named `check` has a side effect.
- Nothing lines up in columns, so field types and runs of trailing comments are ragged.
- A written type is source. A changed result type costs an error, with its edit, at each local that holds it. A stale type in a dependency breaks a build its user can't edit; the fix is another version. Two branches that each change a type can merge cleanly and not check.
- A very long expression nested several levels deep formats as a staircase; it wants a `let`.
- A file with any syntax error isn't formatted until the error is fixed.
- A file in a directory `kova` can't write to isn't rewritten, even when the file itself is writable; a rewritten file's owner becomes the user who ran `kova`, and another hard link to it keeps the old text.
- `debug_print` lines are removed by hand before a release build.
- A test is not beside the function it tests: an agent opens a second file, or asks which tests reach the function.
- A test expects one panic, anywhere in its body: each misuse needs a test of its own, and a setup line that panics with the same first words passes it too.
- Every argument of `kova run` for the program follows `--`, a script's too: `kova run hello.kova -- in.txt`.
- A flag's value takes `=`: a writer who types `--seed 7` spends a retry.
- A program is named as a module is, so a binary is `http_proxy`, never `http-proxy`; an install that wants another name renames the file.
- A script beside a package can't import it: a program that uses the package lives in its `cmd/`.
- `kova-out/` keeps a copy per mode, and a build into a shared folder waits for another build's lock.
- A test reads its files from `testdata/` in its module's folder, never from a folder the package shares.
- Two tests that take the real `std::Io` and write one fixed path, in their module's folder or `/tmp`, or listen on one fixed port, race, and fail only on some runs: each makes its own directory and port.

## Alternatives considered

| Idea | Why not |
|---|---|
| Tests in the file they test, as Rust's `#[cfg(test)] mod tests` | Test helpers and `testing` imports sit among production code, and every file is longer for an agent to read. |
| A line-width setting, as `rustfmt`'s `max_width` | Two widths are two forms to learn, and changing it rewrites every file. |
| A formatter with no width, where the writer chooses line breaks, as `gofmt` and `zig fmt` | Line breaks stay each agent's style, so the same code isn't the same text. |
| A `check` that only reports formatting, with a separate `fmt` command, as `cargo fmt` | A retry for every slip, and a second command to remember. |
| Aligning field types, `=` and trailing comments in columns, as `gofmt` | One longer name changes every line around it in a diff. |
| Every operator of a broken expression at one indent, as `rustfmt` | Flatter, but hides which operator binds tighter. |
| A one-statement block on one line, `if c { return x }` | A change to the body would touch the condition's line in a diff, and crossing the width would reflow it. |
| A flag that turns warnings into errors, as `-Werror`, or one that relaxes them | Production code would be checked only when someone remembered the flag, or every test run mid-change would need one. Whether a build is for iterating or shipping already says it. |
| A test that hashes with the system's seed, its pass reused anyway, as Go caches a test that ranges over a map | A test that reads a `.hash()` could pass on one run and fail on the next, and reusing its pass would need the tool to tell `std`'s hashing from the package's. |
| `debug_print` erased from a release build, as C's `NDEBUG` | The release build would behave differently from the one tested. |
| A test's `debug_print` lines shown only when it fails, as `go test` shows output | Go hides it because `t.Log` stays in code for good; a `debug_print` can't, so one in a test was added to be read. |
| `dbg`, `print`, `debug` or another name for `debug_print` | `print` is the habit for real output, `debug` a log level elsewhere, `dbg` an abbreviation, `show` or `dump` common names in user code. |
| An assertion that compares two values, as Zig's `expectEqual(want, got)`, beside `testing::expect` | Two forms for one job, which tests split about evenly; its one `T` refuses pairs `==` takes, as a slice beside a `List`, since a slice is never a type argument ([Memory](memory.md)). |
| A slice as a type argument where a signature only reads it, so that assertion takes one | A body checked once for any `T` may write `var x: T` or `x.clone()`, both wrong for a slice: it would need a constraint "may be a view", as Rust's `?Sized`, for one assertion. |
| An assertion beside `expect` that takes slices | A third form for the same job. |
| `testing::expect_panic(f)` with a function value, as Go tests a panic with `recover` | A panic can't be caught, so the lines after it are dead and look live, and the whole test moves into a callback that can't use `io`. |
| No way to expect a panic, as Zig | Containers ship misuse paths that no test could then cover. |
| `should_panic` or `must_panic` for `panics` | There is one way to match, so extra words tell no tests apart; `should_` reads weaker than what it does. |
| A folder argument every command requires | `kova build .` in every package, and a command can't find its package from `src/cache/`. |
| A folder of `.kova` files with no manifest as a target, as Go before modules | A second way to write a package, without dependencies, `public` or `cmd/`; a folder of scripts would make one module of their `main`s. Go dropped it too: `go run .` needs a `go.mod`, `go run hello.go` doesn't. |
| Any `.kova` file outside `src/` as a program of the package | A test fixture, or a grader's copy of a submission, becomes a build input, and a development check rewrites it. A fixed `cmd/` leaves every other file the writer's. |
| Program arguments after the target with no `--`, as `go run . a b` and `python x.py a b` | Whether a word is the target or the program's depends on which files exist, and a build flag after the target goes to the program. |
| Outputs in the working directory, as `go build` and `cc` | `kova build app` from the folder holding `app/` collides with it, which most first builds in a blind trial hit; `kova build` from `src/` would leave a binary among the sources. |
| `out/`, `bin/`, `dist/`, `build/` or `target/` for the output folder | `out/` is many C projects' and programs' own; `bin/` is wrong for a library; `dist/` means a packaged release; `build` is the command; a target here is an `os-arch` pair. |
| One output folder for every mode | A sanitized or development build replaces the release binary with nothing in its path to show it. |
| An ignore line `init` or `build` writes into the package's `.gitignore` | A command would edit a file the writer owns, and a package written by hand or a standalone file's build would have no line. |
| `--flag value` beside `--flag=value` | Ambiguous where a flag's value and the path are both optional, and two spellings of one flag. |
| `-C <dir>` to name the package | A second way to name a target; `cd` is the one way for commands that take no path. |
| A fresh process image per test, each loading and binding the code it reaches | Starting one cost more than most tests: on a generated 50,000-line program whose 501 tests an edit of a function every test calls reruns, `kova test` took 5,491 M instructions, 160,900 page faults and 0.68 s of system time, against 4,124 M, 83,200 and 0.31 s with each test forked from one process that loaded the run's code. Its only gain, a fresh address layout per test, is nothing a pass depends on (above). |
| Tests that take `std::Io` one at a time unless each opts in, as Go's `t.Parallel()` | Go needs it because a package's tests share its globals in one process; a Kova test shares none, so the word would stand in the header of most tests that take `std::Io` only to buy back speed, and a suite whose writer leaves it out runs at the serial speed: 7.0 s for the 72 `git` tests, against about 2.5 s. |
| Tests that take `std::Io` at once across files, one at a time within a file | A file shares nothing its tests don't share with another file's, and its slowest file sets a suite's time, so a writer would split files for speed: the 72 `git` tests, 17 of them in one file that takes 3.1 s alone, took 3.7 s this way against 3.0 s at once in one reading. |
| A flag for how many tests run at once, as `--test-threads` | `taskset` already bounds it, and the machine-wide pool of job tokens ([Builds](build.md)) is to share the cores between builds. |
| A line number or a substring to select tests, as `cargo test parse` | Lines move with every edit; a substring of a sentence matches tests its writer didn't mean. A path groups tests, a name picks one. |
| `kova new`, or both `new` and `init` as Cargo has | The command works in place; two commands for one job. |
| `kova init --lib` | What a package is comes from its code; the flag would only change the template. |
| A `bin` key, or `_` turned into `-` in a binary's name | A second name for a program, and Rust's split between a crate's name and its package's. |
| `kova clean` | Nothing to clean: outputs sit in `kova-out/`, and the machine cache keeps its own quota and refetches what fails its hash. |
| A `kova targets` command, as `zig targets` and `rustc --print target-list` | Three targets fit in `kova build --help`, beside what each needs; a command would be one more to learn for a list that short. |
| `GOOS`/`GOARCH`-style environment variables for the target | A setting the command line doesn't show, left in a shell for the next build; every other build choice is a flag. |
| Target triples, as `aarch64-apple-darwin` | The vendor and C library parts are no choice in Kova: they follow from the OS and architecture. |

### Not yet

- **A warning for an enum variant never constructed, as Rust's:** a variant that arrives only from C or from parsing needs an exemption first. Adding it later breaks nothing.
- **A `panics` string matched anywhere in the message, as Rust's `expected`:** would come with a message that starts with a value the test can't know, as a port. Allowing it later breaks nothing; narrowing it would.
- **A wildcard in `--name`:** would come with tests that share words no folder groups. Adding it later breaks nothing.
- **Diagnostics and test results as JSON**, for editors and tools, behind a `--json` flag no command takes yet.
- **Files embedded in a program, as Go's `//go:embed`:** from a folder other than `testdata/`, so test data never ships.
- **Benchmarks beside tests, as Go's `Benchmark` functions.** Until then a benchmark is a program in `cmd/`.
- **A runner for another target's tests and programs**, an emulator such as `qemu-aarch64` or a command that copies and runs on a remote machine, as Cargo's `target.<triple>.runner`: would come with users who test for a target they have no machine of. Adding it later breaks nothing.

## Open questions

### Question 346: a value that starts with an alias of its type shows it

A `let` shows its type unless its value starts with it; an alias or a C typedef names the type differently: with `type Scores = Pair<u32, u16>`, `let p = Scores.new(8, 5)`; `let size = c::size_t(m)`, a `usize`. The rule above is A.
- **A: the alias counts**: `let p = Scores.new(8, 5)`. The value names the type once, by the name its writer chose; what `Scores` is lives in its declaration. Go writes `p := Scores{…}`.
- **B: only the type as the check spells it counts**: `let p: Pair<u32, u16> = Scores.new(8, 5)`. The left edge shows what the alias stands for, but the type appears twice, under two names.

A reader test that misreads aliased locals would favour B. Switching is a rewrite the check makes itself; no program breaks.

### Question 347: a `let` typed `[]u8` whose value is `s.bytes()`

`let b = s.bytes()` is a `[]u8`, but `s.bytes()` where a `[]u8` is read is `whole-bytes` ([Strings](strings.md)), so writing only the type, `let b: []u8 = s.bytes()`, makes a line the check refuses. The rule above is A.
- **A: the check writes the type and drops `.bytes()`**: `let b: []u8 = s`. The form `whole-bytes`' own fix leads to; the one place the check changes a value's text.
- **B: such a `let` stays untyped**: the check never touches a value, but a `[]u8` local's type isn't on the left edge.
- **C: `.bytes()` allowed in a `let` with its type written**: nothing rewritten, but an exception to `whole-bytes` and two forms for one value.

### Question 357: a default time limit for a test          (built as A, provisional)

A test that hangs, or loops on the CPU, runs until someone stops `kova test`; the run only names it on standard error after 60 seconds and at each doubling. Go's `go test` ends the whole run after 10 minutes and prints every goroutine's stack; Cargo only names the test.
- **A: the notice only** (recommended) — what is built: `test x.test.kova: "name" has been running for over 60 seconds`, and nothing ends.
  + a verdict never depends on how fast the machine is  − an unattended run with no limit of its own (a CI job, a script) waits on a hung test until something outside ends it
- **B: the notice, and a default limit of 10 minutes** — a test past it fails, `test ran past 10 minutes`, with its seed and replay command, and the run goes on to the others.
  + a hung test ends itself and is named in the report  − a slow machine can fail a slow test that passes elsewhere, and a long suite needs a flag to raise the limit
- **C: a public `--timeout=DUR`, no default** — the run's limit, only where asked for.
  + who wants a limit says so on the command line  − the run that hangs is the one where nobody thought to ask
Why A: *Failures are deterministic*: a limit makes a verdict depend on the machine's speed, and the notice already names the test, with the results before it shown, within a minute, well inside the limits agents' and CI's own command runners set.
Confidence: medium; unattended runs that wait out hung tests with no outer limit would favour B.
Easiest to reverse: A (adding a limit later breaks no passing test that runs under it).

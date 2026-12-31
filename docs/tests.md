---
id: tests
title: Tests and Simulation
section: language
summary: .test.kova files, testdata fixtures, test headers, testing::World simulated worlds, seeds, expect assertions, panic tests, debug_print
aliases: [test, testing, unit-test, assert, expect, mock, fake, stub, simulation, world, seed, deterministic, panic, should_panic, debug_print, dbg]
---

# Tests and Simulation

- [Test Files](#test-files): Put tests in `.test.kova` files; narrow by path or exact name, or use `--list`.
- [Cached Passes](#cached-passes): `cached` is a reused pass; force a fresh run with `--no-cache`.
- [Simulated Worlds](#simulated-worlds): Take `testing::World` to run against simulated I/O, including files you create.
- [Seeds](#seeds): A test's seed comes from its name and fixes its hashes; use the printed seed to replay a simulated failure.
- [Assertions](#assertions): Compare values with `expect(got == want)`, which shows both on a failure; test an optional for null before reading its fields.
- [Panic Tests](#panic-tests): Use `panics "prefix"` for a test that must abort with that message.
- [Tests in a Browser](#tests-in-a-browser): A package for a page has its tests run in a browser of yours, without a window; `KOVA_BROWSER` picks one.
- [Debug Printing](#debug-printing): `debug_print` writes to real stderr even with simulated I/O.
- [Test Output](#test-output): A passing test shows its `debug_print` lines; a failing one shows all it wrote; a long one is named on stderr.

## Test Files

- Tests live in `*.test.kova` files beside the code. A `test` block in any other file is `test-placement`.
- Put [target words](platforms.md#what-a-package-is-for) before `.test`: `watch.linux.test.kova` runs only on Linux, even in a package without a `targets` line. `kova test` counts tests for other targets separately, not as passes. Asking for such a test by name or file is an error.
- A test file belongs to its module and sees private declarations. Ordinary files can't refer to anything declared in a test file.
- A test file's imports are its module's. If `app::store` imports `app`, a test file of `app` that imports `app::store` closes an `import-cycle`: put that test in a test file of `app::store` instead.
- Test names are unique within a module (`duplicate-test`).
- Each native test runs in its own process, several at once, up to the CPUs `kova` may use (on Linux, `taskset` lowers it). Results are printed in file and source order whichever test ends first. A standalone `example.test.kova` runs with `kova test example.test.kova`.
- Native tests that take `std::Io` can run concurrently. Give each test its own temporary directory (`fs::mkdtemp(io)`) and its own port (`net::Listener.open("127.0.0.1:0", io)`, then `listener.port()`), never a fixed path or port: two tests that share one fail only on some runs.

At the package root, `kova test` runs every test for this target, including those under `cmd/`. Pass a directory under `src/` or a non-test `.kova` file there to select the module and its descendants. Pass `cmd/` to select all command tests, or `cmd/<name>/` or a non-test `.kova` file there for one program. A `.test.kova` path selects tests in just that file. From inside a module or command, the working directory is already that selection.

Use `kova test src/cache --name='a cache hit'` to keep only tests with the exact name. The same name in different eligible modules runs in each of them. Names aren't patterns. Use several paths in one package or repeat `--name` to select more tests. `kova test src/cache src/net --name=hit --name=miss` runs each test named `hit` or `miss` under either path once. If any path or name matches none of the selected tests, the command exits 1; a whole package with no tests succeeds. The summary shows how many tests were selected out of those eligible by path.

Add `--list` to list tests without building or running them. It checks the manifest and selected directory layout but skips imports. Each line on stdout is `file: name`. The count of tests for other targets goes to stderr. Paths are relative to the package root, or just the file name for a standalone test file. Split at the first `: `, even if the test name contains another. Lines are ordered by file, then by declaration order; only line breaks in names are escaped (`\r` or `\n`).

A failed test prints a `replay:` command. Run it from the same working directory to rerun just that test. It keeps the release and sanitizer flags, and includes the seed for a test that takes `testing::World`, or for every test when the run was given `--seed=N`.

| Header | Gets |
|---|---|
| `test "name" { }` | No `std::Io`. C calls and `debug_print` still reach the real OS |
| `test "name" (sim: testing::World) { }` | A fresh simulated world; I/O goes through `sim.io()` |
| `test "name" (io: std::Io) { }` | The real OS, for integration tests |

- Any other parameter type is `test-parameter`.
- A test returns no value; a bare `return` passes. The body may `try` any error type; an error that leaves fails the test. The report names the failing `try` and prints the error as a literal (`E.Bad{ at: 3 }`). In development it also prints the recorded error trace before the replay command (see `kova doc errors#error-traces`).

**Fixture files.** Keep fixtures in `testdata/` beside the module's `.test.kova` files. Kova never compiles or formats anything in that folder, including invalid `.kova` files you use as inputs.

- A test taking `std::Io` runs with its module's folder as its working directory, so `testdata/input.json` works no matter where you start `kova test`.
- A test taking `testing::World` starts with a read-only copy of the module's fixture files and directories at `/work/testdata`, also reachable as `testdata/input.json`. Symbolic links keep their target text; the runner never follows them on the host, and a link to a target outside the copied tree resolves to nothing in the simulation. Write temporary files elsewhere in the simulated world, for example under `/tmp`.

## Cached Passes

On Windows, `kova test` runs every selected test each time. It keeps no passes.

Development runs can reuse a passing result when the test depends only on inputs Kova can check. A test that takes `std::Io`, uses `debug_print`, calls package or dependency C, or reaches raw-pointer operations in package code always runs. A simulated test can reuse a pass if its module has no `testdata` entry. Even an empty directory or a dangling link counts as an entry.

Calls to the C implementations of `std::math`, `std::checksum` and SHA-256 in `std::crypto` can reuse passes. Kova includes the bytes of each library the test reaches in its key and limits reuse to the same system boot. Other calls into `std`'s C always run.

Kova still checks and builds the selection. An edit reruns tests that reach changed code or data. Adding an unrelated declaration or copying the package elsewhere doesn't invalidate the other passes.

In a development run of a package with C, tests that need the package's C, a dependency's C, other C outside the libraries above, or the program's own executable run from the executable the C compiler links. The rest run in memory, even with `--no-cache`. What package C does without being called, as in a constructor, `atexit` or a `malloc` of its own, therefore reaches only the linked tests; with `--release` or `--sanitize`, all of them. If no selected test needs the executable, `kova test` doesn't compile or link the package's C, so it doesn't report errors there. `kova test --release` does, and `kova build` does for a program. `kova check` never compiles C sources; it reads `c.h`.

A cached result says `cached` instead of `pass`; the cached count is part of the passed total. Use `kova test --no-cache` to run every selected test without reading or writing cached passes. Release, explicit seeds, and sanitizers always run fresh, and so does every test when the environment sets a loader or allocator variable such as `LD_PRELOAD` or `MALLOC_CONF`. Failures and panics caused by resource exhaustion are never cached.

## Simulated Worlds

A `testing::World` simulates disk, network, clocks, randomness, environment, processes, signals and terminal, with tasks run in seeded turns. `sim` is read-only and `std::AnyThread`; call its methods with `.`. `testing::World.new(seed)` makes one yourself.

A fresh world: cwd `/work` (`testing::SIMULATED_CWD`); disk holds `/`, `/work` and `/tmp` before any fixtures; `PATH` is `/usr/bin:/bin` (`testing::SIMULATED_PATH`); `process::executable(io)` is `/work/program` (not on disk); `time::now(io)` starts at `testing::simulated_start()`, 2026-01-01T00:00:00Z; `cpu.parallelism()` is 3.

| Method | Effect |
|---|---|
| `sim.io()` | The world's root `std::Io`. It has no time limit |
| `sim.stdout()`, `sim.stderr()` | Copy of everything written to that stream so far |
| `sim.set_stdin(text)` | What standard input holds |
| `sim.set_env(name, value)` | Sets an environment variable |
| `sim.set_program(path, f)` | Installs an executable at `path` that runs `f: fn([]String, std::Io) u8!std::IoError` like `main` |
| `sim.set_terminal(size)` | Makes the standard streams and `/dev/tty` a terminal of that `tty::Size` |
| `sim.set_now(t)` | Sets the calendar clock only; no timer fires |
| `sim.set_parallelism(n)` | Sets `cpu.parallelism()`; 0 panics |
| `sim.signal(s)` | Requests each `std::Stop.on` that lists `s`; if none holds it, signals the target's OS ignores by default (such as `WindowChange`; on macOS also SIGIO and SIGINFO) do nothing, and other signals panic. Signals that cannot be held are refused |

- Make writable files with the ordinary `std::fs` calls. `testing::World.new(seed)` starts without test data; only the runner supplies it.
- The disk stores files sparse, as Linux file systems do: a byte written far past the end, or `set_size` far past it, costs only the 4 KiB pages written to, and the gap reads as zeros. A size past `i64.MAX` fails with `NoSpace`, as the OS's `EFBIG`.
- The turn moves only where a task reaches the world: a call that takes `io` (or a `cpu` made from it), a `sim.` method, a `std::Stop`'s `request()` and `requested()`, the drop of what an `io` opened (a file's close), a `lock`, and a block's `}`. At each the seed picks the next task, which may be the same one; a task that waits or ends gives the turn up. A call that does no I/O there, as `sim.io()` or a buffered writer's `write` that fits its buffer, may not switch. Code between two such points runs with no other task of the world in between, so a race, a signal or a kill lands only at one: a child killed while it writes records with `write_at` leaves a whole prefix of them.
- Time moves only when every task waits: the clock jumps to the next wake-up (a sleep or a deadline). Sleeps cost no real time and give exact durations. A wait nothing can end panics with `a deadlock: ...`.
- TCP and HTTP run in-memory on the world's network: `kova doc network#testing-tcp` and `kova doc http-tls#testing-handlers`.

```kova
import std
import std::process
import std::stdout
import std::testing

fn fake_git(_: []String, io: std::Io) u8!std::IoError {
    try stdout::print("git version 2.47.0\n", io)
    return 0
}

test "git runs from PATH" (sim: testing::World) {
    sim.set_program("/usr/bin/git", fake_git)
    let cmd = process::Command.new("git", ["--version"])
    let out: process::Output = try cmd.run(process::Stdin.Empty, sim.io())
    testing::expect(out.stdout == "git version 2.47.0\n")
}
```

Use the same `fs` API as production to put a file on the simulated disk. The writer is dropped at the end of the helper. Nothing is written to the host's `/tmp`.

```kova
import std
import std::fs
import std::testing

fn write_input(path: String, io: std::Io) !std::IoError {
    var file = try fs::FileWriter.open(path, fs::IfExists.Fail, io)
    try file->write("ready\n", io)
}

test "read a file written in the test" (sim: testing::World) {
    let io: std::Io = sim.io()
    let path: String = "/tmp/input.txt"
    try write_input(path, io)
    var file = try fs::FileReader.open(path, io)
    testing::expect(try file->read_all(64, io) == "ready\n")
}
```

## Seeds

- By default each test gets its seed from its name. The seed does not control real I/O or thread scheduling.
- Every test hashes with its seed, so `x.hash()` gives the same value for the same seed and input, and a test that uses a `Map` or `Set` can reuse its pass. A program outside `kova test` hashes with a seed the system gives it.
- In a simulated test the seed also decides task turn order, the bytes `std::random` gives, and `fs::mkdtemp` names. It never changes a time on the fake clock, and it never makes a call fail.
- A failed or timed-out simulated test prints its seed. `--seed=N` applies to every test and every world the runner creates (not to `testing::World.new(seed)`); try several seeds to shake out ordering bugs.

## Assertions

A failed check panics; the report names the line of the call.

| Call | Passes when | On failure shows |
|---|---|---|
| `testing::expect(c)` | `c` is true | `expect failed: ` followed by the condition as written, including `&&` or `||` |
| `testing::expect(a == b)`, or `!=`, `<`, `<=`, `>`, `>=` | the comparison holds | the condition, then each side's text and value as a literal |
| `testing::expect(r.error == want)` | `r` holds the error `want` | `null` for a value, or the other error |
| `testing::expect_near(got, want, tol)` | `got == want` or `abs(got - want) <= tol` (`f64`); a NaN fails | both values and the difference |
| `testing::expect_wire(value, json)` | `value` writes exactly `json` and reads back equal | the failed stage |

- Compare values with `expect(got == want)`: it takes whatever the operator takes, as a slice beside a `List` or an optional beside a value, and evaluates each side once. A literal side shows only in the condition:

  ```
  expect failed: entries.len() == want
    entries.len(): 1
    want:          3
  ```
- Check an error with `expect(r.error == want)`: `r.error` is `null` where `r` holds a value, so the check fails then too. With `want` an error, not a `?E` that may be null, it may read the error of a call that gives a value a line can't drop, as an `fs::Lock` or an `fs::Draft`: where the check passes, there is no value. In a test file, such a value held only for its drop, as an `fs::Lock`, may have its error compared with `null` too, `== null` or `!= null`: `expect(fs::Lock.open(path, io.within(0s)).error == null)` checks that a lock is free, and lets go of it at once.
- To check fields of a `?Record`, bind it once and use `if r == null { panic("expected a record") }`. The compiler knows the surviving value is a record; `testing::expect(r != null)` does not narrow it.
- `expect_near` panics on a negative or NaN tolerance. `expect_wire`: `kova doc json-and-serde#wire-tests`.

```kova
import std
import std::testing

enum ParseError implements std::Error, std::Equality {
    Empty,
    BadNumber,
}

fn parse_port(text: String) u16!ParseError {
    if text.len() == 0 {
        return ParseError.Empty
    }
    let port: ?u16 = u16.parse(text)
    if port == null {
        return ParseError.BadNumber
    }
    return port
}

test "parse_port" {
    testing::expect(try parse_port("8080") == 8080)
    testing::expect(parse_port("http").error == ParseError.BadNumber)
}

struct Address {
    port: u16,
}

fn parse_address(text: String) ?Address {
    let r: u16!ParseError = parse_port(text)
    if r.error != null {
        return null
    }
    return Address{ port: r }
}

test "check a field of an optional record" {
    let r: ?Address = parse_address("8080")
    if r == null {
        panic("expected an address")
    }
    testing::expect(r.port == 8080)
}
```

## Panic Tests

A panic can't be caught. A test that must panic says so after any parameter: `panics "start of message"`.

- It passes only if the test panics with a message starting with the string (the text after `panic: ` and before ` at file:line`). Returning, an error leaving, or another message fails it.
- An empty string or a `${...}` in it is `test-panics`.
- A deadlock in a simulated world is a panic too.

```kova
import std
import std::testing

test "a full channel with no receiver deadlocks" (sim: testing::World) panics "a deadlock" {
    let ch = std::Channel<u64>.new(1)
    try ch.sender.send(1, sim.io())
    try ch.sender.send(2, sim.io())
}
```

## Tests in a Browser

In a package with `targets = ["browser-wasm"]`, or with `--target=browser-wasm`, `kova test` runs the tests in a real browser on this machine, without a window. Selection, output, `replay:` line and exit status are those of any other test.

- It takes the first it finds of Chrome, Chromium, Edge and Firefox, and on macOS, where there is none of them, the WebKit that Safari is made of. `KOVA_BROWSER` names another: `chrome`, `chromium`, `edge`, `firefox`, `safari` (macOS alone), or the path of a browser. `KOVA_BROWSER=firefox kova test` tests in Firefox.
- The browser has an empty profile, deleted afterwards. On Linux and macOS, even killing `kova test` while a page runs ends the browser and removes its profile. On Windows killing the command ends the browser too, but can leave its temporary profile behind. Yours isn't touched.
- Each test has a page of its own with nothing stored, one after the other in one browser. A page that dies fails its test, and the next one gets a new browser.
- The files of the package's `web/` are there, for a `js.js` to fetch and for C to open ([A Page](platforms.md#a-page)).
- What a [`js.js`](javascript.md#calling-javascript) writes to the console is shown with what the test printed.
- An error that nobody catches, in a timer or a promise, fails the test. `alert`, `confirm` and `prompt` throw, as nobody is there to answer.
- Clocks and waits are real. A page has no `testing::World`, files, processes or environment. Code that needs no page is better kept in a module or package that lists the desktop too, where its tests take milliseconds.
- Passes aren't kept: every run runs every selected test.
- A browser that needs options of its own is started by a script, whose path `KOVA_BROWSER` is: `exec chromium --no-sandbox "$@"`. The script's name has `chrome` or `firefox` in it, for the options that Kova gives it.

## Debug Printing

`debug_print(expr)` is a built-in statement: no import, no `io`. It writes `file:line: expr = value` (value as a literal), or `file:line: text` for a string literal, to the real standard error, even in a simulated world (not to `sim.stderr()`). `kova test` shows these lines under each test, passed or failed. Every `--release` command rejects it:

```kova error[debug-print-release]
pub fn next_id(last: u32) u32 {
    debug_print(last)
    return last + 1
}
```

## Test Output

`kova test` reports on its standard output, one test after another in file and source order, each result as soon as it and those before it are known. What a test wrote shows under its line:

- A passing test shows only its `debug_print` lines. What it writes to standard output or standard error through `io` is dropped.
- A failing test shows all it wrote: its standard output, then its standard error with its `debug_print` lines in the order written, a panic's message among them, then its `replay:` command. A `panics` test that didn't panic as wanted says so first.
- A program in a simulated world writes to the world, not the report: read it with `sim.stdout()` and `sim.stderr()`. Its `debug_print` lines still show.

A test still running after 60 seconds is named on `kova`'s standard error, apart from the report: `test src/cache/lru.test.kova: "evicts the oldest" has been running for over 60 seconds`, then again at 120, 240 and each doubling. The line ends nothing and changes no result. Stop a hung run with Ctrl-C, then rerun that test alone with `--name` to look at it.

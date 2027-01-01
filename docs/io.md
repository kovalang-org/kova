---
id: io
title: Capabilities, Main, and Time
section: language
summary: std::Io and std::Cpu, main signatures, deadlines, stdout and stderr, std::time, std::IoError
aliases: [effects, capability, capabilities, std::Io, std::Cpu, io, cpu, main, argv, exit, deadline, timeout, stdout, stderr, print, println, time, clock, now, duration, instant, timestamp, sleep, random, ioerror]
section_aliases:
  ioerror: ["io#errors"]
  main: ["exit"]
---

# Capabilities, Main, and Time

- [Capabilities](#capabilities): Pass `std::Io` last for effects; use `std::Cpu` for CPU-only work.
- [Main](#main): `main` receives only the arguments and `io` it needs; it may return an exit status.
- [Deadlines](#deadlines): Narrow `io` to set a deadline or to stop a wait.
- [Standard Streams](#standard-streams): Print with `stdout::print` or read and write streams as files.
- [Time](#time): Use the monotonic clock for elapsed time and the calendar clock for dates.
- [IoError](#ioerror): I/O calls return `std::IoError`; see its variants and printed messages.

No ambient I/O and no mutable globals (`top-level-var`). Real I/O goes through an `io: std::Io` that `main`, a test or an exported function receives and passes down; a call without `io` does no real I/O. Exceptions: drops release what they own, dev builds allow `debug_print`, C and JavaScript calls can have effects of their own.

## Capabilities

| Type | Reaches | Comes from |
|---|---|---|
| `std::Io` | the world: files, network, clocks, processes, env, randomness, tasks | `main`, a test, `sim.io()` |
| `std::Cpu` | parallel tasks and channel waits, no I/O | `let cpu: std::Cpu = io.cpu()` |

Rules, each a compile error:

- At most one capability per function, as the last parameter, read-only: two `std::Io` is `second-io`, `Io` with `Cpu` or two `Cpu` is `second-capability`, a parameter after it is `parameter-order`, `mut` or `own` on it is `capability-mode`. To let a caller bound a callee's waits, pass a `std::Stop` or `std::Duration`.
- Named `io` / `io_<suffix>` (`std::Io`), `cpu` / `cpu_<suffix>` (`std::Cpu`), else `capability-name`; nothing else may take these names (`reserved-name`). A parameter a fixed signature forces on you may be `_: std::Io` (not in `main`).
- Only the whole type of a parameter or local: never a field, item, type argument, return value, `?T` or `T!E` (`capability-place`).
- `io.cpu()` only as the whole initializer of a `let`, last in a narrowing chain (`cpu-initializer`).
- An anonymous function can't read a capability (`anonymous-capability`): take it as a parameter.
- Take the least: a function that uses `io` only for `.cpu()` or channel waits takes `cpu: std::Cpu` instead (`least-authority`).

I/O is a module or resource function taking `io` last: `time::now(io)`, `f->write(bytes, io)`. A capability's own methods only narrow (`within`, `until`, `cpu`) or report (`cancelled`, `timed_out`, `cpu.parallelism()`). A file or socket works through any `Io` narrowed from the world that opened it; through another world's `Io` it panics.

Randomness: `random::fill(mut buf, io)`, `random::below(n, io)`, `random::seed(io)`, `random::token(io)` (32 hex characters). Reproducible, no `io`: `var rng = random::PredictableGenerator.new(seed)`, then `rng->next_u64()`, `rng->next_f32()` or `rng->next_f64()` (floats from 0 inclusive to 1 exclusive), `rng->below(n)`, `rng->shuffle(mut xs)`, `rng->choose(xs)`. A simulated world gives seeded bytes.

## Main

Return the program's exit status (exit code) from `main`.

- In the root module, declaring only what it reads, in this order: `fn main()`, `fn main(io: std::Io)`, `fn main(args: []String)`, `fn main(args: []String, io: std::Io)`. An unread one is `unused-parameter`; anything else is `main-signature`. No `cpu` parameter: derive it from `io`. `args[0]` is the program name.
- Returns nothing, a `u8`, `!E` or `u8!E` (else `main-result`). A returned `u8` sets the process exit code. A returned error prints as `${err}` plus a newline to stderr, unprefixed, with exit status 1. In development, an [error trace](errors.md#error-traces) can follow the message.

There is no `exit()` (`exit`): it would skip drops. To read a child's exit status, see [Processes](files-and-os.md#processes).

## Deadlines

Bound a wait by narrowing the `io` you pass, not with a timeout argument.

- `io.within(d)`: stops `d` from now (monotonic clock); calls through it fail with `std::IoError.TimedOut`.
- `io.until(stop)`: stops on a request or when a delay from `stop.after(d)` expires; calls through it fail with `std::IoError.Cancelled` (`kova doc concurrency#cancellation`). To poll for expiry, bind `let io_cutoff = io.until(cutoff)` and check `io_cutoff.cancelled()` rather than `cutoff.requested()`.
- Chains stop at the first limit reached: `io.until(shutdown).within(30s)`. You can chain several stops; see the three-stop example in `kova doc concurrency#signals`. `.cpu()` goes last: `io.within(5s).cpu()`. A `std::Cpu` narrows only by `cpu.until(stop)`; there is no `cpu.within`.
- For an idle timeout in a read loop, pass `io.within(2s)` to each `read`, so each call gets two seconds from when it starts. For one deadline across the whole loop, bind `let io_req: std::Io = io.within(5s)` before it and pass `io_req` to every read.
- Only the narrowed capability stops: the parent `io` still works for cleanup, and a file opened through `io_req` stays usable through `io`.
- A stopped capability stays stopped, so a retry loop can't swallow it. `x.timed_out()` / `x.cancelled()` say which stop came first. Channel waits obey it too (`kova doc concurrency#channels`).

```kova
import std
import std::testing
import std::time

test "a deadline stops only the narrowed io" (sim: testing::World) {
    let io: std::Io = sim.io()
    let io_short: std::Io = io.within(50ms)
    testing::expect(time::sleep(1s, io_short).error == std::IoError.TimedOut)
    testing::expect(time::sleep(1ms, io_short).error == std::IoError.TimedOut)  // stays stopped
    try time::sleep(1ms, io)
}
```

## Standard Streams

For a fixed-size field from any `std::Reader`, use `stream::read_exact(mut from, mut buf, io)`; it returns the filled buffer, null if the stream ends before the first byte, or `UnexpectedEof` if the stream ends partway through. An empty buffer succeeds without reading. See [Length-prefixed frames](network.md#length-prefixed-frames) for using it over TCP.

- `stdout::print(text, io) !std::IoError`, usually with `try`. `stderr::print(text, io)` is best effort and returns nothing (`try` on it is `no-value`). No `println` (habits fail with the fix): put `\n` in the text.
- Both are unbuffered. For many small writes wrap `fs::FileWriter.stdout(io)` in a `std::BufferedWriter` (`kova doc files-and-os#writing-files`). Call `try out->flush(io)` before waiting for a reply or mixing in `stdout::print`, which can land before bytes the writer still holds.
- As files: `fs::FileReader.stdin(io)`, `fs::FileWriter.stdout(io)`, `fs::FileWriter.stderr(io)`; dropping one leaves the stream open. No `stdin` module: `read_all(limit, io)` or `kova doc files-and-os#reading-lines`.
- On Unix a closed stdout reader (`prog | head`) ends the program silently by `SIGPIPE`, status 141.
- Tests: `sim.set_stdin`, `sim.stdout()`, `sim.stderr()` (`kova doc tests#simulated-worlds`). Printing without `io`: `kova doc tests#debug-printing`.

```kova
import std
import std::fs
import std::testing

fn write_rows(rows: []String, io: std::Io) !std::IoError {
    var out = std::BufferedWriter<fs::FileWriter>.new(fs::FileWriter.stdout(io))
    for row in rows {
        try out->write("${row}\n", io)
    }
    try (own out).finish(io)
}

test "rows" (sim: testing::World) {
    try write_rows(["a", "b"], sim.io())
    testing::expect(sim.stdout() == "a\nb\n")
}
```

## Streams in memory

When a function needs a `std::Reader`, `stream::MemoryReader.from_string(own text)` or `stream::MemoryReader.from_list(own bytes)` takes the input without copying it. For a `std::Writer`, `stream::MemoryWriter.new(limit)` collects up to `limit` bytes. A write past it returns `TooLarge` and adds nothing. `out->take_bytes()` gives the list without copying and leaves the writer empty with the same limit.

See [CSV uploads and downloads](csv-files.md#uploads-and-downloads). For a whole buffer, use `gzip::compress` directly. For lines of plain text already in a string, use `text.lines()`.

## Time

- `time::now(io) std::Timestamp`: calendar time, UTC. `time::monotonic(io) std::Instant`: steady clock, measure with it. `time::sleep(d, io) !std::IoError`. Sleeps and deadlines use the monotonic clock.
- `time::now(io) - start` is the span on the calendar clock: it jumps by whatever the clock was set by inside it (clock sync, a user, `sim.set_now`). Mixing the two clocks in one `-` or comparison is `operand-type`.
- `std::Duration`: signed nanoseconds, plain data. Literals `100ns`, `10us`, `250ms`, `5s`, `2min`, `1h`; no day unit (`1d` is `bad-literal`: write `24h`). Formats as its literal (`1500ms`); usable in a `const`; overflow panics. Multiply by an integer with `d * 2` and by a fraction with `d.scaled(1.5)`, which truncates toward zero to a whole nanosecond.

| Expression | Gives |
|---|---|
| `d + d`, `d - d`, `-d`, `d * n`, `n * d`, `d / n` (`n: i64`) | `std::Duration` |
| `d / 1ms` | `i64` count in that unit, truncated |
| `i64(n) * 1ms` | a span from a count |
| `p - p` (two points of one clock) | `std::Duration` |
| `p + d`, `p - d` | the point's type |
| comparisons on spans or on points | `bool` |

- `std::Timestamp`: years 0000 to 9999, nanoseconds; `"${t}"` is RFC 3339 UTC. `std::Timestamp.parse(text)`, `std::Timestamp.from_unix_seconds(n)` give `?std::Timestamp`; `t.unix_seconds()` (`i64`, rounded down), `t.subsecond()` (`std::Duration`).
- Calendar fields need an explicit offset: `time::DateTime.from(t, 0s)` has `year: i32`, `month`, `day`, `hour`, `minute`, `second: u8`, `nanosecond: u32`, `offset`; also `dt.weekday()`, `dt.timestamp() ?std::Timestamp`, `time::DateTime.parse(text)` (keeps the offset). No format strings: `"${dt.year:04}-${dt.month:02}"`.
- Simulated worlds: `time::monotonic` starts at 0 and the clock advances to the next wake-up when all tasks wait (`kova doc tests#simulated-worlds`).

```kova
import std
import std::testing
import std::time

test "clocks" (sim: testing::World) {
    let io: std::Io = sim.io()
    let start: std::Instant = time::monotonic(io)
    try time::sleep(90min, io)  // instant on the fake clock
    testing::expect((time::monotonic(io) - start) / 1h == 1)
    let local: ?std::Timestamp = std::Timestamp.parse("2026-03-01T12:30:00+02:00")
    testing::expect(local == std::Timestamp.parse("2026-03-01T10:30:00Z"))
}
```

## IoError

`std::IoError` is shared by streams, files, processes, timers and network calls, so `try` chains those calls without wrapping errors. Compare with `==`, test with `testing::expect(r.error == std::IoError.NotFound)`, print with `${e}`. It holds no path and no errno: wrap it in your own error to say which file failed (`kova doc errors#propagation`). Other APIs have their own errors, including `std::ChannelError`, `flags::FlagError`, `csv::ReadError` and `csv::WriteError`.

The text from `${e}` is listed below. Use the enum variant, not its message, in program logic. `${e:?}` prints the literal form instead.

| Variant | Message |
|---|---|
| `AddressInUse` | the address is already in use |
| `AlreadyExists` | the file already exists |
| `AtomicMoveUnavailable` | stage on a filesystem that supports atomic no-replace moves; don't publish into the source |
| `BadBody` | the request's value can't be written as JSON (a NaN, or not UTF-8) |
| `BadHeader` | a header cannot be sent as written |
| `BadResponse` | the peer's answer is not HTTP, ended early, or is not the JSON asked for |
| `BadUrl` | the URL can't be sent as it is written: see `http::percent_encode` |
| `Cancelled` | cancelled: the `io` it went through has stopped |
| `CertificateExpired` | the peer's certificate is expired or not yet valid: the peer must renew it, or this machine's clock is wrong |
| `CertificateUntrusted` | the peer's certificate doesn't chain to a trusted root: trust its root, if it is the program's own, or have the peer send its intermediates |
| `CertificateWrongName` | the peer's certificate is for another name: connect by a name it lists |
| `Corrupt` | the compressed data is damaged, or isn't of this format |
| `CrossDevice` | the entries are on different filesystems: use the same filesystem |
| `Device` | the device failed |
| `FetchFailed` | fetch failed: check the URL, the network and the server’s cross-origin rules |
| `IsDir` | it is a directory |
| `LineTooLong` | the line is longer than the longest the reader takes |
| `NoSpace` | no space left on the device |
| `NotDir` | a part of the path is not a directory |
| `NotEmpty` | the directory is not empty |
| `NotFound` | no such file or directory |
| `NotOpen` | the stream is not open |
| `Other` | the system call failed |
| `PermissionDenied` | permission denied |
| `RedirectFailed` | the HTTP redirect chain could not continue |
| `Refused` | the connection was refused: nothing listens at the address |
| `Reset` | the connection was reset by the peer |
| `SameDirectory` | the staging and destination directories are the same: stage in a separate directory |
| `TimedOut` | timed out: the time limit of the `io` it went through has passed |
| `TlsFailed` | the TLS connection failed: the peer requires a client certificate or renegotiation (this client supports neither), speaks neither TLS 1.3 nor 1.2, offers nothing this client does, or sent what doesn't verify |
| `TooLarge` | longer than the limit of the read |
| `UnexpectedEof` | unexpected end of file or stream |
| `UnknownHost` | no host has the name |
| `UnknownProgram` | no program of that name is on the PATH |
| `Unsupported` | the data is compressed in a way that isn't read here: nothing asked to decompress it, or it needs another format, a dictionary or too large a window |

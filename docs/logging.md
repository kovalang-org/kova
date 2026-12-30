---
id: logging
title: Logging to Standard Error
section: recipes
summary: std::log, levels, JSON and text lines, shared fields, tests and slow readers
aliases: [log, logging, logger, std::log, structured logging, slog]
---

# Logging to Standard Error

- [A logger](#a-logger): Choose the minimum level and the form in `main`.
- [Fields](#fields): See the same values in text and JSON.
- [One request](#one-request): Share an id and measure elapsed time.
- [Tests](#tests): Check the whole line in a simulated world.
- [Slow readers](#slow-readers): What can be lost.

## A logger

```kova
import std
import std::log

fn main(args: []String, io: std::Io) {
    var least = log::Level.Info
    if args.contains("-v") {
        least = log::Level.Debug
    }
    let logger = log::Logger.new(least, log::Form.Text)
    logger.debug("starting", [], io)
    run(logger, io)
}

fn run(logger: log::Logger, io: std::Io) {
    logger.info("ready", [log::field("workers", u32(4))], io)
}
```

Run with `kova run main.kova -- -v`.

`debug`, `info`, `warn` and `error` take a message, a slice of fields (`[]` for none) and `io`, in that order. They write to standard error and return nothing: no `try`, no exit, not even for `error`. Use `stdout::print` for the program's output and `stderr::print` for a plain diagnostic without a time or level.

In increasing order: `log::Level.Debug` for details, `Info` for what happened, `Warn` for trouble the program got past, `Error` for work lost. `log::Level.parse(text)` returns a `?log::Level`: `"debug"`, `"info"`, `"warn"` and `"error"` work, anything else gives null. No environment variable or global setting changes a logger.

## Fields

Keep the message fixed so you can search for it. Put changing data in `log::field(key, value)`. Here is the same event in `log::Form.Text` and `log::Form.Json`. Both use UTC with milliseconds.

```kova
import std
import std::log

fn main(io: std::Io) {
    let logger = log::Logger.new(log::Level.Info, log::Form.Text)
    let user: ?String = null
    let ms: f64 = 1.5
    let e = std::IoError.PermissionDenied
    let ids = List<u32>.from([3, 7])
    logger.warn(
        "retry",
        [
            log::field("path", "."),
            log::field("job", "save all"),
            log::field("attempt", u32(3)),
            log::field("ms", ms),
            log::field("user", user),
            log::field("error", "${e}"),
            log::field("ids", ids),
        ],
        io,
    )
}
```

```text
2026-01-01T00:00:00.000Z warn  retry  path=.  job="save all"  attempt=3  ms=1.5  user=null  error="permission denied"  ids=[3,7]
{"time":"2026-01-01T00:00:00.000Z","level":"warn","message":"retry","fields":{"path":".","job":"save all","attempt":3,"ms":1.5,"user":null,"error":"permission denied","ids":[3,7]}}
```

- `field` takes ownership of its key and keeps its value without borrowing it. A literal key needs no copy. For a borrowed key use `key.clone()`. Pass a borrowed string **value** as is. Use a typed number (`u32(3)`, `1.5` bound to an `f64`) or a variable with a known type.
- The value can be anything that implements `serde::Serialize`. `"${e}"` is a sentence for people; add a field of your own if a machine needs to tell errors apart. Prefer individual fields to a whole struct: a member added later would be logged too. Don't log credentials.
- In text, a key or string value is quoted if empty or containing whitespace, a control character, `"` or `=`. A repeated key keeps its first place and last value. A line can override a shared field. Even `"time"` is safe: application keys go under `"fields"`.
- A value over 4096 bytes in JSON becomes `"[cut]"`. Non-finite floats and serialization errors become `null`. Broken UTF-8 becomes `�`. Both forms escape line breaks and other control bytes; a message can't add a second line.

## One request

The HTTP server gives the handler and `record` the same random id (`kova doc http-tls#serving`). Use the same field name in both. `with` gives a new logger. Pass it to helpers so their lines include the id too. Arguments run even below the minimum, so put expensive work **inside** the `enabled` check.

```kova
import std
import std::http
import std::log

pub fn items(req: http::Request, logger: log::Logger, io: std::Io) http::Response!std::IoError {
    let request: log::Logger = logger.with([log::field("request", req.id)])
    request.info("started", [], io)
    let ids = List<u32>.from([3, 1])
    lookup(request, ids, io)
    return http::Response.json(200, ids)
}

fn lookup(logger: log::Logger, ids: List<u32>, io: std::Io) {
    if logger.enabled(log::Level.Debug) {
        var sorted: List<u32> = ids.clone()
        sorted[0..]->sort()
        logger.debug("lookup", [log::field("ids", sorted)], io)
    }
}

pub fn record(e: http::Exchange, logger: log::Logger, io: std::Io) {
    let ms: f64 = f64(e.elapsed / 1ns) / 1000000.0
    logger.info(
        "exchange",
        [
            log::field("request", e.id),
            log::field("status", e.status),
            log::field("ms", ms),
            log::field("fault", e.server_fault),
        ],
        io,
    )
}
```

`e.server_fault` describes a server fault, such as an unhandled error or an invalid response header. Log it here or use `http::report_faults_to_stderr` to see the cause. `e.elapsed / 1ms` drops the fraction. Divide nanoseconds by `1000000.0` for fractional milliseconds.

## Tests

In a `.test.kova` file:

```kova
import std::log
import std::testing

test "only warnings and errors" (sim: testing::World) {
    let logger = log::Logger.new(log::Level.Warn, log::Form.Text)
    logger.info("skipped", [], sim.io())
    logger.warn("retry", [log::field("path", ".")], sim.io())
    testing::expect(sim.stderr() == "2026-01-01T00:00:00.000Z warn  retry  path=.\n")
}
```

## Slow readers

Loggers in one process write whole lines in turn. Tasks can log a little out of time order: each reads the clock before waiting its turn. Other writers, including `stderr::print` and other processes, don't take turns with them. A stopped `io` still tries to write if there is room.

If a pipe fills, a call waits up to one second for room, less if `io` stops. After a failure, calls try without waiting for room until one gets through. Its line reports how many were lost (`"lost":2` at the top level in JSON, `lost=2` in text). A partial line counts as lost; the next starts on a new line. With no next line there's no report. This is not a durable audit log. A write to a disk or console can itself block.

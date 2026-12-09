//! Time and stop habits: other languages' time, stops, signals, cancellation and deadlines.

const std = @import("std");
const ast = @import("../../ast.zig");
const diag = @import("../../diag.zig");
const C = @import("../../checked.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const Os = @import("../../target.zig").Os;
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const eqlLoose = habits.eqlLoose;
const isOneOfLoose = habits.isOneOfLoose;
const isOneOf = @import("../helpers.zig").isOneOf;
const lastName = @import("../tables.zig").lastName;
const stripParens = @import("../helpers.zig").stripParens;
const TypeRow = @import("types.zig").TypeRow;
const TypeFix = @import("types.zig").TypeFix;

pub const type_rows = [_]TypeRow{
    TypeRow.byLast(&.{ "Deadline", "Timeout", "DeadlineIo", "TimeoutIo", "TimedIo" }, "a time limit is the `io` narrowed where the call it bounds is written, `io.within(d)`, and its type is never written: a function whose caller picks the limit takes `limit: std::Duration`, before the capabilities, and passes `io.within(limit)`; one its caller bounds takes `io: std::Io` alone"),
    TypeRow.byLast(&.{"GraceIo"}, "a grace period is an `io` that stops a set time after a `std::Stop` happens: `let cutoff = shutdown.after(d)`, then `io.until(cutoff)`, and its type is never written; a function takes `shutdown: std::Stop`, before the capabilities, and narrows its own `io`"),
    TypeRow.byLast(&.{ "SignalIo", "ShutdownIo", "InterruptIo", "UntilSignalIo" }, "a shutdown on a signal is a `std::Stop` that the signal requests, `let shutdown = std::Stop.on([std::Signal.Interrupt, std::Signal.Terminate], io)` in `main`, and a wait ends at it through `io.until(shutdown)`: a function takes `shutdown: std::Stop`, before the capabilities, and narrows its `io` where it waits"),
    TypeRow.byLast(&.{ "Context", "CancellationToken", "CancelToken", "CancellationContext", "StopToken", "stop_token", "AbortSignal", "AbortController" }, cancel_token_fix),
    .{ .names = &.{"Stop"}, .bare = .{ .in_module = true, .why = "a stop is `std::Stop`, a type of `std`", .action = .{ .advice = "write `std::Stop`" }, .needs_std = true } },
    .{ .names = &.{"NarrowedIo"}, .bare = .{ .in_module = true, .why = "a narrowed `io` is a `std::Io`", .action = .{ .advice = narrowed_type_fix } } },
    .{ .names = &.{"Clock"}, .std_root = TypeFix.advice(clock_capability_fix), .bare = TypeFix.advice(clock_capability_fix) },
};

pub const call_rows = [_]habits.Row{
    // Whether a deadline stopped a capability, asked of the clock.
    .{ .module = "std::time", .names = &timed_out_names, .loose = true, .handler = timedOut },
    // A call around the one a deadline bounds, as `timeout(ms, f, …)` or `time::with_timeout`.
    .{ .qualifiers = &.{ "", "time" }, .names = &deadline_names, .loose = true, .handler = deadline },
    // Reading and writing text another language's way, as Go's `time.Parse(layout, s)` and
    // Python's `datetime.strptime(s, fmt)`, `datetime.fromisoformat(s)` and
    // `time.strftime(fmt, t)`, JS's `Date.parse(s)`, Rust's `DateTime::parse_from_rfc3339(s)`;
    // before the clock's rows, which take any `time.f(…)`.
    .{ .module = "std::time", .names = &text_call_names, .loose = true, .handler = textCall },
    .{ .qualifiers = &.{ "datetime", "datetime.datetime", "Date", "DateTime", "" }, .names = &text_call_names, .loose = true, .on_types = true, .handler = textCall },
    // Go's `time.Sleep(d)`, `time.Now()` and `time.Since(start)`, Python's `time.time()`, and
    // `time::wall(io)` and its kin; after the rows above, whose texts say more of
    // `time.with_timeout(…)` than that `.` is written `::`.
    .{ .module = "std::time", .handler = clockDot },
    // Another language's read of a clock: JS's `Date.now()`, Python's `datetime.now()`, Rust's
    // `SystemTime::now()` and `Instant::now()`, Java's `Instant.now()`, C#'s `Stopwatch`.
    .{ .qualifiers = &.{ "Date", "datetime", "datetime.datetime", "SystemTime", "Instant", "performance", "System", "Stopwatch", "" }, .on_types = true, .handler = clockRead },
    // A module of signals, as Go's `signal.Notify(c, …)` or `signal::listen(io)`,
    // and Node's `process.on("SIGINT", f)`: a signal requests a `std::Stop`.
    .{ .qualifiers = &.{ "signal", "signals" }, .handler = signalModule },
    .{ .qualifiers = &.{"process"}, .names = &.{ "on", "once" }, .handler = signalModule },
    // C's `signal(SIGINT, handler)` and `sigaction(…)`: no handler runs on a signal.
    .{ .qualifiers = &.{ "", "std" }, .names = &.{ "signal", "sigaction", "on_signal", "on_signals", "signals", "notify", "listen" }, .handler = signalFn },
    // `testing::interrupt(io)` and its kin: a test sends a signal by its kind.
    .{ .module = "std::testing", .names = &signal_sends, .handler = signalSend },
    // Unsupported deadline wrappers: `std::DeadlineIo.new(d, io)` and
    // `std::DeadlineIo.after(d, io_after, io)`.
    .{ .qualifiers = &.{"DeadlineIo"}, .names = &.{ "new", "after" }, .handler = deadlineIo },
    // `std::Stop.on_signal(io)`, and any function of `std::Signal`.
    .{ .qualifiers = &.{ "Stop", "Signal" }, .on_types = true, .handler = signalType },
};

pub const method_rows = [_]habits.MethodRow{
    .{ .handler = deadlineOn, .unless_field = false },
    .{ .handler = calendarHabit },
    .{ .handler = timeHabit, .unless_field = false },
    .{ .handler = stopHabit, .unless_field = false },
    .{ .handler = signalValue },
};

pub const args_rows = [_]habits.ArgsRow{
    .{ .functions = &.{"std::Stop.on"}, .handler = stopOnHabit },
};

/// Go's `time.Sleep(d)`, `time.Now()`, `time.Since(start)` and `time.Unix(s, 0)`, Python's
/// `time.time()` and `time.monotonic()`: a function of a module is written with `::`, and
/// the clock is reached through `io` (design/effects.md, Clocks). And `time::wall(io)` and
/// its kin, the calendar's clock by another name.
fn clockDot(c: *Checker, s: Shape) habits.Error!bool {
    if (s.form == .path) return clockPath(c, s);
    if (s.form != .dot) return false;
    // The first argument that is no capability, as `d` of `time.sleep(d, io)`: `io` of
    // `time.sleep(io)` is passed already.
    var given: ?[]const u8 = null;
    var given_type: Type = .err;
    for (s.args) |a| {
        const t = try c.argAloneType(a);
        if (c.table.list.capability(t) == null and given == null) {
            given = c.source(a);
            given_type = t;
        }
    }
    const arg = given orelse "start";
    if (unixUnit(s.name)) |unit| return unixFix(c, s, try c.print("there is no `time.{s}`: a timestamp from Unix time is made by `std::Timestamp`'s own function", .{s.name}), unit);
    const message = try c.print("there is no `time.{s}`: a function of a module is written with `::`, and the clock is reached through `io`, as all I/O is", .{s.name});
    const sleep = std.ascii.eqlIgnoreCase(s.name, "sleep");
    // The clock of a point: a timestamp's is the calendar's.
    const clock: Clock = if (c.isStdType(given_type, "std::Timestamp")) .calendar else .monotonic;
    const code: ?[]const u8 = if (sleep)
        try c.print("time::sleep({s}, io)", .{given orelse "100ms"})
    else if (std.ascii.eqlIgnoreCase(s.name, "since") and given != null)
        try c.print("{s} - {s}", .{ clock.read(), arg })
    else if (std.ascii.eqlIgnoreCase(s.name, "until") and given != null)
        try c.print("{s} - {s}", .{ arg, clock.read() })
    else if (Clock.named(s.name)) |k|
        k.read()
    else
        null;
    if (code) |x| {
        try c.reportFix(s.at, "unknown-function", message, try c.callFix(.{ .start = s.e.start, .end = s.e.end, .text = x, .import = "std::time", .io = true }, if (sleep) c.stdRet("std::time", "sleep") else .void));
        return true;
    }
    const fix = if (std.ascii.eqlIgnoreCase(s.name, "since")) try c.print("`time::monotonic(io) - {s}`", .{arg}) else "`time::now(io)`, the time on the calendar, `time::monotonic(io)`, to measure a span, or `try time::sleep(d, io)`";
    try c.report(s.at, "unknown-function", message, try c.print("write {s}{s}", .{ fix, try c.file.importIt(c.arena, c.file.modules.find("std::time").?) }));
    return true;
}

/// `time::wall(io)`, `time::utc(io)`, `time::timestamp(io)`: the calendar's clock is
/// `time::now(io)`; `time::perf_counter(io)` and its kin, the monotonic clock's.
fn clockPath(c: *Checker, s: Shape) habits.Error!bool {
    const k: Clock = if (isOneOfLoose(s.name, &.{ "wall", "walltime", "utc", "utcnow", "nowutc", "timestamp", "calendar", "realtime", "system", "systemtime", "today" }))
        .calendar
    else if (isOneOfLoose(s.name, &.{ "instant", "perfcounter", "mono", "monotime", "monotonicnow", "steady", "stopwatch" }))
        .monotonic
    else
        return false;
    for (s.args) |a| try c.argAlone(a);
    try c.reportFix(s.name_at, "unknown-function", try c.print("`std::time` has no function `{s}`: {s}", .{ s.name, k.why() }), try c.callFix(.{ .start = s.e.start, .end = s.e.end, .text = k.read(), .import = "std::time", .io = true }, .void));
    return true;
}

/// Another language's read of a clock, as JS's `Date.now()`, Python's `datetime.now()` and
/// `perf_counter()`, Rust's `SystemTime::now()` and `Instant::now()`, Java's `Instant.now()`
/// and `System.nanoTime()`, C#'s `Stopwatch.StartNew()`: `time::now(io)` or
/// `time::monotonic(io)`, by the clock it reads (design/effects.md, Clocks);
/// and Python's `datetime.fromtimestamp(s)`, a timestamp from Unix seconds.
fn clockRead(c: *Checker, s: Shape) habits.Error!bool {
    const q = s.qualifier;
    const last = lastName(q);
    const k: Clock = blk: {
        if (q.len == 0) {
            if (isOneOfLoose(s.name, &.{ "perfcounter", "perfcounterns" })) break :blk .monotonic;
            return false;
        }
        if (isOneOf(last, &.{ "datetime", "datetime.datetime" })) {
            if (isOneOfLoose(s.name, &.{ "fromtimestamp", "utcfromtimestamp" })) {
                return unixFix(c, s, try c.print("there is no `{s}`: a timestamp from Unix time is made by `std::Timestamp`'s own function", .{try s.what(c)}), .seconds);
            }
            if (isOneOfLoose(s.name, &.{ "now", "utcnow", "today" })) break :blk .calendar;
            return false;
        }
        if (std.mem.eql(u8, last, "Stopwatch")) break :blk .monotonic;
        if (std.mem.eql(u8, last, "System")) {
            if (eqlLoose(s.name, "nanotime")) break :blk .monotonic;
            if (eqlLoose(s.name, "currenttimemillis")) break :blk .calendar;
            return false;
        }
        if (!eqlLoose(s.name, "now")) return false;
        // Rust's `Instant::now()` reads the monotonic clock, Java's `Instant.now()` the
        // calendar; `std::Instant.now()` is `std`'s type's (`timeHabit`).
        if (std.mem.eql(u8, last, "Instant")) {
            if (std.mem.eql(u8, q, "std::Instant")) return false;
            break :blk if (s.form == .path) .monotonic else .calendar;
        }
        if (std.mem.eql(u8, last, "performance")) break :blk .monotonic;
        break :blk .calendar;
    };
    for (s.args) |a| try c.argAlone(a);
    try c.reportFix(s.at, "unknown-function", try c.print("there is no `{s}`: {s}", .{ try s.what(c), k.why() }), try c.callFix(.{ .start = s.e.start, .end = s.e.end, .text = k.read(), .import = "std::time", .io = true }, .void));
    return true;
}

/// The two clocks (design/effects.md, Clocks): the calendar's, read by `time::now(io)`, a
/// `std::Timestamp`, and the monotonic one, `time::monotonic(io)`, a `std::Instant`.
const Clock = enum {
    calendar,
    monotonic,

    fn read(k: Clock) []const u8 {
        return if (k == .calendar) "time::now(io)" else "time::monotonic(io)";
    }

    fn why(k: Clock) []const u8 {
        return if (k == .calendar) "the time on the calendar is `time::now(io)`, a `std::Timestamp`, read through `io`, as all I/O is" else "a span is measured on the monotonic clock, `time::monotonic(io)`, a `std::Instant`, read through `io`, as all I/O is";
    }

    /// The clock a function of a `time` module named `name` reads, as Go's `time.Now()`
    /// and Python's `time.time()` and `time.monotonic()`.
    fn named(name: []const u8) ?Clock {
        if (isOneOfLoose(name, &.{ "now", "time", "timens", "utcnow", "wall" })) return .calendar;
        if (isOneOfLoose(name, &.{ "monotonic", "monotonicns", "perfcounter", "perfcounterns" })) return .monotonic;
        return null;
    }
};

/// What the clock check knows of a local (see `calendarElapsed`).
pub const LocalState = struct {
    /// Of a `let` bound to `time::now(…)`: each span measured from it on the calendar
    /// clock checked in the body, `time::now(…) - it` or `it - time::now(…)`.
    elapsed: []const Elapsed = &.{},
};

/// A span measured from a local on the calendar clock: where its `-` is, the span of the
/// whole subtraction, and in it the offsets of the `now` of `time::now(…)` and of the
/// local's name.
const Elapsed = struct { op: u32, start: u32, end: u32, now: u32, name: u32 };

/// Notes `e`, `l - r`, two `std::Timestamp`s, `lhs` and `rhs` checked, where one side is
/// `time::now(…)` and the other a `let` of the body bound to `time::now(…)`: Go's habit of
/// measuring a span with `time.Now()` (design/effects.md, Clocks). Its error waits for the
/// end of the body (`calendarElapsed`), which knows the local's every use.
pub fn calendarSpan(c: *Checker, e: *const ast.Expr, op_start: u32, l: *const ast.Expr, r: *const ast.Expr, lhs: *const C.Expr, rhs: *const C.Expr) !void {
    const sides = [2]*const ast.Expr{ l, r };
    const checked = [2]*const C.Expr{ lhs, rhs };
    for (0..2) |k| {
        const now = nowCall(c, sides[k], checked[k]) orelse continue;
        const x = sides[1 - k].stripParens();
        if (x.kind != .name) continue;
        const i = c.findLocal(c.source(x)) orelse continue;
        const local = &c.locals.items[i];
        // A start from another body, a parameter or a capture, isn't known to be one.
        if (local.mutable or local.param or local.anon.capture) continue;
        const b = local.bound orelse continue;
        _ = nowCall(c, b.decl.value orelse continue, b.value) orelse continue;
        local.clock.elapsed = try std.mem.concat(c.arena, Elapsed, &.{ local.clock.elapsed, &.{.{ .op = op_start, .start = e.start, .end = e.end, .now = now, .name = x.start }} });
        return;
    }
}

/// Of `e`, checked `v`: where `time::now(…)`, the calendar's clock read, writes `now`.
fn nowCall(c: *Checker, e: *const ast.Expr, v: *const C.Expr) ?u32 {
    const x = e.stripParens();
    if (x.kind != .path_call or v.kind != .call or v.kind.call.through != null) return null;
    if (v.kind.call.func != c.stdFn("std::time", "now") orelse return null) return null;
    return x.kind.path_call.name.start;
}

/// Reports each span `calendarSpan` noted, once the body is checked: a span measured on
/// the calendar clock, which jumps when it is set, so the span may be wrong or negative.
/// Where every use of the start is such a span, the fix reads the monotonic clock at both
/// ends; else the start is a moment the body needs too, and the fix reads one more.
pub fn calendarElapsed(c: *Checker) !void {
    for (c.locals.items) |l| {
        if (l.clock.elapsed.len == 0 or l.anon.capture) continue;
        const decl = l.bound.?.decl;
        const read = decl.value.?.stripParens();
        const line = c.src.lineCol(decl.start).line;
        var pieces: std.ArrayList(diag.Piece) = .empty;
        try pieces.append(c.arena, rename(read.kind.path_call.name.start));
        if (decl.type_name) |t| try pieces.append(c.arena, .{ .start = t.start, .end = t.start + @as(u32, @intCast(t.text.len)), .text = "std::Instant" });
        for (l.clock.elapsed) |x| try pieces.append(c.arena, rename(x.now));
        const monotonic = try edited(c, read.start, read.end, pieces.items);
        const exact = l.reads == l.clock.elapsed.len and l.writes == 0 and l.moves == 0;
        for (l.clock.elapsed) |x| {
            const written = c.src.text[x.start..x.end];
            const message = try c.print("`{s}` measures a span on the calendar clock, which jumps when it is set, by clock sync or by hand, so the span may be wrong or negative: `{s}` is read from `time::now` on line {d}", .{ written, l.name, line });
            if (exact) {
                // The edit reads the monotonic clock at every end: the fix names each.
                var others: std.ArrayList(u8) = .empty;
                for (l.clock.elapsed) |y| if (y.op != x.op) try others.print(c.arena, ", `{s}` on line {d}", .{ try edited(c, y.start, y.end, pieces.items), c.src.lineCol(y.op).line });
                const fix = try c.print("measure with the monotonic clock: write `{s}`{s}, and `{s}` on line {d}", .{ try edited(c, x.start, x.end, pieces.items), others.items, try edited(c, decl.start, l.decl_end, pieces.items), line });
                try c.reportFix(x.op, "calendar-elapsed", message, .{ .text = fix, .edit = pieces.items });
            } else {
                // A name no local of the body has, so the line the fix adds shadows none.
                const timer = for (c.locals.items) |o| {
                    if (std.mem.eql(u8, o.name, "timer")) break "stopwatch";
                } else "timer";
                const measured = try edited(c, x.start, x.end, &.{ rename(x.now), .{ .start = x.name, .end = x.name + @as(u32, @intCast(l.name.len)), .text = timer } });
                try c.report(x.op, "calendar-elapsed", message, try c.print("measure with the monotonic clock: `{s}` is used as a moment too, so keep it, read `let {s} = {s}` beside it on line {d}, and write `{s}`", .{ l.name, timer, monotonic, line, measured }));
            }
        }
    }
}

/// The piece of an edit that writes `monotonic` in place of the `now` at `at`.
fn rename(at: u32) diag.Piece {
    return .{ .start = at, .end = at + 3, .text = "monotonic" };
}

/// The source from `start` to `end` with the pieces of `edit` inside it applied.
fn edited(c: *Checker, start: u32, end: u32, edit: []const diag.Piece) ![]const u8 {
    var inside: std.ArrayList(diag.Piece) = .empty;
    for (edit) |p| if (p.start >= start and p.end <= end) try inside.append(c.arena, .{ .start = p.start - start, .end = p.end - start, .text = p.text });
    return diag.applyEdit(c.arena, c.src.text[start..end], inside.items);
}

/// The unit of Unix time a function named `name` counts, as Go's `time.Unix(s, ns)` and
/// `time.UnixMilli(ms)`; null for another name.
const UnixUnit = enum {
    seconds,
    millis,
    micros,
    nanos,

    /// The count of the unit in a second, and the span literal of one.
    fn per(u: UnixUnit) [2][]const u8 {
        return switch (u) {
            .seconds => .{ "1", "1s" },
            .millis => .{ "1000", "1ms" },
            .micros => .{ "1000000", "1us" },
            .nanos => .{ "1000000000", "1ns" },
        };
    }
};

fn unixUnit(name: []const u8) ?UnixUnit {
    if (isOneOfLoose(name, &.{ "unix", "fromunix" })) return .seconds;
    if (isOneOfLoose(name, &.{ "unixmilli", "unixmillis" })) return .millis;
    if (isOneOfLoose(name, &.{ "unixmicro", "unixmicros" })) return .micros;
    if (isOneOfLoose(name, &.{ "unixnano", "unixnanos" })) return .nanos;
    return null;
}

/// Reports `s`, a timestamp made from a count of `unit` since 1970 another language's way,
/// as Go's `time.Unix(s, ns)`: `std::Timestamp.from_unix_seconds(s)`, an edit where it
/// takes all that was given, as `time.Unix(s, 0)`.
fn unixFix(c: *Checker, s: Shape, message: []const u8, unit: UnixUnit) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    const n = if (s.args.len > 0) c.source(s.args[0]) else "n";
    const simple = s.args.len > 0 and (s.args[0].kind == .name or s.args[0].kind == .int);
    const counted = if (simple) n else try c.print("({s})", .{n});
    const range = "null outside years 0 to 9999";
    if (unit == .seconds) {
        const exact = s.args.len == 1 or (s.args.len == 2 and std.mem.eql(u8, c.source(s.args[1]), "0"));
        const edit: Checker.Edit = .{ .start = s.e.start, .end = s.e.end, .text = try c.print("std::Timestamp.from_unix_seconds({s})", .{n}), .import = "std" };
        if (exact) {
            try c.reportEdit(s.at, "unknown-function", message, edit);
        } else {
            const ns = if (s.args.len > 1) c.source(s.args[1]) else "ns";
            try c.report(s.at, "unknown-function", message, try c.print("write `std::Timestamp.from_unix_seconds({s})`, {s}, then add the nanoseconds to it, `+ i64({s}) * 1ns`", .{ n, range, ns }));
        }
        return true;
    }
    const per = unit.per();
    try c.report(s.at, "unknown-function", message, try c.print("write `std::Timestamp.from_unix_seconds({s} / {s})`, {s}, then add the rest to it, `+ ({s} % {s}) * {s}`", .{ counted, per[0], range, counted, per[0], per[1] }));
    return true;
}

fn timedOut(c: *Checker, s: Shape) habits.Error!bool {
    const a = try c.argsAlone(s.args);
    try c.reportEdit(s.missingAt(), "unknown-function", try c.print("{s}: whether a time limit stopped a capability is asked of the capability, as whether a cancel did is", .{try s.missing(c)}), .{ .start = s.e.start, .end = s.e.end, .text = try c.print("{s}.timed_out()", .{if (a.texts.len > 0) a.texts[0] else "io"}), .io = a.texts.len == 0 });
    return true;
}

fn deadline(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    try c.reportFix(s.missingAt(), "unknown-function", try c.print("{s}: a time limit is the `io` narrowed, `io.within(d)`, written in the call it bounds, so the call shows it", .{try s.missing(c)}), try deadlineFix(c, s.e, s.args, null, null));
    return true;
}

fn signalModule(c: *Checker, s: Shape) habits.Error!bool {
    try signalArgsAlone(c, s.args);
    if (s.form == .path and s.module != null)
        try c.report(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), signal_why }), try stopOnFix(c, null, s.args))
    else if (s.form == .path)
        try c.report(s.at, "unknown-module", try c.print("there is no module `{s}`: {s}", .{ s.qualifier, signal_why }), try stopOnFix(c, null, s.args))
    else
        try c.report(s.at, "unknown-function", try c.print("there is no `{s}`: {s}", .{ try s.what(c), signal_why }), try stopOnFix(c, null, s.args));
    return true;
}

/// Recognizes a bare `std::Stop.on` spelling.
fn signalFn(c: *Checker, s: Shape) habits.Error!bool {
    if (!isSignalFn(c, s.name, s.args)) return false;
    if (s.form == .bare and s.args.len > 0 and std.mem.startsWith(u8, c.source(s.args[0]), "std::Signal.")) return false;
    try signalArgsAlone(c, s.args);
    try c.report(s.missingAt(), "unknown-function", try c.print("{s}: {s}", .{ try s.missing(c), signal_why }), try stopOnFix(c, null, s.args));
    return true;
}

fn signalSend(c: *Checker, s: Shape) habits.Error!bool {
    const kind = signalOf(s.name).?;
    const a = try c.argsAlone(s.args);
    const why = try c.print("{s}: a test sends a simulated world a signal with `sim.signal(kind)`, the kind a `std::Signal`", .{try s.missing(c)});
    const n = a.texts.len;
    if (n == 1 and c.table.list.isTestingWorld(a.types[0])) {
        try c.reportEdit(s.missingAt(), "unknown-function", why, .{ .start = s.e.start, .end = s.e.end, .text = try c.print("{s}.signal(std::Signal.{s})", .{ a.texts[0], kind }), .import = "std" });
    } else try c.report(s.missingAt(), "unknown-function", why, try c.print("call `sim.signal(std::Signal.{s})` on the test's world, declared as `sim: testing::World`", .{kind}));
    return true;
}

fn deadlineIo(c: *Checker, s: Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    for (s.args) |a| try c.argAlone(a);
    const d = if (s.args.len > 0) c.source(s.args[0]) else "d";
    if (std.mem.eql(u8, s.name, "new")) {
        const io = if (s.args.len > 1) c.source(s.args[1]) else "io";
        try c.report(s.at, "unknown-type", try c.print("there is no type `{s}`: a time limit is the `io` narrowed, `io.within(d)`, written in the call it bounds", .{s.qualifier}), try c.print("write `{s}.within({s})` in the call it bounds; for several calls under one limit, `let io_timed = {s}.within({s})` above them", .{ io, d, io, d }));
    } else {
        const io = if (s.args.len > 2) c.source(s.args[2]) else "io";
        const after = if (s.args.len > 1) c.source(s.args[1]) else "io_after";
        try c.report(s.at, "unknown-type", try c.print("there is no type `{s}`: a grace period is an `io` that stops a set time after a `std::Stop` happens", .{s.qualifier}), try c.print("take `shutdown: std::Stop` where `{s}` was, before the capabilities, then `let cutoff = shutdown.after({s})` and `let io_x = {s}.until(cutoff)`, and pass `io_x` to the calls it ends", .{ after, d, io }));
    }
    return true;
}

fn signalType(c: *Checker, s: Shape) habits.Error!bool {
    return signalTypeHabit(c, s.e, s.name_at, s.qualifier, s.name, s.args);
}

/// A time limit made by a function of a type of `std`, as `std::Io.with_deadline(io, ms)`,
/// or set on a resource of `std`, as Go's `conn.SetDeadline(t)`.
fn deadlineOn(c: *Checker, m: habits.Method) habits.Error!bool {
    const info = c.table.types()[m.s];
    if (c.src.in_std or !isDeadlineHabit(m.name.text) or !info.src.in_std) return false;
    for (m.args) |a| try c.argAlone(a);
    if (m.on_type)
        try c.reportFix(m.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: a time limit is the `io` narrowed, `io.within(d)`, written in the call it bounds", .{ try c.named(info), m.name.text }), try deadlineFix(c, m.e, m.args, null, null))
    else
        try c.reportFix(m.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: a time limit is no setting of a resource but the `io` narrowed, `io.within(d)`, written in the calls it bounds", .{ try c.named(info), m.name.text }), try deadlineFix(c, m.e, m.args, null, c.source(m.object)));
    return true;
}

/// `std::Signal.Interrupt.notify(io)` or a misspelling of `s.number()`.
fn signalValue(c: *Checker, m: habits.Method) habits.Error!bool {
    const info = c.table.types()[m.s];
    if (m.on_type or !info.src.in_std or c.src.in_std or !std.mem.eql(u8, info.name, "std::Signal")) return false;
    if (m.args.len == 0 and std.mem.indexOf(u8, m.name.text, "number") != null) {
        const message = try c.print("`std::Signal` has no function `{s}`", .{m.name.text});
        try c.report(m.name.start, "unknown-function", message, "use `s.number()` for the OS signal number as a `u8`; widen it explicitly if needed, as in `u32(s.number())`");
        return true;
    }
    try c.report(m.name.start, "unknown-function", try c.print("`std::Signal` has no function `{s}`: it only names a signal, which a `std::Stop.on` lists; {s}", .{ m.name.text, signal_why }), try stopOnFix(c, null, &.{}));
    return true;
}

/// The fix for Rust's `UNIX_EPOCH`, from which Unix time is counted.
pub const unix_epoch_fix = "Unix time is a timestamp's own: `std::Timestamp.from_unix_seconds(n)` makes one from its seconds, and `t.unix_seconds()` gives them back";

/// The fix for a clock taken as a capability, as Zig's `std.time.Timer` or a `Clock`
/// interface: time comes through `io` (design/effects.md, Effects).
const clock_capability_fix = "the clock is no capability of its own: time comes through `io`, as all I/O does, `time::now(io)`, `time::monotonic(io)` and `time::sleep(d, io)` (`import std::time`), so take `io: std::Io`";

/// Why another language's signal handling is no form here (design/concurrency.md, Signals).
pub const signal_why = "a signal requests a `std::Stop` that lists it, and only the waits joined to that stop end; no handler runs, and nothing listens for signals";

/// A variant of `std::Signal` but `Other`: its name and its C name, as `std/signal.kova`'s
/// `names` gives them, its numbers on Linux and on macOS, as each OS's `<signal.h>` has them
/// (the runtime's `os/posix/signal.h` reads them from the C library at run time), and why
/// `std::Stop.on` refuses it, in the words of its `why_refused`; null for one it holds.
const Signal = struct {
    variant: []const u8,
    c: []const u8,
    linux: u8,
    macos: u8,
    refused: ?[]const u8 = null,

    /// Whether `os` numbers it `n`; never on Windows, which numbers none of `std::Signal`'s yet.
    fn numbered(s: Signal, os: Os, n: anytype) bool {
        return switch (os) {
            .linux => s.linux == n,
            .macos => s.macos == n,
            .windows => false,
        };
    }
};

/// The highest number of a signal `std::Stop.on` can list on `os`, as the runtime's
/// `kova_os_signal_last` gives it: the C library's `NSIG - 1`, at most 64; null on Windows.
fn lastSignal(os: Os) ?u8 {
    return switch (os) {
        .linux => 64,
        .macos => 31,
        .windows => null,
    };
}

const no_hold_kill = "no process can hold it, and the OS ends the process at it without asking";
const no_hold_pause = "no process can hold it, and the OS pauses the process at it without asking";
const no_signal = "0 is no signal, which `kill(pid, 0)` sends to ask only whether a process is there";
/// The words of a number past `lastSignal`, which it ends, as `std/signal.kova` writes them.
const past_last = "the OS numbers its signals 1 to ";
const fault = "it is a fault, which the failing line raises and can't go on past, so start-up owns it and the process ends there";

/// Every variant of `std::Signal` but `Other`, in the order of its declaration.
const signals = [_]Signal{
    .{ .variant = "Interrupt", .c = "SIGINT", .linux = 2, .macos = 2 },
    .{ .variant = "Terminate", .c = "SIGTERM", .linux = 15, .macos = 15 },
    .{ .variant = "Hangup", .c = "SIGHUP", .linux = 1, .macos = 1 },
    .{ .variant = "Quit", .c = "SIGQUIT", .linux = 3, .macos = 3 },
    .{ .variant = "Kill", .c = "SIGKILL", .linux = 9, .macos = 9, .refused = no_hold_kill },
    .{ .variant = "Abort", .c = "SIGABRT", .linux = 6, .macos = 6 },
    .{ .variant = "Alarm", .c = "SIGALRM", .linux = 14, .macos = 14 },
    .{ .variant = "BrokenPipe", .c = "SIGPIPE", .linux = 13, .macos = 13, .refused = "start-up owns it and ignores it, so a write that nothing reads fails as the write's own error" },
    .{ .variant = "User1", .c = "SIGUSR1", .linux = 10, .macos = 30 },
    .{ .variant = "User2", .c = "SIGUSR2", .linux = 12, .macos = 31 },
    .{ .variant = "Pause", .c = "SIGSTOP", .linux = 19, .macos = 17, .refused = no_hold_pause },
    .{ .variant = "Suspend", .c = "SIGTSTP", .linux = 20, .macos = 18 },
    .{ .variant = "Continue", .c = "SIGCONT", .linux = 18, .macos = 19, .refused = "it only makes a paused process go on, which the OS does before the program sees it, and asks nothing to end" },
    .{ .variant = "WindowChange", .c = "SIGWINCH", .linux = 28, .macos = 28 },
    .{ .variant = "SegmentationFault", .c = "SIGSEGV", .linux = 11, .macos = 11, .refused = fault },
    .{ .variant = "BusError", .c = "SIGBUS", .linux = 7, .macos = 10, .refused = fault },
    .{ .variant = "Arithmetic", .c = "SIGFPE", .linux = 8, .macos = 8, .refused = fault },
    .{ .variant = "IllegalInstruction", .c = "SIGILL", .linux = 4, .macos = 4, .refused = fault },
};

test "the checker's signals are std's and the runtime's: names, places, Linux's numbers and the words of a refusal" {
    const text = @embedFile("std/signal.kova");
    var buf: [200]u8 = undefined;
    // In the declaration's order: `refusalOf` reads a variant's index into `signals`.
    var at = std.mem.indexOf(u8, text, "pub enum Signal").?;
    for (signals) |s| {
        at = std.mem.indexOfPos(u8, text, at, try std.fmt.bufPrint(&buf, "\n    {s},\n", .{s.variant})) orelse return error.TestUnexpectedResult;
    }
    for (signals, 0..) |s, place| {
        const row = try std.fmt.bufPrint(&buf, "Names{{ variant: \"{s}\", c: \"{s}\", place: {d} }}", .{ s.variant, s.c, place });
        try std.testing.expect(std.mem.indexOf(u8, text, row) != null);
        if (s.refused) |why| try std.testing.expect(std.mem.indexOf(u8, text, why) != null);
    }
    try std.testing.expect(std.mem.indexOf(u8, text, no_signal) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, past_last ++ "${last}") != null);
    // Linux's numbers are those Zig's own Linux table has, the same on x86-64 and arm64.
    // host: Zig picks that table by the host's processor, and every processor Kova runs on has these.
    inline for (signals) |s| try std.testing.expectEqual(s.linux, @backingInt(@field(std.os.linux.SIG, s.c["SIG".len..])));
    // The runtime's table of numbers lists the C names in the same order.
    const c = @embedFile("runtime/os/posix/signal.h");
    const start = std.mem.indexOf(u8, c, "kova_signal_numbers[] = {").?;
    var names = std.mem.tokenizeAny(u8, c[start + "kova_signal_numbers[] = {".len .. std.mem.indexOfPos(u8, c, start, "};").?], ", \n");
    for (signals) |s| try std.testing.expectEqualStrings(s.c, names.next() orelse return error.TestUnexpectedResult);
    try std.testing.expect(names.next() == null);
}

/// The `std::Signal` variant that `text`, an argument, names in another language, as C's
/// `SIGINT`, Go's `os.Interrupt` and `syscall.SIGTERM` or Node's `"SIGHUP"`, or here; null
/// for any other.
pub fn signalNamed(text: []const u8) ?[]const u8 {
    const x = std.mem.trim(u8, lastName(text), "\"");
    const last = x[if (std.mem.lastIndexOfScalar(u8, x, '.')) |k| k + 1 else 0..];
    for (signals) |s| if (std.mem.eql(u8, last, s.c) or std.mem.eql(u8, last, s.variant)) return s.variant;
    // C's other name of `SIGABRT`.
    if (std.mem.eql(u8, last, "SIGIOT")) return "Abort";
    return null;
}

/// Whether `std::Stop.on` holds the variant named `variant`.
fn holdable(variant: []const u8) bool {
    for (signals) |s| if (std.mem.eql(u8, s.variant, variant)) return s.refused == null;
    return false;
}

/// Reports each signal written in a call of `std::Stop.on` or `sim.signal`, as
/// `[std::Signal.Kill]`, that `std::Stop.on` can't hold: one no process can hold, one
/// start-up owns, `Continue`, and an `Other` of no signal or of one of those
/// (design/concurrency.md, Signals). The call would panic every time it runs, in the words
/// of `std/signal.kova`'s `refusal`. `args` are those written, `out` the same checked.
pub fn refusedSignals(c: *Checker, name: []const u8, args: []const *ast.Expr, out: []const *C.Expr) !void {
    if (c.src.in_std) return;
    const stop = std.mem.eql(u8, name, "std::Stop.on");
    if (stop) {
        if (args.len != 2) return;
    } else if (args.len != 1 or !std.mem.eql(u8, name, "testing::World.signal")) return;
    const t = c.table.stdType("std::Signal") orelse return;
    const written = stripParens(args[0]);
    var v = out[0];
    if (v.kind == .array_slice) v = v.kind.array_slice;
    const items: []const *ast.Expr = if (stop) (if (written.kind == .array_lit) written.kind.array_lit else return) else args[0..1];
    // `on` borrows the literal, and only reads it.
    const values: []const *C.Expr = if (stop) switch (v.kind) {
        .array_lit, .borrowed_items => |xs| xs,
        else => return,
    } else out[0..1];
    if (items.len != values.len) return;
    // The list with only the signals `on` holds, the fix where it holds one.
    var kept: std.ArrayList(u8) = .empty;
    for (items, values) |item, x| if (try refusalOf(c, t, x) == null) {
        try kept.print(c.arena, "{s}{s}", .{ if (kept.items.len > 0) ", " else "", c.source(item) });
    };
    for (items, values) |item, x| {
        const r = try refusalOf(c, t, x) orelse continue;
        const what = try c.print("`{s}` ({s})", .{ c.source(item), r.c });
        if (!stop) {
            try c.report(item.start, "signal-refused", try c.print("`sim.signal` sends what a `std::Stop.on` holds, and it can't hold {s}: {s}", .{ what, r.why }), "send a signal a `std::Stop.on` of the test lists, as `sim.signal(std::Signal.Terminate)` for `kill`'s");
            continue;
        }
        const message = try c.print("`std::Stop.on` can't hold {s}: {s}", .{ what, r.why });
        if (kept.items.len == 0) {
            try c.report(item.start, "signal-refused", message, "list the signals the stop is for, as `std::Stop.on([std::Signal.Interrupt, std::Signal.Terminate], io)` for Ctrl-C's and `kill`'s");
            continue;
        }
        try c.reportEdit(item.start, "signal-refused", message, .{ .start = written.start, .end = written.end, .text = try c.print("[{s}]", .{kept.items}), .note = ", the signals it holds" });
    }
}

const Refusal = struct { c: []const u8, why: []const u8 };

/// Why `std::Stop.on` can't hold `x`, a checked `std::Signal` (type `t`) written as a
/// variant, with the C name of the signal it is, by the numbers of the target's OS; null for
/// one it holds, and for any value not written so.
fn refusalOf(c: *Checker, t: u32, x: *const C.Expr) !?Refusal {
    if (x.type.namedIndex() != t or x.kind != .variant) return null;
    const index = x.kind.variant.index;
    if (index < signals.len) {
        const s = signals[index];
        return if (s.refused) |why| .{ .c = s.c, .why = why } else null;
    }
    // `Other{ number: n }`: the signal numbered `n`.
    const fields = x.kind.variant.fields;
    if (fields.len != 1 or fields[0].kind != .int) return null;
    const n = fields[0].kind.int;
    if (n == 0) return .{ .c = "signal 0", .why = no_signal };
    const os = c.table.list.target.os;
    const last = lastSignal(os) orelse return null;
    if (n > last) return .{ .c = try c.print("signal {d}", .{n}), .why = try c.print("{s}{d}", .{ past_last, last }) };
    for (signals) |s| if (s.numbered(os, n)) return if (s.refused) |why| .{ .c = s.c, .why = why } else null;
    return null;
}

/// The functions of `testing` another language sends a signal with (see `signalOf`).
const signal_sends = [_][]const u8{ "interrupt", "send_interrupt", "sigint", "ctrl_c", "terminate", "send_terminate", "sigterm", "kill", "hangup", "send_hangup", "sighup", "send_signal", "raise", "raise_signal", "deliver_signal" };

/// The `std::Signal` a function of `testing` named for one sends, as `testing::interrupt(io)`.
fn signalOf(name: []const u8) ?[]const u8 {
    if (isOneOf(name, &.{ "interrupt", "send_interrupt", "sigint", "ctrl_c" })) return "Interrupt";
    if (isOneOf(name, &.{ "terminate", "send_terminate", "sigterm", "kill" })) return "Terminate";
    if (isOneOf(name, &.{ "hangup", "send_hangup", "sighup" })) return "Hangup";
    if (isOneOf(name, &.{ "send_signal", "raise", "raise_signal", "deliver_signal" })) return "Terminate";
    return null;
}

/// The fix for the type of a narrowed `io` written outside a local's type, or bare.
const narrowed_type_fix = "a narrowed `io`, `io.within(d)` or `io.until(stop)`, is written in the call it bounds, or bound to a local, as in `let io_timed: std::Io = io.within(d)`, and a function takes `io: std::Io`, with a `std::Duration` or a `std::Stop` before it for what its caller picks";

/// The fix for a cancel token or a context taken as a parameter.
const cancel_token_fix = "a task stops through its capability, which its block stops, so nothing is passed beside it: remove the parameter, ask `io.cancelled()` (or `cpu.cancelled()`) whether it has stopped, and cancel tasks by leaving their `taskgroup` block, as with a `return`; where a caller picks when a wait ends, take a `std::Stop`, before the capabilities, and wait through `io.until(stop)`";

/// The fix for a cancel by hand, on a block or a capability: leaving the block cancels
/// (design/concurrency.md, Cancellation).
pub const leave_fix = "to cancel a block's tasks, leave it: a `return`, a `try` or a `break` between the `spawn` and the `}` cancels the tasks still at work, and the `}` waits for them to end";

/// Reports `m`, a call of a function `std::Duration`, `std::Instant` or `std::Timestamp`
/// doesn't have, when its spelling matches a method habit: `std::Duration.ms(n)`, `d.to_ms()`, `a.plus(b)`, `a.since(b)`, Rust's
/// `d.as_millis()` and `start.elapsed()`, Go's `d.Milliseconds()`, `t.Before(u)`, `t.Unix()`
/// and `t.IsZero()` (design/effects.md, Clocks). Returns whether it did;
/// its arguments are checked alone then.
fn timeHabit(c: *Checker, m: habits.Method) habits.Error!bool {
    if (c.src.in_std) return false;
    const s = m.s;
    const span = c.isStdType(Type.ofNamed(s), "std::Duration");
    const stamp = c.isStdType(Type.ofNamed(s), "std::Timestamp");
    if (!span and !c.isPoint(Type.ofNamed(s))) return false;
    if (stamp and try stampHabit(c, m)) return true;
    const name = m.name.text;
    const x = c.source(m.object);
    const arg = if (m.args.len > 0) c.source(m.args[0]) else "b";
    const UnitWords = struct { unit: []const u8, words: []const []const u8 };
    const units = [_]UnitWords{
        .{ .unit = "h", .words = &.{ "h", "hour", "hours", "fromhours", "ofhours" } },
        .{ .unit = "min", .words = &.{ "min", "m", "mins", "minute", "minutes", "frommins", "fromminutes", "ofminutes" } },
        .{ .unit = "s", .words = &.{ "s", "sec", "secs", "second", "seconds", "fromsecs", "fromseconds", "ofseconds" } },
        .{ .unit = "ms", .words = &.{ "ms", "milli", "millis", "millisecond", "milliseconds", "frommillis", "frommilliseconds", "ofmillis" } },
        .{ .unit = "us", .words = &.{ "us", "micro", "micros", "microsecond", "microseconds", "frommicros", "frommicroseconds" } },
        .{ .unit = "ns", .words = &.{ "ns", "nano", "nanos", "nanosecond", "nanoseconds", "fromnanos", "fromnanoseconds", "ofnanos" } },
    };
    // The unit a name of a function names, with a prefix taken off first.
    const unitOf = struct {
        pub fn get(n: []const u8, prefixes: []const []const u8, list: []const UnitWords) ?[]const u8 {
            for (prefixes) |p| {
                if (p.len > 0 and !(n.len > p.len and std.ascii.startsWithIgnoreCase(n, p))) continue;
                const rest = std.mem.trimStart(u8, n[p.len..], "_");
                for (list) |u| for (u.words) |w| if (eqlLoose(rest, w)) return u.unit;
            }
            return null;
        }
    };
    // The message, and the call written as this language writes it, `exact` where it
    // has every value the call was given.
    const message: []const u8, const edit: Checker.Edit, const exact: bool = blk: {
        if (m.on_type) {
            // Rust's `Instant::now()`, and Java's `Instant.now()` spelt with `std`'s type.
            if (!span and eqlLoose(name, "now")) break :blk .{
                try c.print("`{s}` has no function `now`: the time now is read from the clock through `io`, as all I/O is", .{try c.named(c.table.types()[s])}),
                .{ .start = m.e.start, .end = m.e.end, .text = if (stamp) "time::now(io)" else "time::monotonic(io)", .import = "std::time", .io = true },
                true,
            };
            if (!span) return false;
            const unit = unitOf.get(name, &.{""}, &units) orelse return false;
            const lit = if (m.args.len == 1 and m.args[0].kind == .int and !m.args[0].kind.int.negative) try c.print("{s}{s}", .{ arg, unit }) else null;
            const counted = try c.print("i64({s}) * 1{s}", .{ if (m.args.len > 0) arg else "n", unit });
            break :blk .{
                try c.print("`std::Duration` has no function `{s}`: a span is a literal with its unit, as `250ms`, and a count in a variable is multiplied by one of its unit, as `i64(n) * 1ms`", .{name}),
                m.edit(lit orelse counted),
                m.args.len == 1,
            };
        }
        if (span) if (unitOf.get(name, &.{ "to", "as", "in", "" }, &units)) |unit| break :blk .{
            try c.print("`std::Duration` has no function `{s}`: a span's count in a unit is the span divided by one of it, an `i64` that drops the rest", .{name}),
            m.edit(try c.print("{s} / 1{s}", .{ x, unit })),
            m.args.len == 0,
        };
        for ([_][3][]const u8{ .{ "plus", "+", "added" }, .{ "add", "+", "added" }, .{ "minus", "-", "taken away" }, .{ "sub", "-", "taken away" }, .{ "subtract", "-", "taken away" }, .{ "since", "-", "taken away" }, .{ "durationsince", "-", "taken away" }, .{ "times", "*", "multiplied" }, .{ "mul", "*", "multiplied" }, .{ "before", "<", "compared" }, .{ "isbefore", "<", "compared" }, .{ "after", ">", "compared" }, .{ "isafter", ">", "compared" }, .{ "equal", "==", "compared" }, .{ "equals", "==", "compared" }, .{ "isequal", "==", "compared" } }) |h| {
            if (!eqlLoose(name, h[0])) continue;
            break :blk .{
                try c.print("`{s}` has no function `{s}`: spans and points of time are {s} with `{s}`, as numbers are", .{ try c.named(c.table.types()[s]), name, h[2], h[1] }),
                m.edit(try c.print("{s} {s} {s}", .{ x, h[1], arg })),
                m.args.len == 1,
            };
        }
        if (!span and eqlLoose(name, "elapsed")) break :blk .{
            try c.print("`{s}` has no function `elapsed`: the span since a point is the time now minus it, read from {s} through `io`", .{ try c.named(c.table.types()[s]), if (stamp) "the calendar's clock" else "the monotonic clock" }),
            .{ .start = m.e.start, .end = m.e.end, .text = try c.print("{s} - {s}", .{ if (stamp) "time::now(io)" else "time::monotonic(io)", x }), .import = "std::time", .io = true },
            m.args.len == 0,
        };
        return false;
    };
    for (m.args) |a| try c.argAlone(a);
    const fix = try c.fixOf(edit);
    try c.reportFix(m.name.start, "unknown-function", message, if (exact) fix else .{ .text = fix.text });
    return true;
}

/// Reports `m`, a function `std::Timestamp` lacks, when it is Unix time or a zero time
/// another language's way: Go's `t.Unix()`, `t.UnixMilli()` and `t.IsZero()`, JS's
/// `t.getTime()`, Python's `t.timestamp()`, Rust's `t.duration_since(UNIX_EPOCH)` and
/// `std::Timestamp.from_unix(n)` (design/effects.md, Clocks). Returns
/// whether it did; its arguments are checked alone then.
fn stampHabit(c: *Checker, m: habits.Method) habits.Error!bool {
    const name = m.name.text;
    const x = c.source(m.object);
    const n = if (m.args.len > 0) c.source(m.args[0]) else "n";
    if (m.on_type) {
        if (isOneOfLoose(name, &.{ "fromunix", "unix", "fromunixsecs", "fromunixseconds", "fromsecs", "fromseconds", "fromtimestamp", "fromepochsecond", "ofepochsecond" })) {
            for (m.args) |a| try c.argAlone(a);
            var edit = m.edit(try c.print("std::Timestamp.from_unix_seconds({s})", .{n}));
            edit.import = "std";
            const fix = try c.fixOf(edit);
            try c.reportFix(m.name.start, "unknown-function", try c.print("`std::Timestamp` has no function `{s}`: a timestamp from Unix time is made from its whole seconds, `from_unix_seconds(n)`", .{name}), if (m.args.len == 1) fix else .{ .text = fix.text });
            return true;
        }
        if (isOneOfLoose(name, &.{ "fromunixmillis", "fromunixmilli", "frommillis", "fromepochmilli", "ofepochmilli" })) {
            for (m.args) |a| try c.argAlone(a);
            try c.report(m.name.start, "unknown-function", try c.print("`std::Timestamp` has no function `{s}`: a timestamp from Unix time is made from its whole seconds, `from_unix_seconds(n)`", .{name}), try c.print("write `std::Timestamp.from_unix_seconds({s} / 1000)`, null outside years 0 to 9999, then add the rest to it, `+ ({s} % 1000) * 1ms`", .{ n, n }));
            return true;
        }
        return false;
    }
    // Unix time in a unit: its seconds, and for a smaller unit the rest below a second.
    const Unit = struct { names: []const []const u8, per: []const u8, unit: []const u8 };
    const units = [_]Unit{
        .{ .names = &.{ "unix", "unixseconds", "unixsecs", "unixtimestamp", "timestamp", "epochsecond", "getepochsecond", "tounix", "asunix", "tounixseconds" }, .per = "", .unit = "" },
        .{ .names = &.{ "unixmilli", "unixmillis", "gettime", "valueof", "toepochmilli", "timestampmillis" }, .per = "1000", .unit = "1ms" },
        .{ .names = &.{ "unixmicro", "unixmicros", "timestampmicros" }, .per = "1000000", .unit = "1us" },
        .{ .names = &.{ "unixnano", "unixnanos", "timestampnanos" }, .per = "1000000000", .unit = "1ns" },
    };
    const since_epoch = isOneOfLoose(name, &.{ "durationsince", "since" }) and m.args.len == 1 and std.mem.endsWith(u8, c.source(m.args[0]), "UNIX_EPOCH");
    for (units) |u| {
        if (!isOneOfLoose(name, u.names) and !(since_epoch and u.per.len == 0)) continue;
        // `UNIX_EPOCH` names nothing here, so it isn't checked.
        if (!since_epoch) for (m.args) |a| try c.argAlone(a);
        const message = try c.print("`std::Timestamp` has no function `{s}`: Unix time is its whole seconds, `{s}.unix_seconds()`, rounded down, and the rest below a second, `{s}.subsecond()`, a span", .{ name, x, x });
        if (u.per.len == 0) {
            try c.reportEdit(m.name.start, "unknown-function", message, m.edit(try c.print("{s}.unix_seconds()", .{x})));
        } else {
            try c.reportEdit(m.name.start, "unknown-function", message, m.edit(try c.print("{s}.unix_seconds() * {s} + {s}.subsecond() / {s}", .{ x, u.per, x, u.unit })));
        }
        return true;
    }
    // Go's zero `time.Time{}` stood for no time.
    if (isOneOfLoose(name, &.{ "iszero", "isempty", "isnull", "isnone", "isvalid" })) {
        for (m.args) |a| try c.argAlone(a);
        try c.report(m.name.start, "unknown-function", try c.print("`std::Timestamp` has no function `{s}`: every timestamp is a moment, and none stands for no time, as Go's zero `time.Time{{}}` did", .{name}), try c.print("where a time may be missing, hold a `?std::Timestamp`, null for none, and test it with `{s} == null`", .{x}));
        return true;
    }
    return false;
}

/// The names of another language's functions that read a time from text or write one as
/// text, called on a module or bare (see `textCall`).
const text_call_names = parse_names ++ layout_names;
const parse_names = [_][]const u8{ "parse", "parseinlocation", "strptime", "fromisoformat", "parserfc3339", "parsefromrfc3339", "fromrfc3339", "parseiso", "parseiso8601", "fromiso", "fromiso8601" };
const layout_names = [_][]const u8{ "format", "strftime", "isoformat", "formatrfc3339", "torfc3339", "rfc3339", "toisostring" };

/// Reads a time from text another language's way, as Go's `time.Parse(layout, s)`, Python's
/// `datetime.strptime(s, fmt)` and `datetime.fromisoformat(s)`, JS's `Date.parse(s)`, Rust's
/// `DateTime::parse_from_rfc3339(s)`; or writes one, as Python's `time.strftime(fmt, t)` and
/// `time::format(t, layout)`: RFC 3339 is the one text form, read by
/// `std::Timestamp.parse(text)`, and any other layout an interpolation of calendar fields
/// (design/effects.md, Clocks).
fn textCall(c: *Checker, s: Shape) habits.Error!bool {
    const bare = s.qualifier.len == 0;
    // A type's own, as `time::DateTime.fromisoformat(s)`: `calendarHabit` gives its `parse`.
    if (s.form == .dot and c.namesType(s.qualifier)) return false;
    const parse = isOneOfLoose(s.name, &parse_names);
    // Bare, only the names no program means otherwise: C's `strptime` and `strftime`.
    if (bare and !isOneOfLoose(s.name, &.{ "strptime", "strftime", "fromisoformat" })) return false;
    // `Date.parse(s)` and `DateTime.parse(s)` are JS's and Rust's; `Date.format` is no habit.
    if (!parse and !isOneOf(lastName(s.qualifier), &.{ "time", "datetime", "datetime.datetime", "" })) return false;
    // The text: Go's comes after its layout; everyone else's first.
    const go = isOneOfLoose(s.name, &.{ "parse", "parseinlocation" }) and std.mem.eql(u8, lastName(s.qualifier), "time") and s.form == .dot;
    // Go's layout, as `time.RFC3339`, names nothing here, so it isn't checked.
    for (s.args, 0..) |a, k| if (!(go and k == 0 and std.mem.startsWith(u8, c.source(a), "time."))) try c.argAlone(a);
    if (!parse) {
        try c.report(s.missingAt(), "unknown-function", try c.print("{s}: a timestamp's one text form is RFC 3339 in UTC, `\"${{t}}\"`, and there is no layout language", .{try s.missing(c)}), try c.print("write `\"${{t}}\"`; for another layout, interpolate the fields of `let dt = time::DateTime.from(t, 0s)`, at the offset the line names, as `\"${{dt.day:02}}/${{dt.month:02}}/${{dt.year}}\"`{s}", .{try c.file.importIt(c.arena, c.file.modules.find("std::time").?)}));
        return true;
    }
    const k: usize = if (go) 1 else 0;
    const text = if (s.args.len > k) c.source(s.args[k]) else "text";
    // An edit where the call gives the text alone, or Go's RFC 3339 layout with it.
    const layout_is_rfc = go and s.args.len == 2 and std.mem.endsWith(u8, c.source(s.args[0]), "RFC3339");
    const exact = (s.args.len == 1 and !go) or layout_is_rfc;
    const message = try c.print("{s}: a time is read from text in RFC 3339 alone, by `std::Timestamp.parse(text)`, null for anything else; there is no layout language", .{try s.missing(c)});
    const edit: Checker.Edit = .{ .start = s.e.start, .end = s.e.end, .text = try c.print("std::Timestamp.parse({s})", .{text}), .import = "std" };
    if (exact) {
        try c.reportEdit(s.missingAt(), "unknown-function", message, edit);
    } else {
        try c.report(s.missingAt(), "unknown-function", message, try c.print("write `std::Timestamp.parse({s})` for RFC 3339, or `time::DateTime.parse({s})` to keep its offset; text in another layout is read field by field into a `time::DateTime{{ … }}`, whose `timestamp()` gives the moment", .{ text, text }));
    }
    return true;
}

/// Reports `m`, a function `std::Timestamp` or `time::DateTime` lacks, when it is another
/// language's text, parse or calendar field: Go's `t.Format(layout)`, `t.Year()` and
/// `t.Weekday()`, JS's `t.toISOString()` and `t.getHours()`, Python's `t.isoformat()` and
/// `t.strftime(fmt)`, Rust's `t.to_rfc3339()` and `DateTime::parse_from_rfc3339(s)`
/// spelt with the type (design/effects.md, Clocks). Returns whether it
/// did; its arguments are checked alone then.
fn calendarHabit(c: *Checker, m: habits.Method) habits.Error!bool {
    if (c.src.in_std) return false;
    const t = Type.ofNamed(m.s);
    const stamp = c.isStdType(t, "std::Timestamp");
    if (!stamp and !c.isStdType(t, "time::DateTime")) return false;
    const name = m.name.text;
    const ty = try c.named(c.table.types()[m.s]);
    if (m.on_type) {
        if (!isOneOfLoose(name, &parse_names) or eqlLoose(name, "parse")) return false;
        for (m.args) |a| try c.argAlone(a);
        const text = if (m.args.len > 0) c.source(m.args[0]) else "text";
        const fix = try c.fixOf(m.edit(try c.print("{s}.parse({s})", .{ ty, text })));
        try c.reportFix(m.name.start, "unknown-function", try c.print("`{s}` has no function `{s}`: RFC 3339 is its one text form, read by `parse(text)`, null for anything else", .{ ty, name }), if (m.args.len == 1) fix else .{ .text = fix.text });
        return true;
    }
    const x = c.source(m.object);
    // A field of the calendar, as Go's `t.Year()` and JS's `t.getMonth()`.
    const Field = struct { field: []const u8, names: []const []const u8 };
    const fields = [_]Field{
        .{ .field = "year", .names = &.{ "year", "getfullyear", "getutcfullyear", "getyear" } },
        .{ .field = "month", .names = &.{ "month", "getmonth", "getutcmonth" } },
        .{ .field = "day", .names = &.{ "day", "getdate", "getutcdate", "dayofmonth" } },
        .{ .field = "hour", .names = &.{ "hour", "gethours", "getutchours" } },
        .{ .field = "minute", .names = &.{ "minute", "getminutes", "getutcminutes" } },
        .{ .field = "second", .names = &.{ "second", "getseconds", "getutcseconds" } },
        .{ .field = "nanosecond", .names = &.{"nanosecond"} },
        .{ .field = "weekday()", .names = &.{ "weekday", "getday", "getutcday", "dayofweek", "isoweekday" } },
    };
    for (fields) |f| {
        if (!isOneOfLoose(name, f.names)) continue;
        for (m.args) |a| try c.argAlone(a);
        // JS counts months from 0, and days of the week from Sunday.
        const js = std.ascii.startsWithIgnoreCase(name, "get");
        const note = if (!js) "" else if (std.mem.eql(u8, f.field, "month")) "; `month` counts from 1, where JS's `getMonth()` counts from 0" else if (f.field[f.field.len - 1] == ')') "; it gives a `time::Weekday`, `Monday` to `Sunday`" else "";
        if (!stamp) {
            // JS's `dt.getHours()`: a field of `time::DateTime`, or its `weekday()`. Its
            // own name called, `dt.year()`, is a field's error, before this row.
            const fix = try c.fixOf(m.edit(try c.print("{s}.{s}", .{ x, f.field })));
            try c.reportFix(m.name.start, "unknown-function", try c.print("`time::DateTime` has no function `{s}`: its calendar fields are `pub` fields, read as `{s}.{s}`{s}", .{ name, x, f.field, note }), if (m.args.len == 0) fix else .{ .text = fix.text });
            return true;
        }
        const fix = try c.fixOf(.{ .start = m.e.start, .end = m.e.end, .text = try c.print("time::DateTime.from({s}, 0s).{s}", .{ x, f.field }), .import = "std::time" });
        try c.reportFix(m.name.start, "unknown-function", try c.print("`std::Timestamp` has no function `{s}`: a timestamp, a moment in UTC, has no calendar fields until an offset from UTC is named, `time::DateTime.from(t, offset)`, `0s` for UTC's{s}", .{ name, note }), if (m.args.len == 0) fix else .{ .text = fix.text });
        return true;
    }
    // Text: RFC 3339, `${t}`; another layout, the fields interpolated.
    const rfc = isOneOfLoose(name, &.{ "tostring", "toisostring", "torfc3339", "rfc3339", "isoformat", "tojson", "formatrfc3339", "toiso8601", "iso8601", "toiso" });
    const layout = isOneOfLoose(name, &.{ "format", "strftime", "formatted", "toformat", "toutcstring", "tolocalestring", "tolocaledatestring", "tolocaletimestring", "todatestring", "totimestring", "togmtstring", "ctime", "asctime" });
    if (!rfc and !layout) return false;
    for (m.args) |a| try c.argAlone(a);
    const what = if (stamp) "a timestamp's one text form is RFC 3339 in UTC" else "a date and time's one text form is RFC 3339 at its offset";
    const text = try c.print("\"${{{s}}}\"", .{x});
    const dt = if (stamp) "dt" else x;
    const fields_fix = try c.print("for another layout, interpolate the fields of {s}, as `\"${{{s}.day:02}}/${{{s}.month:02}}/${{{s}.year}}\"`: there is no layout language", .{ if (stamp) "`let dt = time::DateTime.from(t, 0s)`, at the offset the line names" else try c.print("`{s}`", .{x}), dt, dt, dt });
    const message = try c.print("`{s}` has no function `{s}`: {s}, which `${{…}}` writes", .{ ty, name, what });
    if (rfc and m.args.len == 0) {
        try c.reportEdit(m.name.start, "unknown-function", message, m.edit(text));
    } else {
        try c.report(m.name.start, "unknown-function", message, try c.print("write `{s}` for RFC 3339; {s}", .{ text, fields_fix }));
    }
    return true;
}

/// Whether `name(args)` installs a handler or listens for a signal, as C's
/// `signal(SIGINT, f)` and `sigaction`, or `on_signal`; `listen`, `notify`
/// and `signals` only given a signal (`signalNamed`), as `notify(SIGTERM)`, since a
/// writer's `listen(address, io)` means a socket.
fn isSignalFn(c: *Checker, name: []const u8, args: []const *ast.Expr) bool {
    if (isOneOf(name, &.{ "signal", "sigaction", "on_signal", "on_signals" })) return true;
    if (!isOneOf(name, &.{ "signals", "notify", "listen" })) return false;
    for (args) |a| if (signalNamed(c.source(a)) != null) return true;
    return false;
}

/// The fix for a shutdown on a signal written as another language or an earlier spelling
/// does (design/concurrency.md, Signals): the line that makes the stop, listing `listed`,
/// else the signals `args` name (`signalNamed`), else Ctrl-C's and `kill`'s, through the
/// capability among `args`, else `io`.
fn stopOnFix(c: *Checker, listed: ?[]const u8, args: []const *ast.Expr) ![]const u8 {
    const io = for (args) |a| {
        const l = c.findLocal(c.source(a)) orelse continue;
        if (c.table.list.capability(c.locals.items[l].type) != null) break c.source(a);
    } else "io";
    var named: std.ArrayList(u8) = .empty;
    var seen: [signals.len]bool = @splat(false);
    for (args) |a| {
        const v = signalNamed(c.source(a)) orelse continue;
        // One `on` can't hold is left out.
        if (!holdable(v)) continue;
        const k = for (signals, 0..) |s, k| {
            if (std.mem.eql(u8, s.variant, v)) break k;
        } else unreachable;
        if (seen[k]) continue;
        seen[k] = true;
        try named.print(c.arena, "{s}std::Signal.{s}", .{ if (named.items.len > 0) ", " else "", v });
    }
    const list = listed orelse if (named.items.len > 0) named.items else "std::Signal.Interrupt, std::Signal.Terminate";
    const first = list[0 .. std.mem.indexOfScalar(u8, list, ',') orelse list.len];
    return c.print("write `let shutdown = std::Stop.on([{s}], {s})`, listing the signals it stops at, and pass `{s}.until(shutdown)` to each wait it ends; a test sends one with `sim.signal({s})`", .{ list, io, io, first });
}

/// Checks each of `args` alone, but another language's name of a signal, as C's `SIGINT`
/// and Go's `syscall.SIGTERM` and `os.Interrupt`, which a call that installs a handler is
/// given, and which has no error of its own.
fn signalArgsAlone(c: *Checker, args: []const *ast.Expr) !void {
    for (args) |a| {
        const x = lastName(c.source(a));
        const last = x[if (std.mem.lastIndexOfScalar(u8, x, '.')) |k| k + 1 else 0..];
        if (!std.mem.startsWith(u8, last, "SIG") and !std.mem.startsWith(u8, x, "os.")) try c.argAlone(a);
    }
}

/// Reports a call that tries to make a `std::Signal` from its OS number.
/// The fix for a literal number names its signal variant. Returns whether it reported one.
fn signalFromNumber(c: *Checker, e: *const ast.Expr, at: u32, name: []const u8, args: []const *ast.Expr) !bool {
    const literal = if (args.len == 1 and stripParens(args[0]).kind == .int) stripParens(args[0]).kind.int else null;
    if (std.mem.indexOf(u8, name, "number") == null and literal == null) return false;
    const message = try c.print("`std::Signal` has no public function `{s}`: a program names a signal by its variant", .{name});
    if (literal) |n| if (!n.negative and n.magnitude > 0 and n.magnitude < 256) {
        const variant = for (signals) |s| {
            if (s.numbered(c.table.list.target.os, n.magnitude)) break try c.print("std::Signal.{s}", .{s.variant});
        } else try c.print("std::Signal.Other{{ number: {d} }}", .{n.magnitude});
        try c.reportEdit(at, "unknown-function", message, .{ .start = e.start, .end = e.end, .text = variant, .note = ", the signal of that number", .import = "std" });
        return true;
    };
    try c.report(at, "unknown-function", message, "write the variant, as `std::Signal.Terminate`, or `std::Signal.Other{ number: n }` for a signal with no named variant");
    return true;
}

/// Reports `T.name(args)` on `std::Stop` or `std::Signal`, `s`, which has no function
/// `name`, when it is a stop on a signal spelled another way:
/// `std::Stop.on_signal(io)` and its kin, and any function of `std::Signal`, which only
/// names one. Returns whether it did.
fn signalTypeHabit(c: *Checker, e: *const ast.Expr, at: u32, written: []const u8, name: []const u8, args: []const *ast.Expr) !bool {
    if (c.src.in_std or !isOneOf(written, &.{ "std::Stop", "std::Signal" })) return false;
    const s = c.table.stdType(written) orelse return false;
    // `std`'s own, as `Signal.of_number`, is none of the program's.
    if (c.table.findAttached(s, name)) |i| if (c.reaches(i)) return false;
    if (std.mem.eql(u8, written, "std::Signal")) {
        for (args) |a| try c.argAlone(a);
        if (try signalFromNumber(c, e, at, name, args)) return true;
        try c.report(at, "unknown-function", try c.print("`std::Signal` has no function `{s}`: it only names a signal, which a `std::Stop.on` lists; {s}", .{ name, signal_why }), try stopOnFix(c, null, args));
        return true;
    }
    if (std.mem.indexOf(u8, name, "ignal") == null and !std.mem.startsWith(u8, name, "on_")) return false;
    for (args) |a| try c.argAlone(a);
    const interrupt = std.mem.indexOf(u8, name, "interrupt") != null or std.mem.indexOf(u8, name, "sigint") != null;
    const terminate = std.mem.indexOf(u8, name, "terminate") != null or std.mem.indexOf(u8, name, "sigterm") != null;
    const listed: ?[]const u8 = if (interrupt and !terminate) "std::Signal.Interrupt" else if (terminate and !interrupt) "std::Signal.Terminate" else null;
    try c.report(at, "unknown-function", try c.print("`std::Stop` has no function `{s}`: a stop the OS requests is `std::Stop.on(signals, io)`, which lists the signals it stops at", .{name}), try stopOnFix(c, listed, args));
    return true;
}

/// Reports a call of `std::Stop.on`, given no list of signals, `on(io)`; one signal not in a
/// list, `on(std::Signal.Interrupt, io)`; or a handler beside them. Returns whether it was
/// one.
fn stopOnHabit(c: *Checker, call: habits.Args) habits.Error!bool {
    if (c.src.in_std) return false;
    const e = call.e;
    const args = call.args;
    const first = if (args.len > 0) c.source(args[0]) else "";
    const bare = args.len == 2 and std.mem.startsWith(u8, first, "std::Signal.");
    if (args.len == 2 and !bare) return false;
    for (args) |a| try c.argAlone(a);
    if (args.len < 2) {
        try c.report(e.start, "argument-count", "`std::Stop.on` takes the signals it stops at, a `[]std::Signal`, before `io`, and is given none: the call lists the ones it means", try stopOnFix(c, null, args));
    } else if (bare) {
        try c.report(args[0].start, "type-mismatch", try c.print("`std::Stop.on` takes the signals it stops at as a list, a `[]std::Signal`, and `{s}` is one `std::Signal`", .{first}), try stopOnFix(c, first, args));
    } else {
        try c.report(e.start, "argument-count", try c.print("`std::Stop.on` takes the signals it stops at and `io`, and is given {d} values: no handler runs on a signal, which requests the stop", .{args.len}), try stopOnFix(c, if (std.mem.startsWith(u8, first, "[")) first[1 .. first.len - 1] else null, args));
    }
    return true;
}

/// Reports `stop.name(…)`, `m`, on a `std::Stop`, which has no function `name`, when it is
/// another spelling of `request()`, `requested()` or `after(d)`. Returns
/// whether it did; its arguments are checked alone then.
fn stopHabit(c: *Checker, m: habits.Method) habits.Error!bool {
    if (m.on_type or c.src.in_std or !c.isStop(Type.ofNamed(m.s))) return false;
    const name = m.name.text;
    const x = c.source(m.object);
    if (isOneOfLoose(name, &.{ "fire", "set", "trigger", "raise", "cancel", "signal", "notify", "stop", "abort", "requeststop", "now" })) {
        try c.reportEdit(m.name.start, "unknown-function", try c.print("`std::Stop` has no function `{s}`: a stop happens when it is requested, `request()`, once; a second request does nothing", .{name}), m.edit(try c.print("{s}.request()", .{x})));
    } else if (isOneOfLoose(name, &.{ "fired", "isfired", "isset", "cancelled", "canceled", "iscancelled", "triggered", "istriggered", "isrequested", "stoprequested", "isstoprequested", "stopped", "isstopped", "done", "isdone", "happened", "hashappened" })) {
        try c.reportEdit(m.name.start, "unknown-function", try c.print("`std::Stop` has no function `{s}`: whether a stop has happened is `requested()`", .{name}), m.edit(try c.print("{s}.requested()", .{x})));
    } else if (isOneOfLoose(name, &.{ "delayed", "delay", "plus", "then", "later", "afterdelay", "deferred" })) {
        const d = if (m.args.len > 0) c.source(m.args[0]) else "d";
        const message = try c.print("`std::Stop` has no function `{s}`: a stop that happens a set time after this one does is `after(d)`, counted from when this one happens", .{name});
        const fix = try c.fixOf(m.edit(try c.print("{s}.after({s})", .{ x, d })));
        try c.reportFix(m.name.start, "unknown-function", message, if (m.args.len == 1) fix else .{ .text = fix.text });
    } else return false;
    for (m.args) |a| try c.argAlone(a);
    return true;
}

/// Whether `name`, a function called on a block or a capability, would cancel it by hand,
/// as Go's `cancel()` or a token's `Cancel()`: there is no such function.
pub fn isCancelCall(name: []const u8) bool {
    return isOneOfLoose(name, &.{ "cancel", "cancelall", "stop", "stopall", "abort", "shutdown", "kill", "terminate" });
}

/// Whether `name`, called on a capability, asks whether it was cancelled, spelt other
/// than `cancelled`: `is_cancelled`, `isCancelled`, `canceled`, Go's `Err` and `Done`.
pub fn isCancelledHabit(name: []const u8) bool {
    return isOneOfLoose(name, &.{ "iscancelled", "iscanceled", "canceled", "cancellationrequested", "iscancellationrequested", "stopped", "isstopped", "stoprequested", "done", "err" });
}

/// Whether `name`, called on a capability, asks whether a deadline stopped it, spelt
/// other than `timed_out` (loosely, so `timed_out` itself too: a caller lets it through
/// first): `expired`, `is_expired`, `timedOut`, Go's `DeadlineExceeded`.
pub fn isTimedOutHabit(name: []const u8) bool {
    return isOneOfLoose(name, &timed_out_names);
}

const timed_out_names = [_][]const u8{ "expired", "isexpired", "hasexpired", "timedout", "istimedout", "hastimedout", "deadlineexceeded", "isdeadlineexceeded", "pastdeadline", "ispastdeadline" };

/// Whether `name` sets a deadline or a timeout by hand: on a capability, as Go's
/// `context.WithTimeout` and `io.with_deadline(ms)`; on a resource, as Go's
/// `conn.SetDeadline`; or around the bounded call, as `timeout(ms, f, …)` and Trio's
/// `fail_after` (design/concurrency.md, Limits and stops).
pub fn isDeadlineHabit(name: []const u8) bool {
    return isOneOfLoose(name, &deadline_names);
}

const deadline_names = [_][]const u8{ "withdeadline", "withtimeout", "deadline", "timeout", "atmost", "setdeadline", "setreaddeadline", "setwritedeadline", "settimeout", "setreadtimeout", "setwritetimeout", "failafter", "moveonafter" };

/// Whether `name`, called on an `io`, makes one that stops at a `std::Stop`, spelt other
/// than `until`: `stopped_by`, `unless`, `with_stop`, Go's `WithCancel`.
pub fn isUntilHabit(name: []const u8) bool {
    return isOneOfLoose(name, &.{ "stoppedby", "unless", "withstop", "withcancel", "untilstopped", "stopon", "stopwhen", "cancelon", "cancelledby" });
}

/// How a time limit set by hand is written, `name` with `args`, already checked: on the
/// capability `cap`, on the resource `resource`, or around a call (neither), which is
/// one of `args` after the span when it names a function. A limit is the `io` narrowed,
/// `io.within(d)`, written in the calls it bounds, so each shows it: the fix writes it
/// from the span among `args`, a number taken for milliseconds.
pub fn deadlineFix(c: *Checker, e: *const ast.Expr, args: []const *ast.Expr, cap: ?[]const u8, resource: ?[]const u8) !Checker.Fix {
    var io: []const u8 = cap orelse "io";
    var span: ?*const ast.Expr = null;
    var callee: ?usize = null;
    for (args, 0..) |a, k| {
        const src = c.source(a);
        if (a.kind == .name and std.mem.startsWith(u8, src, "io")) {
            if (cap == null) io = src;
        } else if (span == null) {
            span = a;
        } else if (callee == null and ((a.kind == .name and c.findFn(src) != null) or (a.kind == .path_call and a.kind.path_call.value))) callee = k;
    }
    const d = if (span) |a| blk: {
        const src = c.source(a);
        // A number is taken for milliseconds.
        if (a.kind == .int) break :blk try c.print("{s}ms", .{src});
        if (a.kind == .name) if (c.findLocal(src)) |i| if (!c.isStdType(c.locals.items[i].type, "std::Duration")) break :blk try c.print("i64({s}) * 1ms", .{src});
        break :blk src;
    } else "5s";
    const within = try c.print("{s}.within({s})", .{ io, d });
    const several = try c.print("; for several calls under one limit, `let io_timed = {s}` above them, and pass `io_timed`", .{within});
    if (cap != null) return .{ .text = try c.print("pass `{s}` in place of `{s}` to the call it bounds{s}", .{ within, io, several }) };
    if (resource) |r| return .{ .text = try c.print("pass `{s}` in place of `{s}` to the calls on `{s}` it bounds{s}", .{ within, io, r, several }) };
    const k = callee orelse return .{ .text = try c.print("pass `{s}` in place of `{s}` to the call it bounds{s}", .{ within, io, several }) };
    var call: std.ArrayList(u8) = .empty;
    try call.print(c.arena, "{s}(", .{c.source(args[k])});
    for (args[k + 1 ..], 0..) |a, n| {
        const src = c.source(a);
        try call.print(c.arena, "{s}{s}", .{ if (n > 0) ", " else "", if (std.mem.eql(u8, src, io)) within else src });
    }
    try call.append(c.arena, ')');
    return c.fixOf(.of(e, call.items));
}

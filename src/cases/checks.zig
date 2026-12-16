//! Compare snapshots and check formatting, fixes and case name rules.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Runner = @import("actions.zig").Runner;
const status = @import("report.zig").status;
const diff = @import("../diff.zig");

/// The header of a section of a formatter case's snapshot that shows how the formatter rewrote
/// one file (`checkRewrite`), followed by the file's name.
pub const format_header = "\nformat: ";

/// Supplemental modes don't repeat a diagnostic-only snapshot. The ordinary
/// pass still checks it, including docs, fix rechecks and formatting.
pub fn hasExecutableAction(expected: []const u8) bool {
    var from: usize = 0;
    while (from < expected.len) {
        const end = sectionEnd(expected, from + @intFromBool(from != 0));
        const text = expected[from..end];
        if (std.mem.startsWith(u8, text, "\nrun: ")) {
            if (!rejectedProgramOracle(text)) return true;
        } else if (std.mem.startsWith(u8, text, "\nlibrary: ")) {
            if (std.mem.indexOf(u8, text, "\nhost:\n") != null) return true;
        } else if (oracleTestSummary(text)) |tests| {
            if (tests.total != 0) return true;
        }
        from = end;
    }
    return false;
}

fn oracleTestSummary(expected: []const u8) ?TestSummary {
    const exit = std.mem.lastIndexOf(u8, expected, "\nexit: ") orelse return null;
    return testSummary(expected[0..exit]);
}

pub fn rejectedProgramOracle(expected: []const u8) bool {
    if (!std.mem.endsWith(u8, expected, "\nexit: 1\n")) return false;
    // runOutput/ttyRun prefix each line of program diagnostics with `| `.
    var lines = std.mem.splitScalar(u8, expected, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "| ") and
            (std.mem.startsWith(u8, line[2..], "error: ") or countErrors(line[2..]) != 0)) return true;
    }
    return false;
}

/// Only the count on a repeated frame of a stack-overflow trace can differ.
pub fn snapshotMatches(expected: []const u8, actual: []const u8) bool {
    if (std.mem.eql(u8, expected, actual)) return true;
    var wanted = std.mem.splitScalar(u8, expected, '\n');
    var shown = std.mem.splitScalar(u8, actual, '\n');
    var trace_prefix: ?[]const u8 = null;
    var panic_stream = false;
    while (wanted.next()) |want| {
        const got = shown.next() orelse return false;
        const equal = std.mem.eql(u8, want, got);
        if (trace_prefix) |prefix| {
            if (std.mem.startsWith(u8, want, prefix) and std.mem.startsWith(u8, got, prefix)) {
                const frame = want[prefix.len..];
                if (std.mem.startsWith(u8, frame, "  in ")) {
                    if (!equal and !repeatedFrameMatches(frame, got[prefix.len..])) return false;
                    continue;
                }
                if (equal and std.mem.startsWith(u8, frame, "  … ")) continue;
            }
            trace_prefix = null;
        }
        if (!equal) return false;
        // Tests indent their failure output; program snapshots quote stderr (or a merged terminal).
        if (!std.mem.startsWith(u8, want, "| ")) {
            panic_stream = std.mem.eql(u8, want, "stderr:") or std.mem.eql(u8, want, "terminal:");
        }
        for ([_][]const u8{ "      ", "| " }) |prefix| {
            if (prefix[0] == '|' and !panic_stream) continue;
            if (!std.mem.startsWith(u8, want, prefix)) continue;
            const text = want[prefix.len..];
            const at = std.mem.lastIndexOf(u8, text, " at ") orelse continue;
            if (std.mem.eql(u8, text[0..at], "panic: stack overflow")) trace_prefix = prefix;
        }
    }
    return shown.next() == null;
}

fn repeatedFrameMatches(want: []const u8, got: []const u8) bool {
    const frame = repeatedFrame(want) orelse return false;
    if (!std.mem.eql(u8, frame, repeatedFrame(got) orelse return false)) return false;
    // A named frame ends in a source site, not a summary or arbitrary trace text.
    const col = std.mem.lastIndexOfScalar(u8, frame, ':') orelse return false;
    const line = std.mem.lastIndexOfScalar(u8, frame[0..col], ':') orelse return false;
    const name_end = std.mem.indexOfScalarPos(u8, frame, "  in ".len, ' ') orelse return false;
    return name_end > "  in ".len and name_end + 1 < line and frame[line - 1] != ' ' and
        isNumber(frame[line + 1 .. col]) and isNumber(frame[col + 1 ..]);
}

fn repeatedFrame(line: []const u8) ?[]const u8 {
    const at = std.mem.lastIndexOf(u8, line, " × ") orelse return null;
    const count = std.mem.trimStart(u8, line[at + " × ".len ..], "0");
    if (!isNumber(count) or (count.len == 1 and count[0] < '2')) return null;
    return line[0..at];
}

test "snapshots vary only the count of repeated stack-overflow frames" {
    const panic_line = "      panic: stack overflow at deep.kova:10:12\n";
    const frame = "        in depth deep.kova:10:12 × ";
    const tail = "        in task  deep.kova:14:12\nexit: 1\n";
    const want = panic_line ++ frame ++ "69\n" ++ tail;
    try std.testing.expect(snapshotMatches(want, panic_line ++ frame ++ "138\n" ++ tail));
    try std.testing.expect(snapshotMatches(want, panic_line ++ frame ++ "2\n" ++ tail));
    for ([_][]const u8{
        panic_line ++ "        in depth deep.kova:10:13 × 138\n" ++ tail,
        panic_line ++ tail,
        panic_line ++ frame ++ "1\n" ++ tail,
        panic_line ++ frame ++ "+138\n" ++ tail,
        panic_line ++ frame ++ "138\nexit: 1\n",
        "      panic: stack overflow at deep.kova:10:13\n" ++ frame ++ "138\n" ++ tail,
    }) |got| try std.testing.expect(!snapshotMatches(want, got));
    inline for (.{ "expect failed", "stack overflow at dusk" }) |reason| {
        const other = "      panic: " ++ reason ++ " at deep.kova:10:12\n";
        try std.testing.expect(!snapshotMatches(other ++ frame ++ "69\n", other ++ frame ++ "138\n"));
    }
    const summary = "        … 10 frames\n";
    try std.testing.expect(snapshotMatches(panic_line ++ summary ++ frame ++ "69\n", panic_line ++ summary ++ frame ++ "138\n"));
    try std.testing.expect(!snapshotMatches(panic_line ++ summary, panic_line ++ "        … 11 frames\n"));
    const after_trace = want ++ "      unrelated output\n" ++ frame;
    try std.testing.expect(!snapshotMatches(after_trace ++ "69\n", after_trace ++ "138\n"));

    const run_panic = "| panic: stack overflow at deep.kova:10:12\n";
    const run_frame = "|   in depth deep.kova:10:12 × ";
    const run_tail = "\n|   in main deep.kova:14:12\nexit: 134\n";
    const run = "\nrun: deep\n";
    inline for (.{ "stderr:\n", "terminal:\n" }) |stream| {
        const prefix = run ++ stream ++ run_panic ++ run_frame;
        try std.testing.expect(snapshotMatches(prefix ++ "69" ++ run_tail, prefix ++ "138" ++ run_tail));
    }
    const stdout = run ++ "stdout:\n" ++ run_panic ++ run_frame;
    try std.testing.expect(!snapshotMatches(stdout ++ "69" ++ run_tail, stdout ++ "138" ++ run_tail));
}

/// Check each fixture's forwarded C error, in order, before comparing the Kova
/// diagnostics verbatim. Only the known C compiler presentation may disappear.
pub fn stableDiagnostics(arena: Allocator, name: []const u8, stdout: []const u8) !?[]const u8 {
    const Failure = struct {
        location: []const u8,
        cause: []const u8,
        /// GCC's wordings of `cause`, which change between its versions: a poisoned name is
        /// `'labs'` from GCC 15 (`%qs`), `"labs"` before.
        gcc: []const []const u8,
        include: []const u8 = "",
        note: []const u8 = "",
    };
    const diagnostic: []const u8, const failures: []const Failure = if (std.mem.eql(u8, name, "err_c_compiler"))
        .{ ": error[c-header]: ", &.{
            .{
                .location = "c.h:4:2",
                .cause = "\"this header is not finished\"",
                .gcc = &.{"#error \"this header is not finished\""},
                .include = "In file included from c.h.check.c:2:",
            },
            .{
                .location = "rough@1.0.0-c.h.check.c:4:26",
                .cause = "attempt to use a poisoned identifier",
                .gcc = &.{ "attempt to use poisoned 'labs'", "attempt to use poisoned \"labs\"" },
                .include = "In file included from rough@1.0.0-c.h.check.c:2:",
                .note = "rough@1.0.0/c.h:2:20: note: poisoned here",
            },
        } }
    else if (std.mem.eql(u8, name, "err_c_source"))
        .{ ": error[c-source]: ", &.{.{
            .location = "vendor/broken.c:2:2",
            .cause = "this file is not finished",
            .gcc = &.{"#error this file is not finished"},
        }} }
    else if (std.mem.eql(u8, name, "err_c_source_dep") or std.mem.eql(u8, name, "err_deps_indirect_c"))
        .{ ": error[c-source]: ", &.{.{
            .location = "rough@1.0.0/vendor/rough.c:2:2",
            .cause = "this file is not finished",
            .gcc = &.{"#error this file is not finished"},
        }} }
    else
        return stdout;

    var out: Io.Writer.Allocating = .init(arena);
    var blocks = std.mem.splitSequence(u8, stdout, "\n\n");
    for (failures) |failure| {
        var lines = std.mem.splitScalar(u8, blocks.next() orelse return null, '\n');
        var primary = lines.next() orelse return null;
        if (failure.include.len != 0 and std.mem.eql(u8, primary, failure.include)) primary = lines.next() orelse return null;
        const at = std.mem.cutPrefix(u8, primary, failure.location) orelse return null;
        const message = std.mem.cutPrefix(u8, at, ": error: ") orelse return null;
        const known = std.mem.eql(u8, message, failure.cause) or
            for (failure.gcc) |gcc| {
                if (std.mem.eql(u8, message, gcc)) break true;
            } else false;
        if (!known) return null;

        const kova = while (true) {
            const rest = lines.rest();
            const line = lines.next() orelse return null;
            if (std.mem.indexOf(u8, line, diagnostic) != null and countErrors(line) == 1) break rest;
            if (std.mem.eql(u8, line, "1 error generated.")) continue;
            if (failure.include.len != 0 and std.mem.eql(u8, line, failure.include)) continue;
            if (failure.note.len != 0 and std.mem.eql(u8, line, failure.note)) continue;
            // Numbered source excerpts and their caret/underline gutters.
            if (line.len != 0 and line[0] == ' ') if (std.mem.indexOf(u8, line, " | ")) |pipe| {
                const number = std.mem.trim(u8, line[0..pipe], " ");
                if (number.len == 0 or isNumber(number)) continue;
            };
            return null;
        };
        try out.writer.print("C compiler error: {s}: {s}\n{s}\n\n", .{ failure.location, failure.cause, kova });
    }
    try out.writer.writeAll(blocks.rest());
    return out.written();
}

test "only the expected forwarded C error and its presentation are summarized" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const arena = mem.allocator();
    const diag = "kova.toml:7:29: error[c-source]: the C compiler's errors are above\n  fix: correct the C\n\n1 error\n";
    const gcc = "vendor/broken.c:2:2: error: #error this file is not finished\n      |  ^~~~~\n" ++ diag;
    const clang = "vendor/broken.c:2:2: error: this file is not finished\n1 error generated.\n" ++ diag;
    const snapshot = "C compiler error: vendor/broken.c:2:2: this file is not finished\n" ++ diag;
    try std.testing.expectEqualStrings(snapshot, (try stableDiagnostics(arena, "err_c_source", gcc)).?);
    try std.testing.expectEqualStrings(snapshot, (try stableDiagnostics(arena, "err_c_source", clang)).?);
    try std.testing.expectEqualStrings(clang, (try stableDiagnostics(arena, "err_c_source_other", clang)).?);
    for ([_][]const u8{
        diag,
        snapshot,
        "wrong/" ++ clang,
        "vendor/broken.c:1:2: error: this file is not finished\n" ++ diag,
        "vendor/broken.c:2:20: error: this file is not finished\n" ++ diag,
        "vendor/broken.c:2:2: error: not the expected cause: this file is not finished\n" ++ diag,
        "error: an unexpected Kova failure\n" ++ clang,
        "vendor/broken.c:2:2: error: this file is not finished\nwarning: an unexpected warning\n" ++ diag,
        "vendor/broken.c:2:2: error: this file is not finished\nother.c:1:2: error: an unexpected C error\n" ++ diag,
        "vendor/broken.c:2:2: error: this file is not finished\nkova.toml:7:29: error[c-header]: wrong Kova diagnostic\n\n1 error\n",
    }) |unexpected| try std.testing.expect(try stableDiagnostics(arena, "err_c_source", unexpected) == null);
}

test "header forwarding requires both C reports in order" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const arena = mem.allocator();
    const local = "c.h:4:2: error: \"this header is not finished\"\n" ++
        "src/unfinished.test.kova:1:8: error[c-header]: local hint\n\n";
    const dep = "rough@1.0.0-c.h.check.c:4:26: error: attempt to use poisoned 'labs'\n" ++
        "rough@1.0.0/c.h:2:20: note: poisoned here\n" ++
        "rough@1.0.0/src/rough.kova:1:8: error[c-header]: dependency hint\n\n";
    try std.testing.expect(try stableDiagnostics(arena, "err_c_compiler", local ++ dep ++ "2 errors\n") != null);
    // GCC 14 and earlier: the name in double quotes, and GCC 13 has no note.
    const dep_gcc13 = "rough@1.0.0-c.h.check.c:4:26: error: attempt to use poisoned \"labs\"\n" ++
        "    4 | _Static_assert(_Generic(&labs, long (*)(long): 1, default: 0), \"\");\n" ++
        "      |                          ^\n" ++
        "rough@1.0.0/src/rough.kova:1:8: error[c-header]: dependency hint\n\n";
    try std.testing.expectEqualStrings(
        (try stableDiagnostics(arena, "err_c_compiler", local ++ dep ++ "2 errors\n")).?,
        (try stableDiagnostics(arena, "err_c_compiler", local ++ dep_gcc13 ++ "2 errors\n")).?,
    );
    const dep_other = "rough@1.0.0-c.h.check.c:4:26: error: attempt to use poisoned \"abs\"\n" ++
        "rough@1.0.0/src/rough.kova:1:8: error[c-header]: dependency hint\n\n";
    try std.testing.expect(try stableDiagnostics(arena, "err_c_compiler", local ++ dep_other ++ "2 errors\n") == null);
    try std.testing.expect(try stableDiagnostics(arena, "err_c_compiler", local ++ "1 error\n") == null);
    try std.testing.expect(try stableDiagnostics(arena, "err_c_compiler", dep ++ local ++ "2 errors\n") == null);
}

/// `snapshot` without the threaded-I/O notes it shows, each with its site rows, in the
/// output of `kova` or quoted from a run's standard error: what a case with `io-note.txt`
/// writes for a target with no backend to choose (`io_backend.chooses`), where `kova` writes
/// none. A run's `stderr:` left empty goes too, as an empty one is never shown.
pub fn withoutIoNotes(arena: Allocator, snapshot: []const u8) ![]const u8 {
    const io_backend = @import("../io_backend.zig");
    var kept: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, snapshot, '\n');
    while (lines.next()) |line| {
        const quote: []const u8 = if (std.mem.startsWith(u8, line, "| ")) "| " else "";
        if (!std.mem.startsWith(u8, line[quote.len..], io_backend.note_prefix)) {
            try kept.append(arena, line);
            continue;
        }
        for (0..io_backend.site_limit + 1) |_| {
            const row = std.mem.cutPrefix(u8, lines.peek() orelse break, quote) orelse break;
            if (!std.mem.startsWith(u8, row, "  ")) break;
            _ = lines.next();
        }
    }
    var out: std.ArrayList(u8) = .empty;
    for (kept.items, 0..) |line, i| {
        const next = if (i + 1 < kept.items.len) kept.items[i + 1] else "";
        if (std.mem.eql(u8, line, "stderr:") and !std.mem.startsWith(u8, next, "| ")) continue;
        if (i != 0) try out.append(arena, '\n');
        try out.appendSlice(arena, line);
    }
    return out.items;
}

test withoutIoNotes {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const arena = mem.allocator();
    const note = "note[threaded-io]: This program uses one thread per I/O task.\n  a.kova:1:1: `f`\n  and 1 more\n";
    const quoted = "| note[threaded-io]: This program uses one thread per I/O task.\n|   a.kova:1:1: `f`\n";
    try std.testing.expectEqualStrings("pass  t\nexit: 0\n\nrun: p\nexit: 0\n", try withoutIoNotes(arena, note ++ "pass  t\nexit: 0\n\nrun: p\nstderr:\n" ++ quoted ++ "exit: 0\n"));
    try std.testing.expectEqualStrings("run: p\nstderr:\n| other\nexit: 0\n", try withoutIoNotes(arena, "run: p\nstderr:\n" ++ quoted ++ "| other\nexit: 0\n"));
    const plain = "pass  t\n  not a site row\nexit: 0\n";
    try std.testing.expectEqualStrings(plain, try withoutIoNotes(arena, plain));
}

pub fn sectionEnd(expected: []const u8, from: usize) usize {
    var end = expected.len;
    for ([_][]const u8{ "\ntest: ", "\nrun: ", "\nfix of ", "\nlibrary: " }) |next| {
        if (std.mem.indexOfPos(u8, expected, from, next)) |i| end = @min(end, i);
    }
    return end;
}

/// Why the output of the case `name` doesn't fit the kind of case its name gives, if it
/// doesn't: a running case whose tests didn't run, or an `err_` case with no error.
pub fn kindMismatch(arena: Allocator, name: []const u8, output: []const u8) !?[]const u8 {
    for ([_][]const u8{ "fmt_", "dev_" }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return null;
    }
    const errors = countErrors(output);
    if (std.mem.startsWith(u8, name, "err_")) {
        if (errors > 0) return null;
        return try std.fmt.allocPrint(arena, "`{s}` is an error case but the compiler accepted it; an `err_` case shows at least one `error[…]`, and a case whose tests run is named without a prefix", .{name});
    }
    if (errors > 0) return try std.fmt.allocPrint(arena, "`{s}` is a running case but the compiler rejected it with {d} error{s}; a case that shows errors is named `err_…`", .{ name, errors, if (errors == 1) "" else "s" });
    const summary = testSummary(output) orelse TestSummary{ .total = 0, .passed = 0 };
    if (summary.total == 0) return try std.fmt.allocPrint(arena, "`{s}` is a running case but its tests didn't run: the output doesn't end in a summary of at least one test, such as `3 tests: 3 passed, 0 failed`", .{name});
    return null;
}

/// The number of compile errors in `output`: lines `file:line:col: error[name]: …`. A
/// test's own output is indented, and a `pass` or `FAIL` line has a space before any
/// `error[` in its test's name, so neither counts.
fn countErrors(output: []const u8) usize {
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |l| {
        const at = std.mem.indexOf(u8, l, ": error[") orelse continue;
        var parts = std.mem.splitBackwardsScalar(u8, l[0..at], ':');
        const col = parts.next().?;
        const line = parts.next() orelse continue;
        const file = parts.rest();
        if (file.len == 0 or std.mem.indexOfScalar(u8, file, ' ') != null) continue;
        if (!isNumber(line) or !isNumber(col)) continue;
        count += 1;
    }
    return count;
}

const TestSummary = struct { total: usize, passed: usize };

/// Test counts in the final summary, including how many ran in a narrowed selection.
pub fn testSummary(output: []const u8) ?TestSummary {
    const trimmed = std.mem.trimEnd(u8, output, "\n");
    const last = trimmed[if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |i| i + 1 else 0..];
    if (std.mem.indexOf(u8, last, " of ")) |at| return narrowedSummary(last, at);
    var words = std.mem.splitScalar(u8, last, ' ');
    var counts: [3]usize = undefined;
    for (&counts, 0..) |*count, i| {
        const digits = words.next() orelse return null;
        if (!isNumber(digits)) return null;
        count.* = std.fmt.parseInt(usize, digits, 10) catch return null;
        const label = switch (i) {
            0 => if (count.* == 1) "test:" else "tests:",
            1 => "passed,",
            else => "failed",
        };
        if (!std.mem.eql(u8, words.next() orelse return null, label)) return null;
    }
    if (words.next() != null or counts[1] > counts[0] or counts[0] - counts[1] != counts[2]) return null;
    return .{ .total = counts[0], .passed = counts[1] };
}

fn narrowedSummary(line: []const u8, of: usize) ?TestSummary {
    const total = std.fmt.parseInt(usize, line[0..of], 10) catch return null;
    const scope = std.mem.indexOf(u8, line, " tests (") orelse return null;
    if (scope < of + " of ".len) return null;
    const eligible = std.fmt.parseInt(usize, line[of + " of ".len .. scope], 10) catch return null;
    if (total > eligible) return null;
    const verdict = std.mem.lastIndexOf(u8, line, "): ") orelse return null;
    if (verdict <= scope) return null;
    const passed_until = std.mem.indexOfPos(u8, line, verdict + 3, " passed") orelse return null;
    const passed = std.fmt.parseInt(usize, line[verdict + 3 .. passed_until], 10) catch return null;
    if (passed > total) return null;
    const rest = line[passed_until + " passed".len ..];
    if (passed == total) {
        if (rest.len != 0) return null;
    } else {
        if (!std.mem.startsWith(u8, rest, ", ") or !std.mem.endsWith(u8, rest, " failed")) return null;
        const failed = std.fmt.parseInt(usize, rest[2 .. rest.len - " failed".len], 10) catch return null;
        if (failed != total - passed) return null;
    }
    return .{ .total = total, .passed = passed };
}

fn isNumber(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

test kindMismatch {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ran = "pass  a.test.kova \"x\"\nFAIL  a.test.kova \"lib.kova:1:2: error[y]\"\n      a.kova:3:4: error[z]: in a test's output\n2 tests: 1 passed, 1 failed\n";
    const rejected = "a.kova:3:4: error[mismatch]: wrong\n    let x = 1\n    ^\n\n1 error\n";
    const formatted = "a.kova:1:1: error[format]: this file is not formatted\n\n1 error\n";
    const no_tests = "0 tests: 0 passed, 0 failed\n";
    const link_failed = "error: `cc` failed on the library's object; " ++ @import("../bug_report.zig").report ++ "\n";

    try std.testing.expectEqual(null, try kindMismatch(arena, "moves", ran));
    try std.testing.expectEqual(null, try kindMismatch(arena, "one", "1 test: 1 passed, 0 failed\n"));
    try std.testing.expectEqualStrings("`moves` is a running case but the compiler rejected it with 1 error; a case that shows errors is named `err_…`", (try kindMismatch(arena, "moves", rejected)).?);
    try std.testing.expect(try kindMismatch(arena, "moves", formatted) != null);
    try std.testing.expect(try kindMismatch(arena, "moves", no_tests) != null);
    try std.testing.expect(try kindMismatch(arena, "moves", link_failed) != null);
    try std.testing.expect(try kindMismatch(arena, "moves", "1 tests: 1 passed, 0 failed\n") != null);

    try std.testing.expectEqual(null, try kindMismatch(arena, "err_moves", rejected));
    try std.testing.expect(try kindMismatch(arena, "err_moves", ran) != null);
    try std.testing.expect(try kindMismatch(arena, "err_moves", link_failed) != null);

    for ([_][]const u8{ "fmt_if", "dev_match" }) |name| {
        for ([_][]const u8{ ran, rejected, no_tests }) |output| {
            try std.testing.expectEqual(null, try kindMismatch(arena, name, output));
        }
    }
}

/// The copy of the case `name` a development build and a `check` line of `tests.txt` run in,
/// `<tmp>/dev-copy/<name>`, made at its first use in `copy`: a development build and
/// `kova check --apply` may write the case's files.
pub fn devCopy(r: *Runner, case_dir: Io.Dir, name: []const u8, copy: *?Io.Dir) !Io.Dir {
    if (copy.*) |d| return d;
    const copies = try std.fs.path.join(r.arena, &.{ r.tmp, "dev-copy" });
    try Io.Dir.cwd().createDirPath(r.io, copies);
    const path = try std.fs.path.join(r.arena, &.{ copies, name });
    _ = try copyCase(r.arena, r.io, case_dir, path, r.trace != null);
    copy.* = try Io.Dir.cwd().openDir(r.io, path, .{});
    return copy.*.?;
}

test "a development copy keeps its case's directory name" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cases/calc");
    try tmp.dir.writeFile(io, .{ .sub_path = "cases/calc/calc.kova", .data = "" });
    var r: Runner = undefined;
    r.arena = arena_state.allocator();
    r.io = io;
    r.tmp = try tmp.dir.realPathFileAlloc(io, ".", r.arena);
    var case_dir = try tmp.dir.openDir(io, "cases/calc", .{});
    defer case_dir.close(io);
    var copy: ?Io.Dir = null;
    const made = try devCopy(&r, case_dir, "calc", &copy);
    defer made.close(io);
    const path = try made.realPathFileAlloc(io, ".", r.arena);
    try std.testing.expectEqualStrings("calc", std.fs.path.basename(path));
    try made.access(io, "calc.kova", .{});
    // Asked again, it is the same copy.
    try std.testing.expectEqual(made.handle, (try devCopy(&r, case_dir, "calc", &copy)).handle);
}

const Copy = struct { names: []const []const u8, texts: []const []const u8 };

/// Copies a case, every file of it, to a new directory `tmp`, and returns the names and texts
/// of its `.kova` files, each named by its path, as `src/text/words.kova`. The data files a case's
/// tests and runs read, as `sample.txt` or `pages/`, are copied too, so a `dev_` case sees
/// what a release build in the case's own directory does.
fn copyCase(arena: Allocator, io: Io, case_dir: Io.Dir, tmp: []const u8, keep_mtime: bool) !Copy {
    const cwd = Io.Dir.cwd();
    try cwd.createDir(io, tmp, .default_dir);
    var dir = try cwd.openDir(io, tmp, .{});
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var texts: std.ArrayList([]const u8) = .empty;
    try copyDir(arena, io, case_dir, dir, "", false, keep_mtime, &names, &texts);
    return .{ .names = names.items, .texts = texts.items };
}

/// Copies the files in `rel` below `from` to the same path below `to`, then those of each
/// directory in it, adding each `.kova` file's path and text outside of testdata/.
fn copyDir(arena: Allocator, io: Io, from: Io.Dir, to: Io.Dir, rel: []const u8, fixture_dir: bool, keep_mtime: bool, names: *std.ArrayList([]const u8), texts: *std.ArrayList([]const u8)) !void {
    var dir = try from.openDir(io, if (rel.len == 0) "." else rel, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const path = if (rel.len == 0) try arena.dupe(u8, entry.name) else try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel, entry.name });
        const fixture = fixture_dir or std.mem.eql(u8, entry.name, "testdata");
        if (entry.kind == .directory) {
            try to.createDir(io, path, .default_dir);
            try copyDir(arena, io, from, to, path, fixture, keep_mtime, names, texts);
            continue;
        }
        if (fixture and entry.kind == .sym_link) {
            var target: [Io.Dir.max_path_bytes]u8 = undefined;
            const len = try from.readLink(io, path, &target);
            try to.symLink(io, target[0..len], path, .{});
            continue;
        }
        // Other links are copied as the files they name, so the copy lacks nothing the case reads.
        if (entry.kind != .file and entry.kind != .sym_link) continue;
        const x = !fixture and std.mem.endsWith(u8, entry.name, ".kova");
        const text = try from.readFileAlloc(io, path, arena, .unlimited);
        try to.writeFile(io, .{ .sub_path = path, .data = text });
        // A C source or header in the copy can expose its mtime via __TIMESTAMP__.
        if (keep_mtime) try to.setTimestamps(io, path, .{ .modify_timestamp = .init((try from.statFile(io, path, .{})).mtime) });
        if (!x) continue;
        try names.append(arena, path);
        try texts.append(arena, text);
    }
}

/// Check that the first pass rewrites exactly the files flagged by `kova test --release`,
/// or nothing in a development case (no release output). The second pass rewrites nothing.
/// Development and formatter cases exercise real writes; other cases use in-memory writes.
/// With real writes, `changes` gets a section for each file the first pass rewrote, by name:
/// `format: <name>` and the rewrite's diff, which `error[format]` shows only the start of.
pub fn checkRewrite(r: *Runner, case_dir: Io.Dir, tmp: []const u8, env: *const std.process.Environ.Map, release_output: ?[]const u8, real_writes: bool, changes: *Io.Writer.Allocating) !?[]const u8 {
    const measured = r.startAction(.format, null);
    defer Runner.Action.finish(measured);
    const arena = r.arena;
    const io = r.io;
    const copy = try copyCase(arena, io, case_dir, tmp, r.trace != null);
    var dir = try Io.Dir.cwd().openDir(io, tmp, .{});
    defer dir.close(io);

    const args: []const []const u8 = if (real_writes) &.{ r.kova, "check", r.target } else &.{ r.kova, "check", "--internal-format-probe", r.target };
    const first = try r.run(.{ .argv = args, .cwd = .{ .dir = dir }, .environ_map = env });
    if (first.stderr.len > 0) return try std.fmt.allocPrint(arena, "kova check wrote to stderr:\n{s}", .{first.stderr});
    if (!real_writes and !first.term.success()) {
        if (first.stdout.len > 0) return std.mem.trimEnd(u8, first.stdout, "\n");
        return try std.fmt.allocPrint(arena, "format probe failed (exit: {s})", .{try status(arena, first.term)});
    }
    const formatted: [][]const u8 = if (real_writes) try arena.alloc([]const u8, copy.names.len) else &.{};
    var listed_paths: usize = 0;
    for (copy.names, copy.texts, 0..) |name, original, k| {
        const listed = if (real_writes)
            hasLine(first.stdout, try std.fmt.allocPrint(arena, "formatted  {s}", .{name})) or hasLine(first.stdout, try std.fmt.allocPrint(arena, "typed  {s}", .{name}))
        else
            hasLine(first.stdout, name);
        if (real_writes) {
            formatted[k] = try dir.readFileAlloc(io, name, arena, .unlimited);
            const changed = !std.mem.eql(u8, original, formatted[k]);
            if (changed != listed) return try std.fmt.allocPrint(arena, "kova check {s} {s} but {s} it", .{ if (changed) "rewrote" else "didn't rewrite", name, if (listed) "listed" else "didn't list" });
        }
        listed_paths += @intFromBool(listed);
        if (release_output) |output| {
            const flagged = hasRewriteError(output, name);
            if (listed != flagged) return try std.fmt.allocPrint(arena, "kova check {s} {s}, but kova test --release {s} it", .{ if (listed) "rewrote" else "didn't rewrite", name, if (flagged) "reported" else "didn't report" });
        } else if (listed) {
            return try std.fmt.allocPrint(arena, "kova check rewrote {s}; development case fixtures must not need a rewrite", .{name});
        }
    }
    if (!real_writes) {
        // The probe emits one newline-terminated record per rewritten fixture file.
        // Do not accept extra or duplicate names that the file-by-file comparison missed.
        if ((first.stdout.len > 0 and !std.mem.endsWith(u8, first.stdout, "\n")) or
            std.mem.countScalar(u8, first.stdout, '\n') != listed_paths) return "format probe listed unexpected rewrite paths";
        return null;
    }

    const order = try arena.alloc(usize, copy.names.len);
    for (order, 0..) |*o, k| o.* = k;
    std.mem.sort(usize, order, copy.names, struct {
        fn less(names: []const []const u8, a: usize, b: usize) bool {
            return std.mem.lessThan(u8, names[a], names[b]);
        }
    }.less);
    for (order) |k| {
        if (std.mem.eql(u8, copy.texts[k], formatted[k])) continue;
        try changes.writer.print("{s}{s}\n", .{ format_header, copy.names[k] });
        const start = changes.written().len;
        try diff.writeHunks(&changes.writer, try diff.diff(arena, copy.texts[k], formatted[k]), 2, "    ");
        if (changes.written().len == start) try changes.writer.writeAll("    (only the line endings differ)\n");
    }

    const second = try r.run(.{ .argv = &.{ r.kova, "check", r.target }, .cwd = .{ .dir = dir }, .environ_map = env });
    if (rewriteNotice(second.stdout) != null) return "a second kova check rewrote a file";
    for (copy.names, formatted) |name, text| {
        const again = try dir.readFileAlloc(io, name, arena, .unlimited);
        if (!std.mem.eql(u8, text, again)) return try std.fmt.allocPrint(arena, "a second kova check changed {s}", .{name});
    }
    return null;
}

/// The first line on which `kova check` announces a source rewrite.
pub fn rewriteNotice(text: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "formatted  ") or std.mem.startsWith(u8, line, "typed  ")) return line;
    }
    return null;
}

fn hasLine(text: []const u8, line: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        if (std.mem.eql(u8, l, line)) return true;
    }
    return false;
}

/// Whether `output` has an `error[format]` or an `error[untyped-local]` for the file `name`.
fn hasRewriteError(output: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, output, '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(u8, l, name) and l.len > name.len and l[name.len] == ':' and
            (std.mem.indexOf(u8, l, ": error[format]: ") != null or std.mem.indexOf(u8, l, ": error[untyped-local]: ") != null)) return true;
    }
    return false;
}

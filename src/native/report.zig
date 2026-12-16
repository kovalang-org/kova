//! Native build declines and program fault reporting for cases.
pub const checked_heap = "--internal-checked-heap";
pub const decline_status = 125;
pub const test_blocked = "native test blocked: ";
pub const run_blocked = "native run blocked: ";
pub const build_blocked = "native build blocked: ";

// A signal is otherwise returned as an ordinary exit code (128 + signal).
// Only the case runner asks the driver to distinguish the two.
pub const report_run_fault = "--internal-report-run-fault";
pub const run_fault = "\nnative program crashed\n";

// Set in a build's environment, it compiles and links the C of every module of `std` with C,
// not only those the program calls: the case runner builds a program so before its cases
// start, so the C objects they share are in its cache and no case's time counts them.
pub const every_std_c = "KOVA_INTERNAL_EVERY_STD_C";

// Set in a build's environment, a system link for the host's Linux compiles the runtime from its
// source with the build's C compiler, `$CC`'s flags included, as a sanitized build does, instead
// of taking the install's object: the native probes whose fixtures reach into the runtime (a
// define such as `KOVA_INTERNAL_IO_WORKERS`, a header forced in, ThreadSanitizer through `$CC`)
// set it. No user's `$CC` reaches the runtime without it.
pub const runtime_source = "KOVA_INTERNAL_RUNTIME_SOURCE";

const std = @import("std");
const diag = @import("../diag.zig");

/// Why a build or run was declined.
pub const Reason = struct {
    text: []const u8,
    loc: ?diag.Loc = null,
    function: ?[]const u8 = null,
};

pub const Command = enum { build, run, @"test" };

/// The decline's line, which the case runner and the tools read (`blocker`), then where to
/// report it on a line of its own.
pub fn writeBlocked(w: *std.Io.Writer, command: Command, reason: Reason) std.Io.Writer.Error!void {
    if (reason.loc) |loc| try w.print("{s}:{d}:{d}: ", .{ loc.file, loc.line, loc.col });
    try w.print("native {s} blocked", .{@tagName(command)});
    if (reason.function) |name| try w.print(" in {s}", .{name});
    try w.print(": {s}\n", .{reason.text});
    try w.writeAll(decline_note);
}

const bug_report = @import("../bug_report.zig");
pub const decline_note = "note: kova checked this code but can't build it; " ++ bug_report.report ++ bug_report.what_to_send ++ "\n";

/// A signal that ends a process, as `std.process` reports it.
pub const Signal = @FieldType(std.process.Child.Term, "signal");
const hard_faults = [_]Signal{ .SEGV, .ILL, .BUS, .FPE, .TRAP };

pub fn hardFault(sig: Signal) bool {
    return std.mem.indexOfScalar(Signal, &hard_faults, sig) != null;
}

pub fn runFault(term: std.process.Child.Term, text: []const u8) bool {
    if (term == .signal) return hardFault(term.signal);
    if (term != .exited or !std.mem.endsWith(u8, text, run_fault)) return false;
    for (hard_faults) |sig| if (term.exited == 128 + @backingInt(sig)) return true;
    return false;
}

test runFault {
    try std.testing.expect(runFault(.{ .signal = .SEGV }, ""));
    try std.testing.expect(!runFault(.{ .signal = .INT }, ""));
    try std.testing.expect(runFault(.{ .exited = 139 }, "no final newline" ++ run_fault));
    try std.testing.expect(!runFault(.{ .exited = 139 }, "ordinary exit"));
    try std.testing.expect(!runFault(.{ .exited = 0 }, run_fault));
}

/// Exit 125 alone is not enough: a user program may return it as well.
pub fn blocker(term: std.process.Child.Term, text: []const u8, prefix: []const u8) ?[]const u8 {
    if (term != .exited or term.exited != decline_status) return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    const subject = prefix[0 .. prefix.len - ": ".len];
    while (lines.next()) |line| {
        const tail = afterSubject(line, subject) orelse continue;
        if (std.mem.startsWith(u8, tail, ": ") and tail.len > 2) return line;
        if (std.mem.startsWith(u8, tail, " in ")) {
            const sep = std.mem.indexOf(u8, tail, ": ") orelse continue;
            if (sep > 4 and tail.len > sep + 2) return line;
        }
    }
    return null;
}

fn afterSubject(line: []const u8, subject: []const u8) ?[]const u8 {
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, line, start, subject)) |i| {
        if (i == 0 or sourcePrefix(line[0..i])) return line[i + subject.len ..];
        start = i + subject.len;
    }
    return null;
}

fn sourcePrefix(prefix: []const u8) bool {
    if (!std.mem.endsWith(u8, prefix, ": ")) return false;
    var parts = std.mem.splitBackwardsScalar(u8, prefix[0 .. prefix.len - 2], ':');
    for (0..2) |_| {
        const number = parts.next() orelse return false;
        if (number.len == 0) return false;
        for (number) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return parts.rest().len != 0;
}

test blocker {
    const expectEqual = std.testing.expectEqual;
    const declined: std.process.Child.Term = .{ .exited = decline_status };
    const text = "earlier diagnostics\n" ++ test_blocked ++ "first\tlabel\n" ++ test_blocked ++ "next\tlabel\n";
    try std.testing.expectEqualStrings(test_blocked ++ "first\tlabel", blocker(declined, text, test_blocked).?);
    try expectEqual(null, blocker(.{ .exited = 1 }, text, test_blocked));
    try expectEqual(null, blocker(declined, "nothing blocked\n", run_blocked));
    try expectEqual(null, blocker(declined, run_blocked ++ "\n", run_blocked));
    const located = "source:part.kova:21:6: native build blocked in first: cannot call this function (native build blocked)";
    try std.testing.expectEqualStrings(located, blocker(declined, located ++ "\n", build_blocked).?);
    try expectEqual(null, blocker(.{ .exited = 1 }, located, build_blocked));
    try expectEqual(null, blocker(declined, "note: native build blocked in first: nope", build_blocked));
}

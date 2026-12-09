//! Internal C symbols. The role is a fixed prefix, never taken from source. For a
//! tuple of components, every component before the last is length-framed. The last
//! consumes the rest of the identifier. Neither underscores nor digits in the input
//! can impersonate a boundary. A component must itself be a C identifier fragment.
//! C ABI spellings are not mangled here.
const std = @import("std");
const Writer = std.Io.Writer;

pub const Role = enum {
    cb_entry_,
    cb_import_,
    cb_side_,
    c_call_,
    ptr_call_,
    export_,
};

pub fn name(role: Role, parts: anytype) Name(@TypeOf(parts)) {
    return .{ .role = role, .parts = parts };
}

fn Name(comptime Parts: type) type {
    return struct {
        role: Role,
        parts: Parts,

        pub fn format(n: @This(), w: *Writer) Writer.Error!void {
            try write(w, n.role, n.parts);
        }
    };
}

/// A tuple ends in one identifier fragment (a string, integer or formatter).
/// Earlier components are strings so their byte lengths are known without allocating.
pub fn write(w: *Writer, role: Role, parts: anytype) Writer.Error!void {
    try w.writeAll("kova_");
    try w.writeAll(@tagName(role));
    inline for (parts, 0..) |part, i| {
        if (i + 1 == parts.len) {
            if (@typeInfo(@TypeOf(part)) == .int or @typeInfo(@TypeOf(part)) == .comptime_int) {
                try w.print("{d}", .{part});
            } else if (@typeInfo(@TypeOf(part)) == .pointer) {
                try w.writeAll(part);
            } else {
                try part.format(w);
            }
        } else {
            try frame(w, part);
        }
    }
}

pub fn frame(w: *Writer, bytes: []const u8) Writer.Error!void {
    try w.print("{d}_{s}", .{ bytes.len, bytes });
}

fn takeFrame(rest: *[]const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, rest.*, '_').?;
    const len = std.fmt.parseInt(usize, rest.*[0..end], 10) catch unreachable;
    const bytes = rest.*[end + 1 ..][0..len];
    rest.* = rest.*[end + 1 + len ..];
    return bytes;
}

test "symbol components cannot impersonate boundaries" {
    const a = std.testing.allocator;
    const one = try std.fmt.allocPrint(a, "{f}", .{name(.c_call_, .{ "read__fn", "a" })});
    defer a.free(one);
    const two = try std.fmt.allocPrint(a, "{f}", .{name(.c_call_, .{ "read", "fn__a" })});
    defer a.free(two);
    try std.testing.expectEqualStrings("kova_c_call_8_read__fna", one);
    try std.testing.expectEqualStrings("kova_c_call_4_readfn__a", two);
}

test "frames handle leading digits and long identifier fragments" {
    const a = std.testing.allocator;
    // The first argument's C spelling can start with digits (a qualified type).
    var out: Writer.Allocating = .init(a);
    defer out.deinit();
    const buf: [4096]u8 = @splat('a');
    const long = &buf;
    try frame(&out.writer, "12_a_b");
    try frame(&out.writer, long);
    try frame(&out.writer, "u8");
    var rest: []const u8 = out.written();
    try std.testing.expectEqualStrings("12_a_b", takeFrame(&rest));
    try std.testing.expectEqualStrings(long, takeFrame(&rest));
    try std.testing.expectEqualStrings("u8", takeFrame(&rest));
    try std.testing.expectEqualStrings("", rest);
}

//! A body's row of the development PC table (`struct kova_pc_func` in
//! `runtime/core/trace.h`), the same on every target: the calls it makes, each
//! return offset with its line, and under the checking heap its raw-pointer
//! accesses, each start offset with its line, gathered while encoding, then
//! written beside the code as the fragment's third section.
const std = @import("std");
const G = @import("../core/graph.zig");
const image = @import("../native/image.zig");

/// No line: before a body's first, or a field of a relative offset that
/// would name itself.
pub const none: u32 = std.math.maxInt(u32);
/// A row's flags: the walk ends at a frame that returns into this body; its
/// details list raw-pointer accesses after its calls.
const stop: u32 = 1;
const with_accesses: u32 = 2;

/// The body's calls, when they go into its PC table: each call's return
/// offset and the data offset of its line's text (`none` for none), the
/// latest line in emission order unless `next` names the call's own.
pub const Calls = struct {
    on: bool,
    list: std.ArrayList([2]u32) = .empty,
    /// The raw-pointer accesses: each one's start offset and its line's text.
    accesses: std.ArrayList([2]u32) = .empty,
    site: u32 = none,
    next: ?u32 = null,

    /// The call just encoded returns to `ret`: its line in the table.
    pub fn called(c: *Calls, a: std.mem.Allocator, ret: usize) !void {
        if (c.on) try c.list.append(a, .{ @intCast(ret), c.next orelse c.site });
        c.next = null;
    }

    /// A raw-pointer access whose code starts at `start`, its line at `at` in the data.
    pub fn access(c: *Calls, a: std.mem.Allocator, start: usize, at: u32) !void {
        if (c.on) try c.accesses.append(a, .{ @intCast(start), at });
    }

    /// A call's line, at `at` in the data: a call that records its line in
    /// the frame also names the line of every call after it without its own.
    pub fn note(c: *Calls, site: G.Site, at: u32) void {
        if (site.recordsFrame()) c.site = at;
        if (!site.inherited and site.line != 0) c.next = at;
    }
};

/// What the row is written into: the fragment's code (section 0) and data
/// (section 1), and the target's 32-bit PC-relative fixup.
pub const Body = struct {
    a: std.mem.Allocator,
    code_size: usize,
    data: *std.ArrayList(u8),
    data_alignment: *u32,
    symbols: *std.ArrayList(image.Symbol),
    fixups: *std.ArrayList(image.Fixup),
    rel32: image.Kind,
};

/// The row, section 2: the code's start and the row's details in the data,
/// each relative to its own field, the code's size and flags. The details
/// (`struct kova_pc_info`): the name (none for `std`), the count of calls,
/// then per call its return offset and its line; with accesses, then their
/// count, then per access its start offset and its line; each text relative
/// to its own field. A row without accesses is as it was before there were
/// any, so only a checking-heap build's table grows. A stop row has no details.
pub fn row(out: std.mem.Allocator, b: Body, calls: *const Calls, trace: G.Trace) ![]const u8 {
    const bytes = try out.alloc(u8, 16);
    @memset(bytes, 0);
    const accesses = calls.accesses.items;
    std.mem.writeInt(u32, bytes[4..8], @intCast(b.code_size), .little);
    std.mem.writeInt(u32, bytes[12..16], (if (trace == .stop) stop else 0) | (if (accesses.len != 0) with_accesses else 0), .little);
    try b.symbols.append(b.a, .{ .linkage = .{ .local = .{ .section = 0, .offset = 0, .size = 0 } } });
    try b.fixups.append(b.a, .{ .section = 2, .offset = 0, .symbol = b.symbols.items.len - 1, .kind = b.rel32 });
    if (trace != .linked) return bytes;
    const name: ?u32 = if (trace.linked) |text| at: {
        const at: u32 = @intCast(b.data.items.len);
        try b.data.appendSlice(b.a, text);
        try b.data.append(b.a, 0);
        break :at at;
    } else null;
    try b.data.appendNTimes(b.a, 0, std.mem.alignForward(usize, b.data.items.len, 4) - b.data.items.len);
    b.data_alignment.* = @max(b.data_alignment.*, 4);
    const info: u32 = @intCast(b.data.items.len);
    const after_calls = 8 + 8 * calls.list.items.len;
    const size = after_calls + if (accesses.len != 0) 4 + 8 * accesses.len else 0;
    try b.data.appendNTimes(b.a, 0, size);
    if (name) |at| std.mem.writeInt(i32, b.data.items[info..][0..4], relative(at, info), .little);
    entries(b.data.items, info + 4, calls.list.items);
    if (accesses.len != 0) entries(b.data.items, @intCast(info + after_calls), accesses);
    try b.symbols.append(b.a, .{ .linkage = .{ .local = .{ .section = 1, .offset = info, .size = size } } });
    try b.fixups.append(b.a, .{ .section = 2, .offset = 8, .symbol = b.symbols.items.len - 1, .kind = b.rel32 });
    return bytes;
}

/// At `at` in `data`, the count of `list`, then per entry its offset and its
/// line, the text relative to its own field.
fn entries(data: []u8, at: u32, list: []const [2]u32) void {
    std.mem.writeInt(u32, data[at..][0..4], @intCast(list.len), .little);
    for (list, 0..) |c, k| {
        const entry: u32 = @intCast(at + 4 + 8 * k);
        std.mem.writeInt(u32, data[entry..][0..4], c[0], .little);
        if (c[1] != none) std.mem.writeInt(i32, data[entry + 4 ..][0..4], relative(c[1], entry + 4), .little);
    }
}

fn relative(to: u32, from: u32) i32 {
    return @intCast(@as(i64, to) - @as(i64, from));
}

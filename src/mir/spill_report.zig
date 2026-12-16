//! Opt-in metadata for counting the selected instructions of each emitted body.
//! The benchmark tool decodes the bytes offline; there is no program instrumentation.
const std = @import("std");
const image = @import("../native/image.zig");
const Allocator = std.mem.Allocator;

pub const prefix = "--internal-spills=";
pub threadlocal var active: ?*std.Io.Writer = null;

pub const Body = struct {
    const Slot = struct { offset: i32, bytes: usize };
    const Block = struct { id: usize, start: usize, end: usize, weight: u64 };

    pub const Edit = struct {
        offset: usize,
        kind: enum { move, reload, spill },
    };

    edits: std.ArrayList(Edit) = .empty,
    slots: std.ArrayList(Slot) = .empty,
    blocks: std.ArrayList(Block) = .empty,
    /// The allocation the body got: `full`, `fast` (a development build), or
    /// fast mode in a release build: `budget` (past full mode's) or `retreat`.
    mode: []const u8 = "fast",

    pub fn spill(b: *Body, a: Allocator, offset: i32, bytes: usize) Allocator.Error!void {
        try b.slots.append(a, .{ .offset = offset, .bytes = bytes });
    }

    /// `weight`: the block's, from its loop depth.
    pub fn block(b: *Body, a: Allocator, id: usize, start: usize, end: usize, weight: u64) Allocator.Error!void {
        if (start != end) try b.blocks.append(a, .{ .id = id, .start = start, .end = end, .weight = weight });
    }

    pub fn write(b: *const Body, symbol: ?image.Name, code: []const u8) Allocator.Error!void {
        b.writeRow(active.?, symbol, code) catch return error.OutOfMemory;
    }

    fn writeRow(b: *const Body, w: *std.Io.Writer, symbol: ?image.Name, code: []const u8) std.Io.Writer.Error!void {
        // Keep the instruction bytes packed as hex, not a JSON array of bytes.
        try w.print("{{\"code\":\"{x}\",\"body\":", .{code});
        try std.json.Stringify.value(.{
            .key = null,
            .symbol = if (symbol) |sym| sym.spelling else null,
            .scope = if (symbol) |sym| sym.scope else null,
            .slots = b.slots.items,
            .blocks = b.blocks.items,
            .edits = b.edits.items,
            .mode = b.mode,
        }, .{}, w);
        try w.writeAll("}\n");
    }
};

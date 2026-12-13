//! Build and load the target-only C declaration tables of embedded `std`.
//! Only math qualifies: plain prototypes, no includes or macros to probe. The other
//! headers include `stdint.h`, whose bundled copy can include_next a system header.

const std = @import("std");
const header = @import("c_header.zig");
const wire = @import("c_header_wire.zig");
const Target = @import("target.zig").Target;

const path = "std/math/c.h";
const Entry = struct { target: Target, table: []const u8 };

/// Restrict the vocabulary, not just `#`: `%:include` also reads files, and
/// predefined macros can depend on the host even without a directive.
fn plainPrototypes(text: []const u8) bool {
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "//")) continue;
        var words = std.mem.tokenizeAny(u8, line, " \t(),;");
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, "double") or std.mem.eql(u8, word, "x") or std.mem.eql(u8, word, "y")) continue;
            const name = std.mem.cutPrefix(u8, word, "kova_math_") orelse return false;
            if (std.mem.indexOfNone(u8, name, "abcdefghijklmnopqrstuvwxyz0123456789_") != null) return false;
        }
    }
    return true;
}

test plainPrototypes {
    try std.testing.expect(!plainPrototypes("%:include <stddef.h>"));
    try std.testing.expect(!plainPrototypes("double kova_math_sin(__SIZE_TYPE__ x);"));
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const text = @embedFile(path);
    const root = std.fs.path.dirname(path).?;
    var out: wire.Encoder = .{ .a = arena, .root = root };
    try out.write([]const u8, text, 0);
    if (plainPrototypes(text)) {
        for (Target.all) |target| {
            if (!target.codegen()) continue;
            const table = try header.readTraced(arena, init.io, null, target, path, text, &.{}, null);
            if (table.errors.len != 0) continue;
            try out.write(Entry, .{ .target = target, .table = try wire.writeTable(arena, root, &table) }, 0);
        }
    }
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = out.bytes.items });
}

/// Locations in the returned wire table are relative to the header's directory.
pub fn lookup(arena: std.mem.Allocator, target: Target, shown: []const u8, text: []const u8) !?[]const u8 {
    if (!std.mem.eql(u8, shown, path)) return null;
    var in = wire.Decoder.init(arena, @embedFile("std_c_tables"), "");
    if (!std.mem.eql(u8, try in.read([]const u8, 0), text)) return null;
    while (in.rest.len != 0) {
        const entry = try in.read(Entry, 0);
        if (entry.target.eql(target)) return entry.table;
    }
    return null;
}

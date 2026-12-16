//! Read the embedded C declaration tables of std, one per target.
const std = @import("std");
const wire = @import("c_header_wire.zig");
const Target = @import("target.zig").Target;

pub const PerTarget = struct { target: Target, table: []const u8 };
/// One `c.h`: its path as shown (`std/crypto/c.h`), its text, and its tables, locations
/// relative to its directory.
pub const Module = struct { shown: []const u8, text: []const u8, tables: []const PerTarget };

/// The embedded table of the `c.h` shown as `shown` for `target`, its locations relative to the
/// header's directory; null where that header's text isn't `text`.
pub fn lookup(arena: std.mem.Allocator, target: Target, shown: []const u8, text: []const u8) !?[]const u8 {
    var in = wire.Decoder.init(arena, @embedFile("std_c_tables"), "");
    while (in.rest.len != 0) {
        const m = try in.read(Module, 0);
        if (!std.mem.eql(u8, m.shown, shown)) continue;
        if (!std.mem.eql(u8, m.text, text)) return null;
        for (m.tables) |t| if (t.target.eql(target)) return t.table;
        return null;
    }
    return null;
}

//! Build and load the C declaration tables of embedded `std`'s `c.h`s, one per target.
//! Each is read for its target alone: its triple and Aro's builtin headers, never a
//! machine's include directories, `CPATH`, SDK or CPU. So `std`'s C declarations are a
//! function of the compiler and the target, and the packs and declarations image written
//! on one machine match on every other (`driver/std_units.zig`, `StdC`).
//!
//! The objects those declarations call agree with them on any machine: the install's are
//! built by Zig for the target with the C library headers Zig carries, and where a build
//! compiles `std`'s C itself, with the machine's C compiler and headers (a program with C
//! of its own, a sanitizer), it compiles the `c.h`'s side file with them too, whose
//! assertions fail the build on any type that reads otherwise there (`c_side.zig`). The
//! headers only give `<stdint.h>` and `<stddef.h>` types, whose ABI the target fixes.

const std = @import("std");
const header = @import("c_header.zig");
const wire = @import("c_header_wire.zig");
const Target = @import("target.zig").Target;

const PerTarget = struct { target: Target, table: []const u8 };
/// One `c.h`: its path as shown (`std/crypto/c.h`), its text, and its tables, locations
/// relative to its directory.
const Module = struct { shown: []const u8, text: []const u8, tables: []const PerTarget };

/// `c.h`'s table for `target`, as embedded, and as a check reads it where none is (`--std`,
/// a target `kova` makes no code for): the names are those after `c::` in the module's files.
pub fn read(arena: std.mem.Allocator, io: std.Io, target: Target, path: []const u8, text: []const u8, names: []const []const u8) !@import("c_header_table.zig").Table {
    return header.read(arena, io, null, target, path, text, names);
}

/// `kova-std-c-tables OUT (--module SHOWN HEADER KOVA...)...`
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cwd = std.Io.Dir.cwd();
    var out: wire.Encoder = .{ .a = arena, .root = "" };
    var i: usize = 2;
    while (i < args.len) {
        if (!std.mem.eql(u8, args[i], "--module") or i + 2 >= args.len) return error.Usage;
        const shown = args[i + 1];
        const text = try cwd.readFileAlloc(init.io, args[i + 2], arena, .unlimited);
        var names: std.ArrayList([]const u8) = .empty;
        i += 3;
        while (i < args.len and !std.mem.eql(u8, args[i], "--module")) : (i += 1) {
            try @import("lexer.zig").cNames(arena, try cwd.readFileAlloc(init.io, args[i], arena, .unlimited), &names);
        }
        const root = std.fs.path.dirname(shown).?;
        var tables: std.ArrayList(PerTarget) = .empty;
        // Those `kova` makes code for; a check for another reads the same way when it asks.
        for (Target.all) |target| if (target.codegen()) {
            const table = try read(arena, init.io, target, shown, text, names.items);
            for (table.errors) |e| std.debug.print("{s}:{d}:{d}: {s} ({s})\n", .{ e.file, e.line, e.col, e.message, target.name() });
            if (table.errors.len != 0) return error.StdHeader;
            // The table stands for the text alone: a header it includes beside it would be read
            // from where the build runs.
            if (table.files.len != 1) return error.StdHeaderIncludes;
            try tables.append(arena, .{ .target = target, .table = try wire.writeTable(arena, root, &table) });
        };
        try out.write(Module, .{ .shown = shown, .text = text, .tables = tables.items }, 0);
    }
    try cwd.writeFile(init.io, .{ .sub_path = args[1], .data = out.bytes.items });
}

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

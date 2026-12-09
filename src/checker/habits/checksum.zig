//! CRCs in Go, Python, Rust and Zig, and foreign map hashes.
const std = @import("std");
const ast = @import("../../ast.zig");
const diag = @import("../../diag.zig");
const FileScope = @import("../tables.zig").FileScope;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const oneOf = @import("../helpers.zig").isOneOf;
const eq = std.mem.eql;
const ImportRow = @import("types.zig").ImportRow;

pub const import_rows = [_]ImportRow{
    .{ .names = &.{"hash"}, .match = .bare_or_std, .fix = .{ .advice = "write `import std::checksum` to detect accidental corruption (`checksum::crc32(bytes)` or `checksum::crc32c(bytes)`), or `import std::crypto` for a cryptographic digest (`crypto::sha256(bytes)`)" } },
    .{ .names = &.{ "fnv", "xxhash" }, .match = .bare_or_std, .fix = .{ .advice = stable_fix } },
    .{ .names = &.{ "crc", "crc32", "crc32c", "crc32fast" }, .match = .bare_or_std, .fix = .{ .advice = "write `import std::checksum`: `checksum::crc32(bytes)` for IEEE CRC-32, or `checksum::crc32c(bytes)` for Castagnoli CRC-32C" } },
};

pub const stable_fix = "`x.hash()` is seeded per process; for a stable digest, write `checksum::crc32(bytes)` with `import std::checksum`, or `crypto::sha256(bytes)` with `import std::crypto` when the bytes may be chosen by an attacker";

pub const call_rows = [_]habits.Row{
    .{ .qualifiers = &.{ "hash", "zlib", "binascii", "crc32c" }, .names = &.{ "crc32", "crc32c" }, .handler = oneShot },
    .{ .qualifiers = &.{"crc32"}, .names = &.{ "ChecksumIEEE", "Update", "MakeTable" }, .handler = go },
    .{ .qualifiers = &.{ "crc32fast", "std.hash.Crc32" }, .names = &.{"hash"}, .handler = oneShot },
    .{ .qualifiers = &.{ "crc32fast.Hasher", "Hasher" }, .names = &.{"new"}, .handler = hasher },
    .{ .qualifiers = &.{ "fnv", "xxhash" }, .handler = stable },
    .{ .qualifiers = &.{""}, .names = &.{ "fnv", "xxhash" }, .handler = stable },
};

const path = "std::checksum";
const running_crc = "a running CRC-32 uses `Crc32` from `std::checksum`";

const Binding = @import("../tables.zig").FixModule;

fn binding(file: *const FileScope, arena: std.mem.Allocator) !Binding {
    return file.fixModule(arena, file.modules.find(path).?);
}

fn edit(s: habits.Shape, text: []const u8) Checker.Edit {
    var change = s.edit(text);
    change.import = path;
    return change;
}

const Crc = enum {
    crc32,
    crc32c,

    fn typeName(crc: Crc) []const u8 {
        return if (crc == .crc32c) "Crc32c" else "Crc32";
    }
};

fn stream(c: *Checker, bind: Binding, crc: Crc) ![]const u8 {
    return c.print("write `var h = {s}::{s}.new()`, `h->update(bytes)` for each piece in order, then `h.digest()`{s}", .{ bind.name, crc.typeName(), try bind.hint(c.arena) });
}

fn oneShot(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    const bind = try binding(c.file, c.arena);
    const crc: Crc = if (eq(u8, s.name, "crc32c")) .crc32c else .crc32;
    if (s.args.len == 2 and oneOf(s.qualifier, &.{ "zlib", "binascii" })) {
        for (s.args) |a| try c.argAlone(a);
        try c.report(s.missingAt(), "checksum-habit", try c.print("{s}: `new()` starts from empty bytes; a running CRC keeps its state between updates, not a seed argument", .{try s.missing(c)}), try stream(c, bind, crc));
        return true;
    }
    var exact = s.args.len == 1;
    for (s.args) |a| {
        const t = try c.argAloneType(a);
        const k = a.stripParens().kind;
        exact = exact and k != .borrow_mut and k != .give and
            (t == .string or (c.table.list.sliceItem(t) orelse c.table.list.itemsOf(t) orelse .err) == .u8);
    }
    const text = try c.print("{s}::{s}({s})", .{ bind.name, @tagName(crc), if (exact) c.source(s.args[0]) else "bytes" });
    const msg = try c.print("{s}: {s} of whole bytes is in `{s}`", .{ try s.missing(c), if (crc == .crc32) "CRC-32" else "CRC-32C", path });
    if (!exact) {
        try c.report(s.missingAt(), "checksum-habit", msg, try c.print("write `{s}`{s}", .{ text, try bind.hint(c.arena) }));
        return true;
    }
    try c.reportEdit(s.missingAt(), "checksum-habit", msg, edit(s, text));
    return true;
}

fn go(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    if (eq(u8, s.name, "ChecksumIEEE")) return oneShot(c, s);
    // The Go table selector is part of this habit, not a value to resolve separately.
    const make_table = eq(u8, s.name, "MakeTable");
    var polynomial: ?Crc = null;
    for (s.args, 0..) |a, i| {
        const table = if (make_table) i == 0 else i == 1;
        if (table) {
            const x = a.stripParens();
            if (x.kind == .field and x.kind.field.object.kind == .name and eq(u8, x.kind.field.object.kind.name, "crc32") and c.findLocal("crc32") == null and c.findConst("crc32") == null and !c.namesType("crc32")) {
                if (eq(u8, x.kind.field.name.text, "Castagnoli")) {
                    polynomial = .crc32c;
                    continue;
                }
                if (oneOf(x.kind.field.name.text, &.{ "IEEE", "IEEETable" })) {
                    polynomial = .crc32;
                    continue;
                }
            }
        }
        try c.argAlone(a);
    }
    const bind = try binding(c.file, c.arena);
    if (make_table) {
        const import = try bind.hint(c.arena);
        const fix = if (polynomial) |crc|
            try c.print("remove the table: write `{s}::{s}(bytes)`{s}", .{ bind.name, @tagName(crc), import })
        else
            try c.print("write `{s}::crc32(bytes)` for IEEE or `{s}::crc32c(bytes)` for Castagnoli{s}; other polynomials are not in `std::checksum`", .{ bind.name, bind.name, import });
        try c.report(s.missingAt(), "checksum-habit", try c.print("{s}: the CRC functions choose their own tables", .{try s.missing(c)}), fix);
    } else {
        const fix = try stream(c, bind, polynomial orelse .crc32);
        const recipe = if (polynomial != null) fix else try c.print("for an IEEE table, {s}; use `{s}::Crc32c` instead for Castagnoli; other polynomials are not in `std::checksum`", .{ fix, bind.name });
        try c.report(s.missingAt(), "checksum-habit", try c.print("{s}: `new()` starts from empty bytes; a running CRC keeps its state between updates, not a seed and a table", .{try s.missing(c)}), recipe);
    }
    return true;
}

fn hasher(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (c.src.in_std or !oneOf(s.qualifier, &.{ "crc32fast.Hasher", "crc32fast::Hasher" })) return false;
    for (s.args) |a| try c.argAlone(a);
    const bind = try binding(c.file, c.arena);
    const msg = try c.print("{s}: " ++ running_crc, .{try s.missing(c)});
    if (s.args.len == 0) {
        const text = try c.print("{s}::Crc32.new()", .{bind.name});
        try c.reportEdit(s.missingAt(), "checksum-habit", msg, edit(s, text));
    } else try c.report(s.missingAt(), "checksum-habit", msg, try stream(c, bind, .crc32));
    return true;
}

pub fn hasherTypeHabit(diags: *diag.List, file: *const FileScope, name: ast.Name) !void {
    const arena = diags.arena;
    const bind = try binding(file, arena);
    const ty = try diags.print("{s}::Crc32", .{bind.name});
    const fix = try diags.print("write `{s}`{s}", .{ ty, try bind.hint(arena) });
    var pieces = [_]diag.Piece{ .{ .start = name.start, .end = @intCast(name.start + name.text.len), .text = ty }, undefined };
    const count: usize = if (try bind.importLine(arena)) |line| blk: {
        pieces[1] = try file.importPiece(arena, line);
        break :blk 2;
    } else 1;
    try diags.addEdit(file.src, name.start, "unknown-type", "there is no type `crc32fast::Hasher`: " ++ running_crc, fix, try arena.dupe(diag.Piece, pieces[0..count]));
}

fn stable(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    for (s.args) |a| try c.argAlone(a);
    try c.report(s.missingAt(), "checksum-habit", try c.print("{s}: `std` has no FNV or xxHash", .{try s.missing(c)}), stable_fix);
    return true;
}

/// Go's standalone table selector, where no value or type owns the name `crc32`.
pub fn castagnoliHabit(c: *Checker, e: *const ast.Expr, qualifier: []const u8, name: []const u8) !bool {
    if (c.src.in_std or !eq(u8, qualifier, "crc32") or !eq(u8, name, "Castagnoli") or c.file.lookup(qualifier) != null) return false;
    const bind = try binding(c.file, c.arena);
    try c.report(e.start, "checksum-habit", "`crc32.Castagnoli` is not a value: CRC-32C chooses its own table", try c.print("write `{s}::crc32c(bytes)`{s}", .{ bind.name, try bind.hint(c.arena) }));
    return true;
}

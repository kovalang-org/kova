//! Prints the wire schema of the seam fixtures framed by `driver/fixture_rows.zig`
//! (codec: `checker/std_prefix_wire.zig`), by reflection over their declared row
//! types, for implementations that read or write those files. `PATH` writes the
//! schema there; `--check PATH` fails when PATH differs from it.
const std = @import("std");
const wire = @import("checker/std_prefix_wire.zig");
const diag = @import("diag.zig");
const tables = @import("checker/tables.zig");
const C = @import("checked.zig");
const c = @import("c_header_table.zig");
const front = @import("driver/front_fixture.zig");
const Io = std.Io;

const formats = .{
    .{ "front-N.ksf", front.ksf },
    .{ "front-N.ksd", front.ksd },
    .{ "core-N.ksc", @import("driver/core_fixture.zig").ksc },
    .{ "warm-0.ksw", @import("driver/warm_fixture.zig").ksw },
    .{ "link-I.ksl, archive-I.ksl", @import("driver/link_fixture.zig").ksl },
    .{ "system-I.ksx", @import("driver/system_fixture.zig").ksx },
};

const legend =
    \\# Wire schema of the seam fixtures, printed from the Zig row types by `zig build fixture-schema`. Do not edit.
    \\# Framing, objects and the eight-byte check: fixtures.md "Reading in another implementation".
    \\#
    \\# Each file: its magic and version byte, then its row sections in storage order (name, row type).
    \\# Each named type: `struct` fields in order; `enum T` values, written as T; `union T` variants, written as
    \\# the tag as T, then that variant's payload. `open` enums take any T. `row K` and `object K` give the
    \\# type's check key K: a row's check is Wyhash(seed = K ^ row index, payload), an object's
    \\# Wyhash(seed = K ^ byte offset in the object region, payload), both little endian.
    \\# `(N B)` is a fixed encoded width; none means it varies.
    \\#
    \\# Encodings:
    \\#   uN, iN       little endian in N bits rounded up to whole bytes; iN as its N-bit two's complement, zero-extended
    \\#   fN           the IEEE bit pattern as uN
    \\#   bool         one byte, 0 or 1
    \\#   void         nothing
    \\#   ?X           presence byte (0 or 1), then X when 1
    \\#   [N]X         N times X, no count
    \\#   []X          u32 count, then that many X; []u8 is the count and the raw bytes
    \\#   map{K, V}    u32 count, then that many K V pairs in the map's iteration order; a repeated key is malformed
    \\#   *X           u32 ordinal of an X object in the object directory
    \\#   ref X        u32 reference to an external X, bound through a file or C table row (its entry says how)
    \\#   run *X       u32 ordinal of a run object: u32 count, then that many *X; every empty run is one object
    \\# A pointer to a source or a C prototype is written as the tagged union `checker.std_prefix_wire.Bindings.Ref(X)`:
    \\# bound to a file or C table row, or a standalone object.
    \\
;

pub fn main(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    const check = args.len == 3 and std.mem.eql(u8, args[1], "--check");
    if (args.len != 2 and !check) {
        std.debug.print("usage: kova-fixture-schema [--check] PATH\n", .{});
        return 2;
    }
    const path = args[args.len - 1];
    var text: Io.Writer.Allocating = .init(a);
    try print(&text.writer);
    const want = text.written();
    const dir = Io.Dir.cwd();
    if (!check) {
        try dir.writeFile(init.io, .{ .sub_path = path, .data = want });
        return 0;
    }
    const have = dir.readFileAlloc(init.io, path, a, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    if (std.mem.eql(u8, have, want)) return 0;
    var line: usize = 1;
    const n = std.mem.indexOfDiff(u8, have, want).?;
    for (want[0..n]) |ch| line += @intFromBool(ch == '\n');
    std.debug.print("{s} differs from the fixture row types from line {d}; regenerate it with `zig build fixture-schema`\n", .{ path, line });
    return 1;
}

fn print(w: *Io.Writer) !void {
    try w.writeAll(legend);
    inline for (formats) |f| {
        const F = f[1];
        const info = @typeInfo(F.Rows).@"struct";
        try w.print("\n{s} {d}  {s}\n", .{ F.magic[0..3], F.magic[3], f[0] });
        inline for (info.field_names, info.field_types, 0..) |name, T, i|
            try w.print("  {[0]d: >2} {[1]s: <[2]}  {[3]s}\n", .{ i, name, comptime longest(info.field_names), comptime spell(T) });
    }
    try w.print("\nrun {s}  object 0x{x:0>16}\n", .{ comptime spell(@typeInfo(wire.Items).pointer.child), wire.typeKey(wire.Items) });
    inline for (closure.named) |T| try describe(w, T);
}

fn describe(w: *Io.Writer, comptime T: type) !void {
    try w.print("\n{s}  ", .{comptime nameOf(T)});
    if (comptime !has(closure.walked, T)) return w.print("external\n  {s}\n", .{comptime reference(T)});
    switch (@typeInfo(T)) {
        .@"enum" => |info| {
            try w.print("enum {s}{s}{s}\n", .{ comptime spell(info.tag_type), if (info.mode == .nonexhaustive) " open" else "", comptime size(T) });
            inline for (info.field_names, info.field_values) |name, value| try w.print("  {d} {s}\n", .{ value, name });
        },
        .@"union" => |info| {
            const Tag = info.tag_type.?;
            const pad = comptime longest(info.field_names);
            try w.print("union {s}{s}{s}\n", .{ comptime spell(@typeInfo(Tag).@"enum".tag_type), comptime size(T), comptime roles(T) });
            inline for (info.field_names, info.field_types) |name, P| {
                const value = @backingInt(@field(Tag, name));
                if (P == void) try w.print("  {d} {s}\n", .{ value, name }) else try w.print("  {[0]d} {[1]s: <[2]}  {[3]s}{[4]s}\n", .{ value, name, pad, comptime spell(P), comptime size(P) });
            }
        },
        .@"struct" => |info| {
            const pad = comptime longest(info.field_names);
            try w.print("struct{s}{s}\n", .{ comptime size(T), comptime roles(T) });
            inline for (info.field_names, info.field_types) |name, F| {
                const note = if (comptime wire.unplaced(T, name)) "  (each `at` written as file \"\", line 0, col 0)" else "";
                try w.print("  {[0]s: <[1]}  {[2]s}{[3]s}{[4]s}\n", .{ name, pad, comptime spell(F), comptime size(F), note });
            }
        },
        else => @compileError("not a named type: " ++ @typeName(T)),
    }
    inline for (.{ diag.Source, c.Function }) |X| if (T == wire.Bindings.Ref(X)) try w.print("  {s}\n", .{comptime reference(X)});
}

/// How a fixture refers to an external `T`, bound through the rows that carry it.
fn reference(comptime T: type) []const u8 {
    const object = "; object: the ordinal of a standalone " ++ @typeName(T) ++ " object";
    return switch (T) {
        diag.Source => "bound: the file's position in front-N.ksd's scopes, in the files that bind them (KSD, KSW)" ++ object,
        tables.FileScope => "ref: the file's position in front-N.ksd's scopes",
        C.Header => "ref: the importing file's position in front-N.ksd's scopes",
        c.Table => "ref: in KSC, the table's position in its c_tables; else the importing file's position in front-N.ksd's scopes",
        c.Function => "bound: the table, as `ref c_header_table.Table`, then the prototype's position in its function map" ++ object,
        else => @compileError("describe the reference to " ++ @typeName(T)),
    };
}

fn roles(comptime T: type) []const u8 {
    if ((has(closure.rows, T) or has(closure.objects, T)) and anonymous(@typeName(T)))
        @compileError("name the row or object type " ++ @typeName(T) ++ ": the check key of an anonymous type follows unrelated edits");
    const key = std.fmt.comptimePrint("0x{x:0>16}", .{wire.typeKey(T)});
    return (if (has(closure.rows, T)) "  row " ++ key else "") ++ (if (has(closure.objects, T)) "  object " ++ key else "");
}

fn isMap(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "KV");
}

fn isList(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasField(T, "items") and @hasDecl(T, "fromOwnedSlice");
}

/// A type with an entry of its own, rather than spelled inline.
fn isNamed(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => !isMap(T) and !isList(T),
        .@"enum", .@"union" => true,
        else => false,
    };
}

fn spell(comptime T: type) []const u8 {
    if (comptime isMap(T)) return "map{" ++ spell(@FieldType(T.KV, "key")) ++ ", " ++ spell(@FieldType(T.KV, "value")) ++ "}";
    if (comptime isList(T)) return spell(@FieldType(T, "items"));
    if (comptime isNamed(T)) return nameOf(T);
    return switch (@typeInfo(T)) {
        .void, .bool => @typeName(T),
        .int => |info| std.fmt.comptimePrint("{s}{d}", .{ if (info.signedness == .signed) "i" else "u", info.bits }),
        .float => |info| std.fmt.comptimePrint("f{d}", .{info.bits}),
        .optional => |info| "?" ++ spell(info.child),
        .array => |info| std.fmt.comptimePrint("[{d}]", .{info.len}) ++ spell(info.child),
        .pointer => |info| switch (info.size) {
            .one => if (wire.Bindings.optional(info.child))
                spell(wire.Bindings.Ref(info.child))
            else
                (if (wire.Bindings.external(info.child)) "ref " else "*") ++ spell(info.child),
            .slice => (if (T == wire.Items) "run " else "[]") ++ spell(info.child),
            else => @compileError("unsupported pointer " ++ @typeName(T)),
        },
        else => @compileError("unsupported field " ++ @typeName(T)),
    };
}

/// The fixed encoded width, or null when it varies.
fn width(comptime T: type) ?comptime_int {
    @setEvalBranchQuota(1_000_000);
    if (comptime isMap(T) or isList(T)) return null;
    return switch (@typeInfo(T)) {
        .void => 0,
        .bool => 1,
        .int, .float => @sizeOf(wire.wireInt(T)),
        .@"enum" => |info| width(info.tag_type),
        .optional => null,
        .array => |info| if (width(info.child)) |n| info.len * n else null,
        .pointer => |info| if (info.size != .one) null else if (wire.Bindings.optional(info.child)) width(wire.Bindings.Ref(info.child)) else 4,
        .@"struct" => |info| blk: {
            var sum = 0;
            for (info.field_types) |F| sum += width(F) orelse break :blk null;
            break :blk sum;
        },
        .@"union" => |info| blk: {
            const payload = width(info.field_types[0]) orelse break :blk null;
            for (info.field_types) |P| if (width(P) != payload) break :blk null;
            break :blk width(info.tag_type.?).? + payload;
        },
        else => null,
    };
}

fn size(comptime T: type) []const u8 {
    return if (comptime width(T)) |n| std.fmt.comptimePrint(" ({d} B)", .{n}) else "";
}

fn longest(comptime names: []const [:0]const u8) usize {
    @setEvalBranchQuota(100_000);
    var n = 0;
    for (names) |name| n = @max(n, name.len);
    return n;
}

fn has(comptime list: []const type, comptime T: type) bool {
    @setEvalBranchQuota(1_000_000);
    for (list) |U| if (U == T) return true;
    return false;
}

/// Zig names an anonymous type by a counter that follows unrelated edits.
fn anonymous(comptime name: []const u8) bool {
    @setEvalBranchQuota(100_000);
    for ([_][]const u8{ "__enum_", "__union_", "__struct_" }) |mark| if (std.mem.indexOf(u8, name, mark) != null) return true;
    return false;
}

/// A named type's Zig type name; an anonymous one's, the field or variant that first reaches it.
fn nameOf(comptime T: type) []const u8 {
    @setEvalBranchQuota(1_000_000);
    for (closure.named, closure.names) |U, name| if (U == T) return name;
    unreachable;
}

const Reach = struct { T: type, name: []const u8, walk: bool = true };

/// Every type the sections reach, breadth first from the sections in file order: the named
/// ones and their names, the ones whose shape is described (all but external references),
/// those written as objects and those referenced as external.
const closure = blk: {
    @setEvalBranchQuota(10_000_000);
    var rows: []const type = &.{};
    var queue: []const Reach = &.{};
    for (formats) |f| {
        const info = @typeInfo(f[1].Rows).@"struct";
        rows = rows ++ info.field_types;
        for (info.field_names, info.field_types) |name, T| queue = queue ++ .{Reach{ .T = T, .name = name }};
    }
    var walked: []const type = &.{};
    var named: []const type = &.{};
    var names: []const []const u8 = &.{};
    var objects: []const type = &.{};
    var i = 0;
    while (i < queue.len) : (i += 1) {
        const T = queue[i].T;
        const at = queue[i].name;
        if (isNamed(T) and !has(named, T)) {
            named = named ++ .{T};
            names = names ++ .{if (anonymous(@typeName(T))) at else @typeName(T)};
        }
        if (!queue[i].walk or has(walked, T)) continue;
        walked = walked ++ .{T};
        const here = if (isNamed(T)) names[std.mem.indexOfScalar(type, named, T).?] else at;
        if (isMap(T)) {
            queue = queue ++ .{ Reach{ .T = @FieldType(T.KV, "key"), .name = here ++ ".key" }, Reach{ .T = @FieldType(T.KV, "value"), .name = here ++ ".value" } };
            continue;
        }
        if (isList(T)) {
            queue = queue ++ .{Reach{ .T = @FieldType(T, "items"), .name = here }};
            continue;
        }
        switch (@typeInfo(T)) {
            .optional => |info| queue = queue ++ .{Reach{ .T = info.child, .name = here }},
            .array => |info| queue = queue ++ .{Reach{ .T = info.child, .name = here }},
            .pointer => |info| {
                const X = info.child;
                // Sources and prototypes are bound or standalone objects; other external types only bound.
                const object = !wire.Bindings.external(X) or wire.Bindings.optional(X);
                if (info.size == .one and object and !has(objects, X)) objects = objects ++ .{X};
                if (info.size == .one and wire.Bindings.optional(X)) queue = queue ++ .{Reach{ .T = wire.Bindings.Ref(X), .name = here }};
                queue = queue ++ .{Reach{ .T = X, .name = here, .walk = info.size != .one or object }};
            },
            .@"struct" => |info| for (info.field_names, info.field_types) |name, F| {
                queue = queue ++ .{Reach{ .T = F, .name = here ++ "." ++ name }};
            },
            // The tag's values are listed with the variants.
            .@"union" => |info| for (info.field_names, info.field_types) |name, P| {
                queue = queue ++ .{Reach{ .T = P, .name = here ++ "." ++ name }};
            },
            else => {},
        }
    }
    break :blk .{ .rows = rows, .walked = walked, .named = named, .names = names, .objects = objects };
};

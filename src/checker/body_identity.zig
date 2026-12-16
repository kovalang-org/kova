//! Symbolic names from declaration and interning facts. These
//! are identities, not fingerprints: changes to a signature, layout, or body
//! must be validated separately. No offsets, absolute source paths, or intern IDs.
const tables = @import("tables.zig");
const Infos = tables.Infos;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const TypeInfo = @import("types.zig").TypeInfo;
const Signature = @import("tables.zig").Signature;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Error = Allocator.Error;

pub fn part(w: *Writer, s: []const u8) Writer.Error!void {
    try w.print("{d}:{s}", .{ s.len, s });
}

fn namespace(w: *Writer, packages: *const tables.PackageRows, src: *const diag.Source) Writer.Error!void {
    // The resolver allows one package of a given name in a graph. Its version
    // and the build root's identity are validation inputs, not declaration names.
    if (src.in_std) {
        try w.writeByte('S');
    } else if (packages.get(src.package)) |p| {
        try w.writeByte('P');
        try part(w, p.name);
    } else try w.writeByte('A'); // the anonymous package, scoped to the build
    try part(w, src.module);
}

fn nominal(w: *Writer, packages: *const tables.PackageRows, s: TypeInfo) Writer.Error!void {
    try namespace(w, packages, s.src);
    // Synthesized nominal origins (for example the built-in slice) carry
    // their own compiler-defined short name rather than an AST token.
    try part(w, s.declared_name orelse s.name);
}

pub fn function(a: Allocator, types: Infos, packages: *const tables.PackageRows, sig: Signature, runtime: bool) Error!?[]const u8 {
    // Constraint copies are placeholders, not callable bodies. No lowering
    // may resolve them until instantiation selects an actual declaration.
    if (sig.kind == .constraint or sig.kind == .required) return null;
    var out: Writer.Allocating = .init(a);
    defer out.deinit();
    const w = &out.writer;
    w.writeByte(if (sig.twin) 'W' else if (sig.written) 'G' else if (sig.kind == .dispatch) 'V' else if (sig.iterator) 'Y' else if (runtime) 'R' else 'F') catch return error.OutOfMemory;
    namespace(w, packages, sig.src) catch return error.OutOfMemory;
    if (sig.owner) |i| {
        w.writeByte('M') catch return error.OutOfMemory;
        nominal(w, packages, infoAt(types, infoAt(types, i).decl(i)).*) catch return error.OutOfMemory;
    } else if (sig.builtin()) |t| {
        w.writeByte('B') catch return error.OutOfMemory;
        // The generic optional receiver is the built-in ?T family.
        if (t.isOptional()) w.writeByte('?') catch return error.OutOfMemory else if (!try writeType(w, types, packages, t, false)) return null;
    } else w.writeByte('N') catch return error.OutOfMemory;
    // Operators can have the same display name when their operand types come from
    // different packages with equally named modules.
    if (sig.operator) |op| {
        w.writeByte('O') catch return error.OutOfMemory;
        part(w, @tagName(op)) catch return error.OutOfMemory;
        for (sig.params) |param| if (param.type.namedIndex()) |i| {
            if (!infoAt(types, i).param) nominal(w, packages, infoAt(types, infoAt(types, i).decl(i)).*) catch return error.OutOfMemory;
        };
    }
    part(w, sig.short) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

pub fn testBody(a: Allocator, packages: *const tables.PackageRows, src: *const diag.Source, name: []const u8) Error![]const u8 {
    var out: Writer.Allocating = .init(a);
    defer out.deinit();
    out.writer.writeByte('X') catch return error.OutOfMemory;
    namespace(&out.writer, packages, src) catch return error.OutOfMemory;
    // The checker requires unique test names within a module.
    part(&out.writer, name) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

pub fn instance(a: Allocator, types: Infos, packages: *const tables.PackageRows, template: ?[]const u8, args: []const Type) Error!?[]const u8 {
    const parent = template orelse return null;
    var out: Writer.Allocating = .init(a);
    defer out.deinit();
    out.writer.writeByte('I') catch return error.OutOfMemory;
    part(&out.writer, parent) catch return error.OutOfMemory;
    if (!try arguments(&out.writer, types, packages, args, false)) return null;
    return try out.toOwnedSlice();
}

pub fn concreteType(a: Allocator, types: Infos, packages: *const tables.PackageRows, t: Type) Error!?[]const u8 {
    var out: Writer.Allocating = .init(a);
    defer out.deinit();
    if (!try writeType(&out.writer, types, packages, t, false)) return null;
    return try out.toOwnedSlice();
}

fn arguments(w: *Writer, types: Infos, packages: *const tables.PackageRows, args: []const Type, comptime receipt: bool) Error!bool {
    w.print("{d}:", .{args.len}) catch return error.OutOfMemory;
    for (args) |arg| if (!try writeType(w, types, packages, arg, receipt)) return false;
    return true;
}

pub fn writeType(w: *Writer, types: Infos, packages: *const tables.PackageRows, t: Type, comptime receipt: bool) Error!bool {
    if (t.isOptional()) {
        w.writeByte('?') catch return error.OutOfMemory;
        return writeType(w, types, packages, t.item(), receipt);
    }
    if (t.isUnion()) {
        w.writeByte('!') catch return error.OutOfMemory;
        return (try writeType(w, types, packages, t.unionValue(), receipt)) and (try writeType(w, types, packages, t.unionError(), receipt));
    }
    if (t == .err) {
        if (!receipt) return false;
        w.writeByte('X') catch return error.OutOfMemory;
        return true;
    }
    const i = t.namedIndex() orelse {
        w.writeByte('B') catch return error.OutOfMemory;
        part(w, @tagName(t)) catch return error.OutOfMemory;
        return true;
    };
    const s = infoAt(types, i).*;
    if (!receipt and (s.open or s.param)) return false;
    if (s.param) {
        w.writeByte('T') catch return error.OutOfMemory;
        receiptNamespace(w, packages, s.src) catch return error.OutOfMemory;
        part(w, s.src.package_path orelse s.src.name) catch return error.OutOfMemory;
        w.print("{d}:", .{s.name_start}) catch return error.OutOfMemory;
        part(w, s.name) catch return error.OutOfMemory;
        return true;
    }
    if (s.pointer) {
        w.writeByte('*') catch return error.OutOfMemory;
        return writeType(w, types, packages, s.args[0], receipt);
    }
    if (s.array) |n| {
        w.print("A{d}:", .{n}) catch return error.OutOfMemory;
        return writeType(w, types, packages, s.args[0], receipt);
    }
    if (s.func) |f| {
        w.print("F{d}:{c}", .{ f.modes.len, @as(u8, if (f.ret) 'R' else 'V') }) catch return error.OutOfMemory;
        for (f.modes) |m| part(w, @tagName(m)) catch return error.OutOfMemory;
        return arguments(w, types, packages, s.args, receipt);
    }
    if (s.c_record) |r| {
        if (r.export_fn) |x| {
            w.writeByte('E') catch return error.OutOfMemory;
            return writeType(w, types, packages, x.func, receipt);
        }
        // The foreign namespace is the header's logical name, not the
        // referring module nor the absolute/cache path of the header.
        const header = s.identity_header orelse {
            if (!receipt) return false;
            w.writeByte('U') catch return error.OutOfMemory;
            part(w, r.spelling) catch return error.OutOfMemory;
            return true;
        };
        w.writeByte(if (r.function != null) 'Q' else 'C') catch return error.OutOfMemory;
        part(w, header.package) catch return error.OutOfMemory;
        part(w, header.name) catch return error.OutOfMemory;
        if (r.function) |ft| {
            if (!try writeForeignFunction(w, header.table, ft))
                opaqueCallback(w, header.table, ft) catch return error.OutOfMemory;
            return true;
        }
        foreignRecordName(w, header.table, r.spelling) catch return error.OutOfMemory;
        return true;
    }
    w.writeByte('N') catch return error.OutOfMemory;
    const origin = infoAt(types, s.decl(i)).*;
    if (receipt) {
        receiptNamespace(w, packages, origin.src) catch return error.OutOfMemory;
        part(w, origin.declared_name orelse origin.name) catch return error.OutOfMemory;
    } else nominal(w, packages, origin) catch return error.OutOfMemory;
    return arguments(w, types, packages, s.args, receipt);
}

fn receiptNamespace(w: *Writer, packages: *const tables.PackageRows, src: *const diag.Source) Writer.Error!void {
    try namespace(w, packages, src);
    const dependency = src.inDependency();
    try w.writeByte(if (dependency) 'D' else 'L');
    if (dependency) try part(w, packages.get(src.package).?.version);
}

// Match foreign function interning (`fn_pointers.one`), not typedef/display
// spelling, including qualifiers, variadicness and distinct integer ranks.
const foreign = @import("../c_header_table.zig");

// Aro chooses the first typedef on an anonymous record as its spelling. Use
// a deterministic alias for identity instead; leave the display spelling as is.
// Member types retain their path within that record.
fn foreignRecordName(w: *Writer, table: *const foreign.Table, spelling: []const u8) Writer.Error!void {
    if (std.mem.startsWith(u8, spelling, "struct ") or std.mem.startsWith(u8, spelling, "union ")) return part(w, spelling);
    const end = std.mem.indexOfScalar(u8, spelling, '.') orelse spelling.len;
    const root = spelling[0..end];
    var canonical = root;
    for (table.typedefs.keys(), table.typedefs.values()) |name, td| {
        if (td.type != .record or !std.mem.eql(u8, td.type.record, root)) continue;
        if (std.mem.order(u8, name, canonical) == .lt) canonical = name;
    }
    const path = spelling[end..];
    try w.print("{d}:{s}{s}", .{ canonical.len + path.len, canonical, path });
}

// A callback with an unsupported parameter or result can still be held and
// passed to generics. `fn_pointers.one` keeps such signatures distinct even
// when spelled alike. After the unsupported tag, name the exact occurrence
// by its path back to a declaration, never by the order it was requested.
fn opaqueCallback(w: *Writer, table: *const foreign.Table, ft: *const foreign.FnType) Writer.Error!void {
    for (table.typedefs.keys(), table.typedefs.values()) |name, td| {
        if (try callbackPath(w, td.type, ft)) return w.print("T{d}:{s}", .{ name.len, name });
    }
    for (table.records.keys(), table.records.values()) |name, record| {
        for (record.fields) |field| if (try callbackPath(w, field.type, ft)) {
            try w.writeByte('M');
            try foreignRecordName(w, table, name);
            return part(w, field.name);
        };
    }
    for (table.functions.keys(), table.functions.values()) |name, f| {
        // The direct-call signature and the address's type have separate nodes.
        if (try callbackPath(w, .{ .function = f.type }, ft)) return w.print("F{d}:{s}", .{ name.len, name });
        if (try signaturePath(w, f.params, f.result, ft)) return w.print("D{d}:{s}", .{ name.len, name });
    }
    unreachable; // C callback types come from this header's table.
}

fn callbackPath(w: *Writer, t: foreign.CType, ft: *const foreign.FnType) Writer.Error!bool {
    return switch (t) {
        .pointer => |p| callbackPath(w, p.to.*, ft),
        .array => |a| callbackPath(w, a.item.*, ft),
        .function => |f| f == ft or try signaturePath(w, f.params, f.result, ft),
        else => false,
    };
}

fn signaturePath(w: *Writer, params: []const foreign.CType, result: foreign.CType, ft: *const foreign.FnType) Writer.Error!bool {
    for (params, 0..) |param, i| if (try callbackPath(w, param, ft)) {
        try w.print("p{d}:", .{i});
        return true;
    };
    if (!try callbackPath(w, result, ft)) return false;
    try w.writeByte('r');
    return true;
}

fn writeForeignFunction(w: *Writer, table: *const foreign.Table, ft: *const foreign.FnType) Error!bool {
    w.print("{c}{c}{d}:", .{ @as(u8, if (ft.convention) 'A' else 'C'), @as(u8, if (ft.variadic) 'V' else 'F'), ft.params.len }) catch return error.OutOfMemory;
    for (ft.params) |param| if (!try writeForeignType(w, table, param)) return false;
    return writeForeignType(w, table, ft.result);
}

fn writeForeignType(w: *Writer, table: *const foreign.Table, t: foreign.CType) Error!bool {
    part(w, @tagName(t)) catch return error.OutOfMemory;
    switch (t) {
        .void, .bool => {},
        .int => |n| {
            // `size_t` aliases its underlying type for C function identity.
            w.print("{d}:{c}{c}", .{ n.bits, @as(u8, if (n.signed) 'S' else 'U'), @as(u8, if (n.char) 'C' else 'I') }) catch return error.OutOfMemory;
            part(w, @tagName(n.rank)) catch return error.OutOfMemory;
        },
        .float => |bits| w.print("{d}:", .{bits}) catch return error.OutOfMemory,
        .record => |name| foreignRecordName(w, table, name) catch return error.OutOfMemory,
        .array => |array| {
            w.print("{d}:", .{array.len}) catch return error.OutOfMemory;
            return writeForeignType(w, table, array.item.*);
        },
        .pointer => |ptr| {
            w.writeByte(if (ptr.@"const") 'C' else 'M') catch return error.OutOfMemory;
            return writeForeignType(w, table, ptr.to.*);
        },
        .function => |ft| return writeForeignFunction(w, table, ft),
        .unsupported => return false,
    }
    return true;
}

test "concrete shapes use declaration namespaces, not interner numbering or display names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pkg: @import("../package.zig").Package = .{ .name = "pkg", .public = &.{}, .deps = &.{}, .dep = false };
    var left = try diag.Source.init(a, "a.kova", "");
    left.module = "pkg::left::models";
    left.package = .root;
    const packages: tables.PackageRows = .{ .root = &pkg };
    var right = left;
    right.module = "pkg::right::models";
    const item: TypeInfo = .{ .name = "models::Item", .declared_name = "Item", .src = &left, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{} };
    var other = item;
    other.src = &right;
    var array = item;
    array.array = 3;
    array.args = &.{.ofNamed(0)};
    var pointer = item;
    pointer.pointer = true;
    pointer.args = &.{Type.ofNamed(2).optional()};
    var callback = item;
    callback.func = .{ .modes = &.{.mut}, .ret = true };
    callback.args = &.{ .ofNamed(3), .u64 };
    var original = [_]TypeInfo{ item, other, array, pointer, callback };
    array.args = &.{.ofNamed(1)};
    pointer.args = &.{Type.ofNamed(4).optional()};
    callback.args = &.{ .ofNamed(2), .u64 };
    var reordered = [_]TypeInfo{ callback, item, pointer, other, array };
    const before = (try instance(a, .init(&original), &packages, "template", &.{.ofNamed(4)})).?;
    try std.testing.expectEqualStrings(before, (try instance(a, .init(&reordered), &packages, "template", &.{.ofNamed(0)})).?);
    array.args = &.{.ofNamed(3)};
    var changed = reordered;
    changed[4] = array;
    const after = (try instance(a, .init(&changed), &packages, "template", &.{.ofNamed(0)})).?;
    try std.testing.expect(!std.mem.eql(u8, before, after));
    changed = reordered;
    changed[0].func.?.modes = &.{.borrow};
    try std.testing.expect(!std.mem.eql(u8, before, (try instance(a, .init(&changed), &packages, "template", &.{.ofNamed(0)})).?));
}

test "instance arguments distinguish nested shapes and nominal origins" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Package = @import("../package.zig").Package;
    const red: Package = .{ .name = "red", .version = "1.0.0", .public = &.{}, .deps = &.{}, .dep = true };
    var next = red;
    next.version = "2.0.0";
    var blue = red;
    blue.name = "blue";
    var sr = try diag.Source.init(a, "types.kova", "");
    sr.module = "red::types";
    var packages: tables.PackageRows = .{};
    sr.package = try packages.intern(a, &red);
    var sb = sr;
    sb.module = "blue::types";
    sb.package = try packages.intern(a, &blue);
    var sr_next = sr;
    sr_next.package = try packages.intern(a, &next);

    const item: TypeInfo = .{ .name = "Item", .src = &sr, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{} };
    var same_fields = item;
    same_fields.name = "Other";
    var another_package = item;
    another_package.src = &sb;
    var another_version = item;
    another_version.src = &sr_next;
    var failure = item;
    failure.name = "Failure";
    failure.is_error = true;
    var three = item;
    three.array = 3;
    three.args = &.{.ofNamed(0)};
    var four = three;
    four.array = 4;
    const inner = Type.errorUnion(Type.ofNamed(5).optional(), .ofNamed(4));
    const outer = Type.errorUnion(.ofNamed(5), .ofNamed(4)).optional();
    var callback_a = item;
    callback_a.func = .{ .modes = &.{}, .ret = true };
    callback_a.args = &.{inner};
    var callback_b = callback_a;
    callback_b.args = &.{outer};
    var box = item;
    box.name = "Box";
    box.open = true;
    var box_a = box;
    box_a.open = false;
    box_a.generic = 9;
    box_a.args = &.{.ofNamed(7)};
    var box_b = box_a;
    box_b.args = &.{.ofNamed(8)};
    var box_c = box_a;
    box_c.args = &.{.ofNamed(6)};

    var types = [_]TypeInfo{ item, same_fields, another_package, another_version, failure, three, four, callback_a, callback_b, box, box_a, box_b, box_c };
    var keys: [9][]const u8 = undefined;
    for ([_]Type{ .ofNamed(0), .ofNamed(1), .ofNamed(2), .ofNamed(5), .ofNamed(6), .ofNamed(10), .ofNamed(11), .ofNamed(12), inner.optional() }, &keys, 0..) |arg, *key, i| {
        key.* = (try instance(a, .init(&types), &packages, "template", &.{arg})).?;
        for (keys[0..i]) |other| try std.testing.expect(!std.mem.eql(u8, key.*, other));
    }
    // Logical names deliberately survive a selected-version change; a cache
    // still has to validate the selected origin and the facts it reads.
    try std.testing.expectEqualStrings(keys[0], (try instance(a, .init(&types), &packages, "template", &.{.ofNamed(3)})).?);
    const test_red = try testBody(a, &packages, &sr, "same:test name");
    try std.testing.expect(!std.mem.eql(u8, test_red, try testBody(a, &packages, &sb, "same:test name")));
    try std.testing.expectEqualStrings(test_red, try testBody(a, &packages, &sr_next, "same:test name"));
}

test "C type keys ignore the first typedef choice for an anonymous record" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try diag.Source.init(a, "main.kova", "");
    var out: [2][3][]const u8 = undefined;
    for ([_][]const u8{ "A", "B" }, &out) |first, *keys| {
        var table: foreign.Table = .{ .target = @import("../host/target.zig").target };
        const td: foreign.Typedef = .{ .type = .{ .record = first }, .c_type = first, .at = undefined };
        try table.typedefs.put(a, "A", td);
        try table.typedefs.put(a, "B", td);
        var record: C.CRecord = .{ .spelling = first, .header = "c.h", .size = 4, .alignment = 4, .natural_alignment = 4, .members = &.{} };
        var info: TypeInfo = .{ .name = first, .src = &src, .c_record = &record, .name_start = 0, .line = 0, .in_test_file = false, .fields = &.{}, .identity_header = .{ .package = "p", .name = "c.h", .table = &table } };
        keys[0] = (try instance(a, .init((&info)[0..1]), &.{}, "first", &.{.ofNamed(0)})).?;
        var other = record;
        other.spelling = "Other";
        info.c_record = &other;
        keys[1] = (try instance(a, .init((&info)[0..1]), &.{}, "first", &.{.ofNamed(0)})).?;
        try std.testing.expect(!std.mem.eql(u8, keys[0], keys[1]));
        var callback = record;
        callback.function = &.{ .params = &.{.{ .record = first }}, .result = .void, .c_params = &.{first}, .c_result = "void", .names = &.{""}, .variadic = false, .spelling = "callback", .declarator = "" };
        info.c_record = &callback;
        keys[2] = (try instance(a, .init((&info)[0..1]), &.{}, "first", &.{.ofNamed(0)})).?;
    }
    for (out[0], out[1]) |before, after| try std.testing.expectEqualStrings(before, after);
}

// Checked identities key core plans and entries: each declaration, instance and
// test gets one that differs from every other and survives unrelated edits.
test "checker separates generated writable twins from legal suffix spellings" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const checker = @import("../checker.zig");
    const parser = @import("../parser.zig");
    const decl = "pub struct Bin { pub n: u32 }\n";
    const item = "#also_mut\npub fn (b: Bin).item() u32 in b { return b.n }\n";
    const suffix = "pub fn Bin.item__twin() bool { return true }\n";
    const chain = "#also_mut\npub fn (b: Bin).through() u32 in b { return b.item() }\n";
    const free = "pub fn item() bool { return false }\n";
    var earlier: [6][]const u8 = undefined;
    for (0..2) |variant| {
        const src = try diag.Source.init(a, "bin.kova", try std.mem.concat(a, u8, if (variant == 0) &.{ decl, item, chain, suffix, free } else &.{ "\n", decl, free, suffix, chain, item }));
        var diags: diag.List = .{ .arena = a };
        const unit: checker.Unit = .{ .src = &src, .file = try parser.parseStd(a, &src, &diags) };
        const module = (try checker.check(a, &.{unit}, &.{}, &diags, .{ .purpose = .fast, .every = true, .emit = true }, "")) orelse {
            var out: std.Io.Writer.Allocating = .init(a);
            try diag.render(&out.writer, diags.items.items);
            std.debug.print("{s}", .{out.written()});
            return error.TestUnexpectedResult;
        };
        try std.testing.expectEqual(6, module.functionCount());
        var keys: [6][]const u8 = undefined;
        var through: ?u32 = null;
        var item_twin: ?u32 = null;
        for (module.localFunctions(), module.firstLocal()..) |f, i| {
            const k: usize = if (f.owner == null) 5 else if (f.params == 0) 4 else if (std.mem.startsWith(u8, f.name, "through"))
                @as(usize, 2) + @intFromBool(f.place != .none)
            else
                @intFromBool(f.place != .none);
            if (k == 1) item_twin = @intCast(i);
            if (k == 3) through = @intCast(i);
            keys[k] = f.identity.?;
        }
        const handed = module.functionAt(through.?).body.stmts[0].ret.value.?;
        try std.testing.expectEqual(item_twin.?, handed.kind.call.func);
        for (keys, 0..) |key_, i| {
            for (keys[0..i]) |other| try std.testing.expect(!std.mem.eql(u8, key_, other));
            if (variant != 0) try std.testing.expectEqualStrings(earlier[i], key_);
        }
        earlier = keys;
    }
}

test "checked identities survive independent edits" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const checker = @import("../checker.zig");
    const parser = @import("../parser.zig");
    const fixture = struct {
        const call_two =
            \\fn two(left: fn() u32, right: fn() u32) u32 {
            \\    return left() +% right()
            \\}
            \\
        ;
        const generic_head =
            \\pub fn apply<T>(value: own T, captured: u32) T {
            \\
        ;
        const generic_tail =
            \\    let sum = two(fn() u32 { return one(fn() u32 { return captured +% 1 }) }, fn() u32 { return captured +% 2 })
            \\    if sum == 0 { panic("zero") }
            \\    return value
            \\}
            \\
        ;
        const one =
            \\fn one(f: fn() u32) u32 {
            \\    return f()
            \\}
            \\
        ;
        const caller =
            \\import pkg::lib
            \\pub fn reach(x: u32) u32 {
            \\    return lib::apply(x, 3)
            \\}
            \\
        ;
        const root_text =
            \\import pkg::first
            \\import pkg::second
            \\test "reach both" {
            \\    if first::reach(1) != second::reach(1) { panic("different") }
            \\}
            \\
        ;
    };
    var previous: ?[4][]const u8 = null;
    const pkg: @import("../package.zig").Package = .{ .name = "pkg", .dep = false, .public = &.{}, .deps = &.{} };
    for (0..9) |variant| {
        const prefix = "pub struct Before { n: u32 }\n";
        const work = try std.mem.concat(a, u8, &.{ fixture.generic_head, fixture.generic_tail });
        const base = try std.mem.concat(a, u8, &.{ prefix, fixture.call_two, fixture.one, work });
        const text = switch (variant) {
            1 => try std.mem.concat(a, u8, &.{ work, fixture.one, fixture.call_two, prefix }),
            2 => try std.mem.concat(a, u8, &.{ "\n\n", base }),
            3 => try std.mem.concat(a, u8, &.{ "pub struct Extra { n: u64 }\n", base }),
            4 => try std.mem.replaceOwned(u8, a, base, "fn one(", "fn renamed("),
            5 => try std.mem.replaceOwned(u8, a, base, "captured +% 1", "captured +% 7"),
            8 => try std.mem.replaceOwned(u8, a, base, "    let sum =", "    if one(fn() u32 { return captured }) == 0 { panic(\"zero\") }\n    let sum ="),
            else => base,
        };
        const lib_text = if (variant == 4) try std.mem.replaceOwned(u8, a, text, "return one(", "return renamed(") else text;
        // Value/module shadowing is legal; two `reach` declarations in distinct
        // modules are different, even when their source bodies are identical.
        const caller_text = if (variant == 6) try std.mem.replaceOwned(u8, a, fixture.caller, "reach(x: u32)", "reach(lib: u32)") else fixture.caller;
        const first_text = if (variant == 6) try std.mem.replaceOwned(u8, a, caller_text, "apply(x,", "apply(lib,") else caller_text;
        var sources = [_]diag.Source{
            try .init(a, "lib.kova", lib_text),
            try .init(a, "first.kova", first_text),
            try .init(a, "second.kova", fixture.caller),
            try .init(a, if (variant == 7) "moved.test.kova" else "root.test.kova", fixture.root_text),
        };
        var diags: diag.List = .{ .arena = a };
        var units: [sources.len]checker.Unit = undefined;
        for (&sources, &units, [_][]const u8{ "pkg::lib", "pkg::first", "pkg::second", "pkg" }, 0..) |*src, *unit, module, i| {
            src.module = module;
            src.package = .root;
            src.root = i == 3;
            unit.* = .{ .src = src, .file = try parser.parseStd(a, src, &diags) };
        }
        if (variant == 7) std.mem.reverse(checker.Unit, &units);
        const result = try checker.check(a, &units, &.{}, &diags, .{ .purpose = .fast, .every = true, .emit = true, .packages = .{ .root = &pkg } }, "");
        if (result == null) {
            var out: std.Io.Writer.Allocating = .init(a);
            try diag.render(&out.writer, diags.items.items);
            std.debug.print("{s}", .{out.written()});
            return error.TestUnexpectedResult;
        }
        const module = result.?;
        var roots: [2]C.Function = undefined;
        var used: usize = 0;
        var target: ?u32 = null;
        for (module.localFunctions()) |f| {
            if (!std.mem.eql(u8, f.name, "reach")) continue;
            const callee = f.body.stmts[0].ret.value.?.kind.call.func;
            if (target) |other| try std.testing.expectEqual(other, callee);
            target = callee;
            roots[used] = f;
            used += 1;
        }
        try std.testing.expectEqual(2, used);
        if (std.mem.order(u8, roots[0].module.?, roots[1].module.?) == .gt) std.mem.swap(C.Function, &roots[0], &roots[1]);
        const fn_ = module.functionAt(target.?).*;
        // An instance: compiled, after its generic template of the same name.
        try std.testing.expect(!fn_.generic and for (module.localFunctions()[0..target.?]) |g| {
            if (g.generic and std.mem.eql(u8, g.name, fn_.name)) break true;
        } else false);
        var keys: [4][]const u8 = undefined;
        for ([_][]const u8{ roots[0].identity.?, roots[1].identity.?, fn_.identity.?, module.tests[0].identity.? }, &keys, 0..) |id, *key, i| {
            key.* = id;
            for (keys[0..i]) |earlier| try std.testing.expect(!std.mem.eql(u8, key.*, earlier));
            if (previous) |old| try std.testing.expectEqualStrings(old[i], key.*);
        }
        previous = keys;
    }
}

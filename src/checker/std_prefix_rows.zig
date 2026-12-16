//! Row directories of the installed standard library.
const std = @import("std");
const image = @import("../std_prefix_image.zig");
const artifact = @import("../std_artifact.zig");
const Target = @import("../target.zig").Target;
const wire = @import("std_prefix_wire.zig");
const prefix = @import("std_prefix.zig");
const C = @import("../checked.zig");
const diag = @import("../diag.zig");
const tables = @import("tables.zig");
const types = @import("types.zig");
const fingerprints = @import("fingerprints.zig");
const Allocator = std.mem.Allocator;
const Table = tables.Table;
const Types = types.Types;

/// Only durable inputs to the package check, never the producer's worklists,
/// allocator, diagnostics or speculative edits.
const Indexes = struct {
    written: tables.Runs,
    nominal: tables.Runs,
    builtins: []const u32,
    hashing: ?C.Hashing,
    format_iface: ?u32,
    static_self: ?C.Type,
    lines: []const types.BuiltinLine,
    std_origin: ?*const diag.Source,
    std_decls: @FieldType(Types, "std_decls"),
    type_spellings: Owned(Types, "type_spellings"),
    constant_spellings: Owned(Types, "constant_spellings"),
    values: Owned(@FieldType(Types, "defaults"), "values"),
    uses: @FieldType(@FieldType(Types, "defaults"), "uses"),
    c_fns: std.ArrayList(u32),
    headers: artifact.HeaderHashes,
    n_types: u32,
    count: u32,
    present: []const u8,

    fn Owned(comptime T: type, comptime field: []const u8) type {
        return @FieldType(@FieldType(T, field), "own");
    }

    fn of(p: prefix.Prefix) Indexes {
        const t = p.table;
        const ts = t.list;
        return .{
            .written = t.written,
            .nominal = t.nominal,
            .builtins = t.builtins,
            .hashing = t.hashing,
            .format_iface = ts.format_iface,
            .static_self = ts.static_self,
            .lines = ts.lines,
            .std_origin = ts.std_origin,
            .std_decls = ts.std_decls,
            .type_spellings = ts.type_spellings.own,
            .constant_spellings = ts.constant_spellings.own,
            .values = ts.defaults.values.own,
            .uses = ts.defaults.uses,
            .c_fns = ts.c_fns,
            .headers = t.leaves.?.headers,
            .n_types = t.leaves.?.types,
            .count = t.leaves.?.count,
            .present = p.present,
        };
    }
};

pub const File = struct { name: []const u8, text: []const u8, module: []const u8 };

pub const ImageInputs = struct {
    files: []const File,
    texts: []const []const u8,
    modules: []const []const u8,
    internals: []const []const u8,
    target: Target,
};

pub const HeaderBinding = struct { index: usize, header: *C.Header };

pub fn ownLines(internals: []const []const u8, module: []const u8) bool {
    for (internals) |m| if (std.mem.eql(u8, m, module)) return true;
    return false;
}

/// Text, module and filename are in the compiler already. Scope ordinals
/// also identify sources, including in constant and default expressions.
const Scope = struct {
    line_starts: []const u32,
    imports: []const ?u32,
    binds: []const ?[]const u8,
    c_import: ?u32,
    last_import: ?u32,
};

fn buckets(e: *wire.Encoder, map: anytype) ![]const u8 {
    const M = @TypeOf(map);
    const List = std.ArrayList(@TypeOf(map.own).KV);
    const lists = try e.a.alloc(List, (map.own.count() + 1) / 2);
    @memset(lists, .empty);
    var it = map.own.iterator();
    while (it.next()) |item| {
        try lists[M.bucket(item.key_ptr.*, lists.len)].append(e.a, .{ .key = item.key_ptr.*, .value = item.value_ptr.* });
    }
    const rows = try e.a.alloc(M.Bucket, lists.len);
    for (lists, rows) |list, *row| row.* = list.items;
    return e.rows(M.Bucket, rows);
}

pub fn encode(a: Allocator, p: prefix.Prefix) !image.Sections {
    var e: wire.Encoder = .{ .a = a, .bindings = .{ .files = p.table.list.files } };
    var sections: image.Sections = .initFill("");
    const scopes = try a.alloc(Scope, e.bindings.files.len);
    for (e.bindings.files, scopes) |f, *scope| {
        if (f.is_test_file or f.bad_imports.len != 0 or (f.c != null) != (f.c_import != null)) return error.BadImage;
        scope.* = .{ .line_starts = f.src.line_starts, .imports = f.imports, .binds = f.binds, .c_import = f.c_import, .last_import = f.last_import };
    }
    sections.set(.scopes, try e.rows(Scope, scopes));
    inline for (.{
        .{ image.Section.types, types.TypeInfo, p.table.types().local },
        .{ image.Section.signatures, tables.Signature, p.table.localSigs() },
        .{ image.Section.constants, tables.Constant, p.table.consts.local() },
        .{ image.Section.layouts, C.TypeDecl, p.table.layouts.all() },
        .{ image.Section.stubs, C.Function, p.stubs.all() },
        .{ image.Section.templates, ?prefix.Template, p.templates.all() },
        .{ image.Section.link, @import("../std_reach.zig").Parts, p.link.all() },
    }) |entry| {
        sections.set(entry[0], try e.rows(entry[1], entry[2]));
    }
    const t = p.table;
    sections.set(.import_members, try e.rows(@import("declarations.zig").ImportMember, t.import_members.all()));
    inline for (.{ "by_name", "type_by_name", "first_paired", "attached", "value_fns", "operators", "context_methods" }) |field| {
        sections.set(@field(image.Section, field), try buckets(&e, @field(t, field)));
    }
    sections.set(.constants_index, try buckets(&e, t.consts.by_name));
    sections.set(.made, try buckets(&e, t.list.made));
    sections.set(.candidate_top, try buckets(&e, t.leaves.?.candidates.top));
    sections.set(.candidate_attached, try buckets(&e, t.leaves.?.candidates.attached));
    sections.set(.indexes, try e.rows(Indexes, &.{.of(p)}));
    sections.set(.objects, e.objects.items);
    return sections;
}

pub const Reader = struct {
    decoder: wire.Decoder,
    recovery: ?Recovery = null,
    rows: std.EnumArray(image.Section, wire.Rows),

    pub const Recovery = struct {
        context: *anyopaque,
        rebuild: *const fn (*anyopaque, Allocator) anyerror!image.Sections,
    };

    pub fn open(a: Allocator, sections: image.Sections, n_files: usize) wire.Error!Reader {
        var r: Reader = .{
            .decoder = .{ .a = a, .bindings = .{ .files = &.{} }, .objects = sections.get(.objects) },
            .rows = .initFill(.{ .data = &.{}, .len = 0 }),
        };
        for (std.enums.values(image.Section)) |k| {
            if (k != .objects) r.rows.set(k, try wire.Rows.open(sections.get(k)));
        }
        if (r.rows.get(.indexes).len != 1 or r.rows.get(.scopes).len != n_files or r.rows.get(.link).len != n_files or
            r.rows.get(.types).len != r.rows.get(.layouts).len or
            r.rows.get(.signatures).len != r.rows.get(.stubs).len or
            r.rows.get(.templates).len != r.rows.get(.stubs).len) return error.BadImage;
        return r;
    }

    fn scope(r: *Reader, i: usize) wire.Error!Scope {
        return r.rows.get(.scopes).row(&r.decoder, Scope, i);
    }

    pub fn parts(r: *Reader, i: usize) wire.Error!@import("../std_reach.zig").Parts {
        return r.rows.get(.link).row(&r.decoder, @import("../std_reach.zig").Parts, i);
    }

    /// Damage can be discovered after the checker has taken stable pointers
    /// into a different row. Regenerate the same wire graph from the bound
    /// inputs, not a second checker table. Retain the object memo: a shared
    /// expression identified by offset still has exactly one address.
    fn repair(r: *Reader) !void {
        const recovery = r.recovery orelse return error.BadImage;
        r.recovery = null;
        const sections = try recovery.rebuild(recovery.context, r.decoder.a);
        const fresh = try open(r.decoder.a, sections, r.decoder.bindings.files.len);
        for (r.rows.values, fresh.rows.values) |old, new| if (old.len != new.len) return error.BadImage;
        r.rows = fresh.rows;
        r.decoder.objects = fresh.decoder.objects;
        r.decoder.budget = fresh.decoder.budget;
    }

    fn lazy(r: *Reader, comptime section: image.Section, comptime T: type) !C.Frozen(T) {
        const a = r.decoder.a;
        const n = r.rows.get(section).len;
        const demand = try a.create(C.Frozen(T).Demand);
        demand.* = .{ .context = r, .ready = try a.alloc(bool, n), .fill = struct {
            fn fill(ctx: *anyopaque, i: usize, slot: *T) void {
                const reader: *Reader = @ptrCast(@alignCast(ctx));
                slot.* = reader.rows.get(section).row(&reader.decoder, T, i) catch blk: {
                    reader.repair() catch |err| std.debug.panic("cannot regenerate std: {t}", .{err});
                    break :blk reader.rows.get(section).row(&reader.decoder, T, i) catch |err| std.debug.panic("invalid regenerated std: {t}", .{err});
                };
            }
        }.fill };
        @memset(demand.ready, false);
        return .{ .ptr = (try r.decoder.allocate(T, n)).ptr, .len = n, .demand = demand };
    }

    fn closed(r: *Reader, comptime section: image.Section, comptime M: type) !M {
        if (r.rows.get(section).len == 0) return .empty;
        const rows = try r.decoder.a.create(C.Frozen(M.Bucket));
        rows.* = try r.lazy(section, M.Bucket);
        return .{ .closed = rows };
    }

    /// Interpret the scopes after the caller has walked the link rows. Bind
    /// C headers on demand in scope order, before decoding rows that name them.
    pub fn bindImage(r: *Reader, installed: *const image.Installed, in: ImageInputs, context: anytype, comptime headerFor: anytype) !prefix.Prefix {
        const a = r.decoder.a;
        const files = try a.alloc(tables.FileScope, in.files.len);
        const modules = try a.create(tables.Modules);
        modules.* = try .of(a, in.modules, &.{}, .{});
        var hashes: artifact.HeaderHashes = @splat(null);
        for (files, in.files, 0..) |*file, f, i| {
            const row = try r.scope(i);
            const text = in.texts[i];
            if (row.imports.len != modules.paths.len or row.binds.len != modules.paths.len or
                row.line_starts.len == 0 or row.line_starts[0] != 0 or row.line_starts[row.line_starts.len - 1] > text.len) return error.BadImage;
            const src = try a.create(diag.Source);
            src.* = .{ .name = f.name, .text = text, .module = f.module, .root = false, .in_std = true, .line_starts = row.line_starts, .own_lines = ownLines(in.internals, f.module) };
            file.* = .{ .src = src, .is_test_file = false, .bad_imports = &.{}, .modules = modules, .imports = row.imports, .binds = row.binds, .c_import = row.c_import, .last_import = row.last_import };
            if (row.c_import != null) if (try headerFor(context, a, f)) |binding| {
                const h = binding.header;
                if (h.table == null or h.table.?.errors.len != 0) return error.BadImage;
                if (hashes[binding.index] == null) hashes[binding.index] = try fingerprints.headerFingerprint(&h.table.?);
                file.c = h;
            };
        }
        if (!installed.matchesHeaders(&hashes)) return error.BadImage;
        const p = try r.bind(files, in.target);
        if (!installed.matchesHeaders(&p.table.leaves.?.headers)) return error.BadImage;
        return p;
    }

    fn bind(r: *Reader, files: []const tables.FileScope, target: Target) wire.Error!prefix.Prefix {
        const d = &r.decoder;
        const a = d.a;
        d.bindings.files = files;
        const x = try a.create(Indexes);
        x.* = try r.rows.get(.indexes).row(d, Indexes, 0);
        const nt = r.rows.get(.types).len;
        const ns = r.rows.get(.signatures).len;
        if (x.n_types != nt or x.present.len != ns or
            x.count != nt + ns + r.rows.get(.constants).len or x.written.end > ns or x.nominal.end > nt or
            x.written.start != 0 or x.nominal.start != 0) return error.BadImage;
        const diags = try a.create(diag.List);
        diags.* = .{ .arena = a };
        const ts = try a.create(Types);
        ts.* = .{
            .arena = a,
            .diags = diags,
            .files = files,
            .target = target,
            .frozen = try r.lazy(.types, types.TypeInfo),
            .format_iface = x.format_iface,
            .static_self = x.static_self,
            .lines = x.lines,
            .std_origin = x.std_origin,
            .std_decls = x.std_decls,
            .made = try r.closed(.made, @FieldType(Types, "made")),
            .type_spellings = .{ .own = x.type_spellings },
            .constant_spellings = .{ .own = x.constant_spellings },
            .defaults = .{ .values = .{ .own = x.values }, .uses = x.uses },
            .c_fns = x.c_fns,
            .ready = true,
            .fns_ready = true,
        };
        const consts = try a.create(tables.Consts);
        consts.* = .{ .frozen = try r.lazy(.constants, tables.Constant), .by_name = try r.closed(.constants_index, @FieldType(tables.Consts, "by_name")) };
        const leaves = try a.create(fingerprints.Library);
        leaves.* = .{
            .types = x.n_types,
            .n_sigs = @intCast(ns),
            .count = x.count,
            .headers = x.headers,
            .candidates = .{
                .top = try r.closed(.candidate_top, @FieldType(fingerprints.Index, "top")),
                .attached = try r.closed(.candidate_attached, @FieldType(fingerprints.Index, "attached")),
            },
        };
        const t = try a.create(Table);
        t.* = .{
            .sigs = try r.lazy(.signatures, tables.Signature),
            .layouts = try r.lazy(.layouts, C.TypeDecl),
            .list = ts,
            .consts = consts,
            .import_members = try r.lazy(.import_members, @import("declarations.zig").ImportMember),
            .written = x.written,
            .nominal = x.nominal,
            .builtins = x.builtins,
            .hashing = x.hashing,
            .by_name = try r.closed(.by_name, @FieldType(Table, "by_name")),
            .type_by_name = try r.closed(.type_by_name, @FieldType(Table, "type_by_name")),
            .first_paired = try r.closed(.first_paired, @FieldType(Table, "first_paired")),
            .attached = try r.closed(.attached, @FieldType(Table, "attached")),
            .value_fns = try r.closed(.value_fns, @FieldType(Table, "value_fns")),
            .operators = try r.closed(.operators, @FieldType(Table, "operators")),
            .context_methods = try r.closed(.context_methods, @FieldType(Table, "context_methods")),
            .rejected = &.{},
            .leaves = leaves,
            .export_facts = true,
        };
        var c_files: std.ArrayList(tables.FileScope) = .empty;
        for (files) |f| {
            try t.sources.put(a, f.src.name, f.src);
            if (f.c_import != null) try c_files.append(a, f);
        }
        t.c_files = c_files.items;
        return .{
            .link = try r.lazy(.link, @import("../std_reach.zig").Parts),
            .present = x.present,
            .table = t,
            .stubs = try r.lazy(.stubs, C.Function),
            .templates = try r.lazy(.templates, ?prefix.Template),
        };
    }
};

test "late damage keeps the addresses of previously demanded objects" {
    const Node = struct { next: ?*const @This() };
    const leaf: Node = .{ .next = null };
    const parent: Node = .{ .next = &leaf };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Exercise the demand boundary with a two-row graph instead of running
    // the library checker. Only the row directory and object stream matter.
    var encoder: wire.Encoder = .{ .a = a, .bindings = .{ .files = &.{} } };
    var good: image.Sections = .initFill(try encoder.rows(u8, &.{}));
    good.set(.indexes, try encoder.rows(u8, &.{0}));
    good.set(.constants, try encoder.rows(*const Node, &.{ &leaf, &parent }));
    good.set(.objects, encoder.objects.items);
    var bad = good;
    const objects = try a.dupe(u8, good.get(.objects));
    objects[objects.len - 1] ^= 1;
    bad.set(.objects, objects);
    var r = try Reader.open(a, bad, 0);
    r.recovery = .{ .context = &good, .rebuild = struct {
        fn rebuild(ctx: *anyopaque, _: Allocator) !image.Sections {
            const sections: *const image.Sections = @ptrCast(@alignCast(ctx));
            return sections.*;
        }
    }.rebuild };
    const rows = try r.lazy(.constants, *const Node);
    const first = rows.get(0).*;
    try std.testing.expect(r.recovery != null);
    try std.testing.expect(rows.get(1).*.next.? == first);
    try std.testing.expect(r.recovery == null);
    try std.testing.expect(rows.get(0).* == first);
}

test "std declarations: row order, shared objects, damaged references and unread rows" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Node = struct { child: ?*const @This(), label: []const u8, size: u23 };
    const one: Node = .{ .child = null, .label = "leaf", .size = 3 };
    const two: Node = .{ .child = &one, .label = "branch", .size = 100 };
    var writer: wire.Encoder = .{ .a = a, .bindings = .{ .files = &.{} } };
    const bytes = try a.dupe(u8, try writer.rows(*const Node, &.{ &one, &two, &two }));
    const rows = try wire.Rows.open(bytes);
    var d: wire.Decoder = .{ .a = a, .bindings = writer.bindings, .objects = writer.objects.items };
    bytes[bytes.len - 1] ^= 1;
    const branch = try rows.row(&d, *const Node, 1);
    const leaf = try rows.row(&d, *const Node, 0);
    try std.testing.expect(branch.child.? == leaf);
    try std.testing.expectEqualStrings("leaf", leaf.label);
    try std.testing.expectEqual(100, branch.size);
    try std.testing.expectError(error.BadImage, rows.row(&d, *const Node, 2));
    try std.testing.expectError(error.BadImage, rows.row(&d, *const Node, 3));
    var truncated: wire.Decoder = .{ .a = a, .bindings = d.bindings, .objects = d.objects[0 .. d.objects.len - 1] };
    try std.testing.expectError(error.BadImage, rows.row(&truncated, *const Node, 1));
    artifact.put(bytes, 4, std.math.maxInt(u32));
    try std.testing.expectError(error.BadImage, rows.row(&d, *const Node, 0));
    try std.testing.expectError(error.BadImage, rows.row(&d, *const Node, 1));
}

test "fixture prototype references: positions past 16 bits stay bound, unbound ones are objects" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = @import("../c_header_table.zig");
    const fn_type: c.FnType = .{ .params = &.{}, .result = .void, .c_params = &.{}, .c_result = "void", .names = &.{}, .variadic = false, .spelling = "void (*)(void)", .declarator = "" };
    const proto: c.Function = .{ .params = &.{}, .result = .void, .c_params = &.{}, .c_result = "void", .variadic = false, .old_style = false, .defined = false, .symbol = "", .c_type = "void (*)(void)", .type = &fn_type, .at = .{ .file = "big.h", .line = 1, .col = 1, .text = "" } };
    var table: c.Table = .{ .target = .x86_64_linux };
    for (0..70000) |i| {
        var f = proto;
        f.symbol = try std.fmt.allocPrint(a, "f{d}", .{i});
        try table.functions.put(a, f.symbol, f);
    }
    var unbound = proto;
    unbound.symbol = "loose";
    const values = table.functions.values();
    const refs: []const *const c.Function = &.{ &values[1], &values[32767], &values[32768], &values[65535], &values[69999], &unbound, &values[40000], &unbound };
    const tables_: []const *const c.Table = &.{&table};
    var e: wire.Encoder = .{ .a = a, .bindings = .{ .files = &.{}, .c_tables = tables_ }, .pending = .empty };
    const bytes = try e.rows(*const c.Function, refs);
    const offsets = try e.drain();
    // Only the loose prototype and its function type are objects.
    try std.testing.expectEqual(2, offsets.len);
    var d: wire.Decoder = .{ .a = a, .bindings = e.bindings, .objects = e.objects.items, .offsets = offsets };
    const rows = try wire.Rows.open(bytes);
    for (refs, 0..) |ref, i| {
        const got = try rows.row(&d, *const c.Function, i);
        if (ref == &unbound) {
            try std.testing.expect(got != &unbound);
            try std.testing.expectEqualStrings("loose", got.symbol);
        } else try std.testing.expect(got == ref);
    }
    try std.testing.expect(try rows.row(&d, *const c.Function, 5) == try rows.row(&d, *const c.Function, 7));
}

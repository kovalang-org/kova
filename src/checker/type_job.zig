//! A body reads the types already published and builds new ones privately. The
//! serial driver publishes in check order, so the ids in a checked body don't
//! need rewriting, nor the indices of what it adds to a C header's lists
//! (`Usage`), numbered after the published entries. Both rely on nothing
//! publishing while a body is checked, which `publish` asserts; bodies checked
//! at once would have to renumber both. A speculative check uses the same
//! boundary but never publishes.

const std = @import("std");
const arena_backing = @import("../arena_backing.zig");
const Allocator = std.mem.Allocator;
const diag = @import("../diag.zig");
const Header = @import("../c_header.zig").Header;
const Table = @import("tables.zig").Table;
const Types = @import("types.zig").Types;
const TypeInfo = @import("types.zig").TypeInfo;
const kernel = @import("kernel_trace.zig");

/// Interning and spelling maps read through to the input and allocate only on
/// insertion. Keys and values outlive the map buffers.
pub fn Overlay(comptime Map: type, comptime K: type, comptime V: type) type {
    return struct {
        own: Map = .empty,
        closed: ?*const @import("../checked.zig").Frozen(Bucket) = null,

        parent: ?*const @This() = null,
        scratch: ?Allocator = null,

        pub const empty: @This() = .{};

        // Only maps whose context hashes logical fields (never addresses)
        // may have an installed run. Keep collision order within a bucket;
        // a lookup decodes one row, not the whole index.
        pub const Bucket = []const Map.KV;
        const Context = @typeInfo(@TypeOf(Map.getContext)).@"fn".param_types[2].?;

        pub fn bucket(key: K, n: usize) usize {
            return (Context{}).hash(key) % n;
        }

        pub const get = if (kernel.enabled and K == Types.Made) tracedGet else probe;

        fn tracedGet(m: *const @This(), key: K) ?V {
            const result = m.probe(key);
            if (kernel.active) |trace| trace.noteGet(m, key, result);
            return result;
        }

        fn probe(m: *const @This(), key: K) ?V {
            if (m.own.get(key)) |value| return value;
            if (m.closed) |rows| {
                for (rows.get(bucket(key, rows.len)).*) |entry| {
                    if ((Context{}).eql(key, entry.key)) return entry.value;
                }
                return null;
            }
            return if (m.parent) |p| p.probe(key) else null;
        }

        pub fn put(m: *@This(), arena: Allocator, key: K, value: V) !void {
            try m.own.put(m.scratch orelse arena, key, value);
            if (kernel.enabled and K == Types.Made) if (kernel.active) |trace| trace.notePut(m, key, value);
        }

        pub fn any(m: *const @This()) bool {
            return m.own.count() != 0 or m.closed != null or (if (m.parent) |p| p.any() else false);
        }

        fn publish(m: *const @This(), dest: *@This(), arena: Allocator) !void {
            var it = m.own.iterator();
            while (it.next()) |e| {
                // The transfer is not a second interning event.
                if (kernel.enabled and K == Types.Made) {
                    try dest.own.put(dest.scratch orelse arena, e.key_ptr.*, e.value_ptr.*);
                } else try dest.put(arena, e.key_ptr.*, e.value_ptr.*);
            }
        }
    };
}

/// Contiguous private storage keeps field walks and type queries on slices.
/// Between serial jobs, keep the prefix and copy only intervening appends from
/// specialization. A discarded or independently checked job must not return
/// its buffer to this serial workspace. Semantic changes to old slots go through `edit` and publish
/// below. Derived caches (`held`, `thread`) can differ in either copy.
pub const Workspace = struct {
    allocator: Allocator = arena_backing.allocator,
    list: std.ArrayList(TypeInfo) = .empty,
    repair: @import("typed_locals.zig").RepairSource = .{},

    pub fn sync(w: *Workspace, base: *const Types) !void {
        const list = base.typeSlice().local;
        try w.list.appendSlice(w.allocator, list[w.list.items.len..]);
    }

    pub fn deinit(w: *Workspace) void {
        w.list.deinit(w.allocator);
        w.repair.deinit(w.allocator);
    }
};

pub const Job = struct {
    scratch: Allocator,
    prefix: usize = 0,
    workspace: ?*Workspace = null,
    edits: std.ArrayList(u32) = .empty,
    headers: std.AutoHashMapUnmanaged(*Header, Usage) = .empty,
    function_values: std.ArrayList(u32) = .empty,

    pub fn begin(j: *Job, base: *const Table, local: *Types, workspace: *Workspace, diags: *diag.List) !Table {
        const from = base.list;
        std.debug.assert(from.ready and from.fns_ready and from.blame == null and from.filling.items.len == 0 and from.refill.items.len == 0);
        j.prefix = from.typeSlice().len;
        j.workspace = workspace;
        try workspace.sync(from);
        local.* = .{
            .arena = from.arena,
            .diags = diags,
            .target = from.target,
            .packages = from.packages,
            .job = j,
            .input = from,
            .list_allocator = workspace.allocator,
            .list = workspace.list,
            .frozen = from.frozen,
            .lines = from.lines,
            .made = .{ .parent = &from.made, .scratch = j.scratch },
            .type_spellings = .{ .parent = &from.type_spellings, .scratch = j.scratch },
            .constant_spellings = .{ .parent = &from.constant_spellings, .scratch = j.scratch },
            .defaults = .{ .values = .{ .parent = &from.defaults.values, .scratch = j.scratch } },
            .ready = true,
            .fns_ready = true,
            .static_self = from.static_self,
            .std_decls = from.std_decls,
            .origin = from.origin,
            .std_origin = from.std_origin,
            .endless = try from.endless.clone(j.scratch),
            .c_fns = try from.c_fns.clone(j.scratch),
            .fn_entries = try from.fn_entries.clone(j.scratch),
        };
        workspace.list = .empty;
        var view = base.*;
        view.list = local;
        return view;
    }

    /// Transfer a completed serial job before consuming its body or diagnostics.
    /// The storage replay stops after the row and interning transfer.
    pub fn publish(j: *Job, local: *Types, dest: *const Table, comptime part: enum { all, kernel }) !void {
        const to = dest.list;
        std.debug.assert(to == local.input.? and to.job == null and to.typeSlice().len == j.prefix);
        const arena = to.arena;
        // Transfer only this job’s new rows, without scanning the shared prefix.
        const rows = local.typeSlice().local;
        try to.list.appendSlice(to.listAllocator(), rows[j.prefix - local.frozen.len ..]);
        for (j.edits.items) |i| to.typeAt(i).* = local.typeAt(i).*;
        try local.made.publish(&to.made, arena);
        if (kernel.enabled) if (kernel.active) |trace| trace.notePublish(j, local, to);
        if (part == .kernel) return;
        try local.type_spellings.publish(&to.type_spellings, arena);
        try local.constant_spellings.publish(&to.constant_spellings, arena);
        try local.defaults.values.publish(&to.defaults.values, arena);
        var defaults = local.defaults.uses.iterator();
        while (defaults.next()) |e| {
            const out = try to.defaults.uses.getOrPut(arena, e.key_ptr.*);
            if (!out.found_existing) out.value_ptr.* = .empty;
            try out.value_ptr.appendSlice(arena, e.value_ptr.items);
        }
        try to.endless.appendSlice(arena, local.endless.items[to.endless.items.len..]);
        try to.c_fns.appendSlice(arena, local.c_fns.items[to.c_fns.items.len..]);
        try to.fn_entries.appendSlice(arena, local.fn_entries.items[to.fn_entries.items.len..]);
        var headers = j.headers.iterator();
        while (headers.next()) |e| {
            const h = e.key_ptr.*;
            const own = e.value_ptr;
            // The C side file uses first-use order: a new name goes last, an
            // upgrade keeps its place, and a name that declares never stops.
            for (own.used.keys(), own.used.values()) |name, declares| {
                const at = try h.used.getOrPut(arena, name);
                if (!at.found_existing or declares) at.value_ptr.* = declares;
            }
            inline for (comptime std.enums.values(CList)) |l| {
                const added = @field(own, @tagName(l));
                const list = &@field(h, @tagName(l));
                std.debug.assert(list.items.len == added.from);
                try list.appendSlice(arena, added.items.items);
            }
        }
        for (j.function_values.items) |i| dest.function_values[i] = true;
    }

    /// What this job adds to `h`, made on its first write to `h`.
    pub fn usage(j: *Job, h: *Header, input: *const Types) !*Usage {
        const out = try j.headers.getOrPut(j.scratch, h);
        if (!out.found_existing) out.value_ptr.* = .{
            .macro_fields = .{ .from = input.cCount(h, .macro_fields) },
            .callbacks = .{ .from = input.cCount(h, .callbacks) },
            .pointer_calls = .{ .from = input.cCount(h, .pointer_calls) },
        };
        return out.value_ptr;
    }
};

/// The lists of a C header that a check adds to (see `Header`).
pub const CList = enum { macro_fields, callbacks, pointer_calls };

pub fn CItem(comptime l: CList) type {
    return @typeInfo(@FieldType(@FieldType(Header, @tagName(l)), "items")).pointer.child;
}

/// What a body adds to a C header's usage over its input, which stays read-only
/// until publishing: names new to it or upgraded to declare, and each list's new
/// entries, numbered after the input's `from`.
pub const Usage = struct {
    used: std.StringArrayHashMapUnmanaged(bool) = .empty,
    macro_fields: Added(.macro_fields),
    callbacks: Added(.callbacks),
    pointer_calls: Added(.pointer_calls),

    fn Added(comptime l: CList) type {
        return struct { from: usize, items: std.ArrayList(CItem(l)) = .empty };
    }
};

/// An unpublished child of the current body. Its workspace and private maps
/// are allocated in the caller's scratch arena and are never returned for reuse.
pub fn discard(base: *const Table, scratch: Allocator, local: *Types, job: *Job, diags: *diag.List) !Table {
    var workspace: Workspace = .{ .allocator = scratch };
    job.* = .{ .scratch = scratch };
    const view = try job.begin(base, local, &workspace, diags);
    job.workspace = null;
    return view;
}

test "a discarded body cannot establish an instance's source location or claim a type error" {
    const C = @import("../checked.zig");
    const Type = C.Type;
    var memory: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var real = try diag.Source.init(arena, "main.kova", "struct Giant<T>\n");
    real.in_std = true; // Supplies the compiler's array declarations with a source.
    const synthetic = try diag.Source.init(arena, "main.kova", "struct Giant<T>\n\nlet _ = m.at(1).huge()\n");
    var live: diag.List = .{ .arena = arena };
    var base: Types = .{ .arena = arena, .diags = &live, .target = @import("../host/target.zig").target, .ready = true, .fns_ready = true };
    const param = Type.ofNamed(0);
    const args = [_]Type{param};
    var fields = [_]TypeInfo.Field{.{ .name = "value", .start = 0, .type = param.optional() }};
    try base.appendType(.{ .name = "T", .src = &real, .name_start = 13, .line = 1, .in_test_file = false, .fields = &.{}, .param = true, .open = true });
    try base.appendType(.{ .name = "Giant", .src = &real, .name_start = 7, .line = 1, .in_test_file = false, .fields = &fields, .generic = 1, .args = &args, .open = true });
    var deep: Type = .u8;
    for (0..Type.max_depth) |_| deep = deep.optional();
    const table: Table = .{ .list = &base, .nominal = .{ .end = 2 }, .by_name = .empty, .type_by_name = .empty, .rejected = &.{}, .consts = undefined };
    var trial: diag.List = .{ .arena = arena, .trial = true };
    var workspace: Workspace = .{ .allocator = arena };
    var job: Job = .{ .scratch = arena };
    var local: Types = undefined;
    _ = try job.begin(&table, &local, &workspace, &trial);
    local.spot = .{ .diags = &trial, .src = &synthetic, .at = 17 };
    const large = try local.array(1 << 50, .u8);
    try std.testing.expectEqual(&synthetic, local.typeAt(large.namedIndex().?).seen.?.src);
    _ = try local.instance(1, &.{deep});
    try std.testing.expectEqualStrings("optional-depth", trial.items.items[0].name);
    try std.testing.expectEqual(@as(usize, 2), base.typeSlice().len);
    try std.testing.expectEqual(@as(usize, 0), live.items.items.len);
    try std.testing.expect(base.made.get(.{ .array = 1 << 50 }) == null);

    var accepted: diag.List = .{ .arena = arena };
    job = .{ .scratch = arena };
    _ = try job.begin(&table, &local, &workspace, &accepted);
    local.spot = .{ .diags = &accepted, .src = &real, .at = 7 };
    try std.testing.expectEqual(large, try local.array(1 << 50, .u8));
    _ = try local.instance(1, &.{deep});
    // The trial must not suppress the real report at the generic declaration.
    try std.testing.expectEqualStrings("optional-depth", accepted.items.items[0].name);
    try job.publish(&local, &table, .all);
    try std.testing.expectEqual(&real, base.typeAt(large.namedIndex().?).seen.?.src);
    try std.testing.expectEqual(large, try base.array(1 << 50, .u8));
}

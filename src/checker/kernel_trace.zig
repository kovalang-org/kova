//! Storage pilot trace, from the body-checking phase of a source-only build.
//! Takes snapshots only of ordinary tables. It never reads a lazy installed row.
const std = @import("std");
const tables = @import("tables.zig");
const types = @import("types.zig");
const Made = types.Types.Made;
const MadeIndex = @FieldType(types.Types, "made");
const A = std.mem.Allocator;

pub const env_name = "KOVA_INTERNAL_CHECKER_KERNEL";
pub const magic = "KCKERN01";
pub const none = std.math.maxInt(u32);
pub const Op = enum(u64) {
    lane = 1,
    scope,
    lookup_scope,
    lookup_symbol,
    lookup_made,
    put_made,
    begin_job,
    publish,
    end_job,
    end_lane,
    end,
};

// The normal compiler and standalone replay have no observer path at all.
const root = @import("root");
pub const enabled = @hasDecl(root, "enable_checker_kernel") and root.enable_checker_kernel;
pub var active: ?*Trace = null;

pub const Tape = struct {
    bytes: std.ArrayList(u8) = .empty,
    a: A,

    pub fn word(t: *Tape, x: u64) A.Error!void {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u64, &raw, x, .little);
        try t.bytes.appendSlice(t.a, &raw);
    }

    fn blob(t: *Tape, bytes: []const u8) A.Error!void {
        try t.word(bytes.len);
        try t.bytes.appendSlice(t.a, bytes);
        try t.bytes.appendNTimes(t.a, 0, (0 -% bytes.len) % 8);
    }

    fn op(t: *Tape, code: Op) A.Error!void {
        try t.word(@backingInt(code));
    }

    fn key(t: *Tape, k: Made) A.Error!void {
        try t.word(@backingInt(std.meta.activeTag(k)));
        switch (k) {
            .instance => |v| {
                try t.word(v.generic);
                try t.blob(std.mem.sliceAsBytes(v.args));
            },
            .array => |v| try t.word(v),
            .func => |v| {
                try t.word(@intFromBool(v.ret));
                try t.blob(std.mem.sliceAsBytes(v.modes));
            },
            .bare_func, .pointer => {},
            .export_fn => |v| try t.word(@backingInt(v)),
            .c_record => |v| {
                try t.blob(v.header);
                try t.blob(v.spelling);
            },
        }
    }

    // A row's portable header. Fields, variants and the rest of the compiler's
    // payload stay opaque to this pilot, which only transfers rows and edits.
    pub fn row(t: *Tape, info: *const types.TypeInfo) A.Error!void {
        try t.word(info.generic orelse none);
        try t.word(info.name_start);
        try t.blob(info.name);
        try t.blob(std.mem.sliceAsBytes(info.args));
    }
};

pub const Trace = struct {
    input: Tape,
    output: Tape,
    failed: bool = false,
    root: ?*const MadeIndex = null,
    job: ?*const MadeIndex = null,
    symbols: ?*const tables.Names = null,
    frozen_count: usize = 0,
    scopes: std.AutoHashMapUnmanaged([*]const ?[]const u8, Scope) = .empty,

    const Scope = struct { id: u32, recorded: bool = false };

    pub fn init(a: A) Trace {
        var t: Trace = .{ .input = .{ .a = a }, .output = .{ .a = a } };
        t.input.bytes.appendSlice(a, magic) catch {
            t.failed = true;
        };
        return t;
    }

    pub fn write(t: *Trace, io: std.Io, path: []const u8) !void {
        if (t.failed or t.root != null or t.input.bytes.items.len == magic.len) return;
        try t.input.op(.end);
        const out_path = try std.fmt.allocPrint(t.input.a, "{s}.out", .{path});
        const dir = std.Io.Dir.cwd();
        try dir.writeFile(io, .{ .sub_path = out_path, .data = t.output.bytes.items, .flags = .{ .exclusive = true } });
        try dir.writeFile(io, .{ .sub_path = path, .data = t.input.bytes.items, .flags = .{ .exclusive = true } });
    }

    pub fn begin(t: *Trace, table: *const tables.Table, files: []const tables.FileScope) bool {
        const names = &table.by_name;
        const made = &table.list.made;
        if (t.failed or t.root != null or table.list.frozen.demand != null or
            names.closed != null or made.closed != null or
            (names.parent != null and (names.parent.?.closed != null or names.parent.?.parent != null)) or
            (made.parent != null and (made.parent.?.closed != null or made.parent.?.parent != null))) return false;
        t.start(table, files) catch {
            t.failed = true;
            return false;
        };
        return true;
    }

    fn start(t: *Trace, table: *const tables.Table, files: []const tables.FileScope) !void {
        try t.input.op(.lane);
        t.frozen_count = table.list.frozen.len;
        try t.input.word(t.frozen_count);
        try nameMap(&t.input, &table.by_name.own);
        try nameMap(&t.input, if (table.by_name.parent) |p| &p.own else &.empty);
        try madeMap(&t.input, &table.list.made.own);
        try madeMap(&t.input, if (table.list.made.parent) |p| &p.own else &.empty);
        if (files.len == 0) {
            try t.input.word(0);
            try t.input.word(0);
        } else {
            try nameMap(&t.input, &files[0].modules.by_path);
            try nameMap(&t.input, &files[0].modules.by_names);
        }
        t.scopes.clearRetainingCapacity();
        for (files, 0..) |f, i| {
            if (f.modules != files[0].modules) continue;
            // Binds are immutable for written files. A synthetic scope with
            // new bindings has a different buffer and is outside the trace.
            try t.scopes.put(t.input.a, f.binds.ptr, .{ .id = @intCast(i) });
        }
        t.root = &table.list.made;
        t.symbols = &table.by_name;
    }

    pub fn end(t: *Trace) void {
        t.root = null;
        t.symbols = null;
        t.input.op(.end_lane) catch {
            t.failed = true;
        };
    }

    fn madeMap(w: *Tape, map: *const Made.Map) !void {
        try w.word(map.count());
        var keys = map.iterator();
        while (keys.next()) |item| {
            try w.key(item.key_ptr.*);
            try w.word(item.value_ptr.*);
        }
    }

    fn nameMap(w: *Tape, map: *const std.StringHashMapUnmanaged(u32)) !void {
        // Declaration/module IDs, not bucket order, order the snapshot.
        const Entry = struct { name: []const u8, id: u32 };
        const entries = try w.a.alloc(Entry, map.count());
        var it = map.iterator();
        for (entries) |*entry| {
            const item = it.next().?;
            entry.* = .{ .name = item.key_ptr.*, .id = item.value_ptr.* };
        }
        std.mem.sort(Entry, entries, {}, struct {
            fn before(_: void, a: Entry, b: Entry) bool {
                return a.id < b.id or (a.id == b.id and std.mem.lessThan(u8, a.name, b.name));
            }
        }.before);
        try w.word(entries.len);
        for (entries) |e| {
            try w.blob(e.name);
            try w.word(e.id);
        }
    }

    pub noinline fn noteSymbol(t: *Trace, map: *const tables.Names, name: []const u8, result: ?u32) void {
        const base = t.symbols orelse return;
        if (t.failed or map.own.metadata != base.own.metadata or map.closed != null or map.parent != base.parent) return;
        t.noteName(.lookup_symbol, name, result) catch {
            t.failed = true;
        };
    }

    fn noteName(t: *Trace, op: Op, name: []const u8, result: ?u32) !void {
        try t.input.op(op);
        try t.input.blob(name);
        try t.output.word(result orelse none);
    }

    pub noinline fn noteScope(t: *Trace, f: tables.FileScope, name: []const u8, result: ?u32) void {
        if (t.failed or t.root == null) return;
        const scope = t.scopes.getPtr(f.binds.ptr) orelse return;
        t.scopeProbe(scope, f, name, result) catch {
            t.failed = true;
        };
    }

    fn scopeProbe(t: *Trace, scope: *Scope, f: tables.FileScope, name: []const u8, result: ?u32) !void {
        if (!scope.recorded) {
            try t.input.op(.scope);
            try t.input.word(scope.id);
            try t.input.word(f.binds.len);
            var count: usize = 0;
            for (f.binds) |b| if (b != null) {
                count += 1;
            };
            try t.input.word(count);
            for (f.binds, f.imports, 0..) |b, at, module| if (b) |text| {
                try t.input.word(module);
                try t.input.word(at.?);
                try t.input.blob(text);
            };
            scope.recorded = true;
        }
        try t.input.op(.lookup_scope);
        try t.input.word(scope.id);
        try t.input.blob(name);
        try t.output.word(result orelse none);
    }

    fn side(t: *const Trace, map: *const MadeIndex) ?u64 {
        if (t.failed) return null;
        if (map == t.root) return 0;
        if (map == t.job) return 1;
        return null;
    }

    pub noinline fn noteGet(t: *Trace, map: *const MadeIndex, k: Made, result: ?u32) void {
        const side_id = t.side(map) orelse return;
        t.madeEvent(.lookup_made, side_id, k, result orelse none) catch {
            t.failed = true;
        };
    }

    pub noinline fn notePut(t: *Trace, map: *const MadeIndex, k: Made, value: u32) void {
        const side_id = t.side(map) orelse return;
        t.madeEvent(.put_made, side_id, k, value) catch {
            t.failed = true;
        };
    }

    fn madeEvent(t: *Trace, op: Op, side_id: u64, k: Made, value: u32) !void {
        try t.input.op(op);
        try t.input.word(side_id);
        try t.input.key(k);
        if (op == .put_made) try t.input.word(value) else try t.output.word(value);
    }

    pub fn beginJob(t: *Trace, local: *const MadeIndex) bool {
        if (t.failed or t.root == null or t.job != null or local.parent != t.root) return false;
        t.input.op(.begin_job) catch {
            t.failed = true;
            return false;
        };
        t.job = local;
        return true;
    }

    pub fn endJob(t: *Trace) void {
        t.job = null;
        t.input.op(.end_job) catch {
            t.failed = true;
        };
    }

    pub fn notePublish(t: *Trace, j: *const @import("type_job.zig").Job, local: *const types.Types, to: *const types.Types) void {
        if (t.failed or &local.made != t.job or &to.made != t.root) return;
        t.publishRows(j, local.list, to.list) catch {
            t.failed = true;
        };
    }

    fn publishRows(t: *Trace, j: *const @import("type_job.zig").Job, pending: std.ArrayList(types.TypeInfo), published: std.ArrayList(types.TypeInfo)) !void {
        // These are physical row buffers from the completed transfer, not
        // checker reads. Observation must not add a declaration witness.
        const first = j.prefix - t.frozen_count;
        try t.input.op(.publish);
        try t.input.word(first);
        try t.input.word(pending.items.len - first);
        try t.input.word(j.edits.items.len);
        for (pending.items[first..]) |*item| try t.input.row(item);
        for (j.edits.items) |index| {
            const row = index - t.frozen_count;
            try t.input.word(row);
            try t.input.row(&pending.items[row]);
        }
        try t.output.word(published.items.len + t.frozen_count);
        for (published.items[first..]) |*item| try t.output.row(item);
        for (j.edits.items) |index| try t.output.row(&published.items[index - t.frozen_count]);
    }
};

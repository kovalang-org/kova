//! A summary miss in the fragment store takes the same private materializer
//! in a replay as in a build. Neither path reruns specialization or publishes
//! the types or diagnostics from that reconstruction.
const std = @import("std");
const wire = @import("fixture_rows.zig");
const front = @import("front_fixture.zig");
const C = @import("../checked.zig");
const checker = @import("../checker.zig");
const keys = @import("../checker/body_receipt.zig");
const bodies = @import("../checker/body_replay.zig");
const types = @import("../checker/types.zig");
const Io = std.Io;
const A = std.mem.Allocator;
/// A warm hit's body sources and calls, then the completed local types, interning rows and C function slots.
pub const ksw = wire.Format("KSW\x03", struct { sources: Source, types: types.TypeInfo, made: Made, c_functions: u32, fn_entries: types.Types.FnEntry });

const Source = struct {
    key: []const u8,
    body: bodies.Source,
    drops: []const C.facts.ValueTypeId,
    recipes: []const C.Replay.Recipe,
    calls: []const u32,
};
const Made = struct { key: types.Types.Made, index: u32 };

pub fn record(sink: wire.Sink, module: C.Module, cache: *const checker_cache.Cache, tests: bool) !void {
    const observed = keys.core_keys orelse return error.MissingKeys;
    var arena: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ty = cache.table.list;
    var e: wire.Encoder = .init(a, .{ .files = ty.files }, ksw.layout);
    var rows: std.ArrayList(Source) = try .initCapacity(a, cache.summaries.count());
    var slots = cache.summaries.iterator();
    while (slots.next()) |at| {
        // The store also summarizes bodies this build doesn't compile: a program's
        // tests, an uncalled public function, a generic one. The core plans only
        // reached, non-generic functions (and a test image's tests, which this
        // fixture can't hold), and only those have keys.
        if (at.key_ptr.test_) {
            if (tests) return error.UnsupportedFixture;
            continue;
        }
        const f = module.functionAt(at.key_ptr.ordinal);
        if (!f.reached or f.generic) continue;
        const identity = f.identity orelse return error.MissingKeys;
        const key = observed.bodies.get(identity.ptr) orelse return error.MissingKeys;
        const sum = at.value_ptr.*;
        rows.appendAssumeCapacity(.{ .key = key.text, .body = cache.replay_sources.items[@backingInt(sum.id)], .drops = sum.drops, .recipes = sum.recipes, .calls = sum.calls });
    }
    std.mem.sort(Source, rows.items, {}, struct {
        fn less(_: void, x: Source, y: Source) bool {
            return std.mem.lessThan(u8, x.key, y.key);
        }
    }.less);
    const made = try a.alloc(Made, ty.made.own.count());
    var interned = ty.made.own.iterator();
    for (made) |*m| {
        const row = interned.next().?;
        m.* = .{ .key = row.key_ptr.*, .index = row.value_ptr.* };
    }
    std.mem.sort(Made, made, {}, struct {
        fn less(_: void, x: Made, y: Made) bool {
            return x.index < y.index;
        }
    }.less);
    try e.add(Source, rows.items);
    try e.add(types.TypeInfo, cache.table.types().local);
    try e.add(Made, made);
    try e.add(u32, ty.c_fns.items);
    try e.add(types.Types.FnEntry, ty.fn_entries.items);
    try e.save(sink, try std.fmt.allocPrint(a, "warm-{d}.ksw", .{sink.core}));
}

const checker_cache = @import("../checker/check_cache.zig");

pub const Replay = struct {
    workspace: bodies.Workspace = .{},
    table: ?*const @import("../checker/tables.zig").Table = null,
    rows: []const Source = &.{},
    summaries: C.Replay.Summaries = .empty,

    pub fn open(a: A, io: Io, env: *const std.process.Environ.Map, path: []const u8, front_path: []const u8, declarations_path: []const u8) !Replay {
        const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(512 * 1024 * 1024));
        var d = try wire.Decoder.open(a, bytes, ksw.layout);
        const input = try a.create(front.Input);
        input.* = try front.load(a, io, env, front_path);
        // Build the private indexes from declaration inputs only. The cache
        // has already resolved calls and recorded all demand to replay below.
        const prefix = if (input.opts.std_prefix) |p| p.table else null;
        const pass = try checker.passOne(a, input.units, input.std_modules, &input.diags, input.opts, prefix) orelse return error.BadFixture;
        errdefer pass.deinit();
        try (try front.Restore.read(a, io, declarations_path)).apply(&pass.table);
        if (checker.hasError(input.diags.items.items)) return error.BadFixture;
        const ty = pass.table.list;
        d.rows.bindings.files = ty.files;
        const rows = try d.read(Source);
        const final_types = try d.read(types.TypeInfo);
        const made = try d.read(Made);
        const c_fns = try d.read(u32);
        const fn_entries = try d.read(types.Types.FnEntry);
        try d.end();
        if (rows.len == 0 or final_types.len < ty.list.items.len) return error.BadFixture;
        // The recorded prefix includes the final local types, after demand.
        // Subsequent materialization only creates a private type job over it.
        ty.list.deinit(ty.listAllocator());
        ty.list_allocator = a;
        ty.list = .fromOwnedSlice(final_types);
        ty.c_fns = .fromOwnedSlice(c_fns);
        ty.fn_entries = .fromOwnedSlice(fn_entries);
        ty.made.own.clearRetainingCapacity();
        for (made) |m| try ty.made.put(a, m.key, m.index);
        var r: Replay = .{ .table = &pass.table, .rows = rows };
        for (rows, 0..) |row, i| {
            if (row.body.root.ordinal >= pass.table.sigCount() or r.summaries.contains(row.body.root)) return error.BadFixture;
            try r.summaries.put(a, row.body.root, .{
                .id = @fromBackingInt(@as(u32, @intCast(i))),
                .calls = try a.dupe(u32, row.calls),
                .drops = row.drops,
                .recipes = row.recipes,
            });
        }
        return r;
    }

    pub fn materialize(r: *Replay, a: A, id: C.Replay.Id, calls: []const u32) !C.Body {
        const i = @backingInt(id);
        if (i >= r.rows.len or !std.mem.eql(u32, calls, r.rows[i].calls)) return error.UnrecordedSummary;
        return r.workspace.materialize(a, r.table.?, r.rows[i].body, calls);
    }

    pub fn deinit(r: *Replay) void {
        r.workspace.deinit();
    }
};

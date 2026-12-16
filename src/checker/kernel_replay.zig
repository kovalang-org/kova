//! Zig baseline: replay the trace through the checker's own lookup and publish routines.
const std = @import("std");
const tables = @import("tables.zig");
const Types = @import("types.zig").Types;
const Info = @import("types.zig").TypeInfo;
const jobs = @import("type_job.zig");
const Job = jobs.Job;
const trace = @import("kernel_trace.zig");
const C = @import("../checked.zig");
const A = std.mem.Allocator;
const Scratch = @import("../scratch_arena.zig");
const Made = Types.Made;

const Input = struct {
    bytes: []align(8) const u8,
    at: usize = trace.magic.len,

    fn word(r: *Input) u64 {
        const start = r.at;
        r.at += 8;
        if (r.at > r.bytes.len) @panic("truncated checker kernel trace");
        return std.mem.readInt(u64, r.bytes[start..][0..8], .little);
    }

    fn blob(r: *Input) []align(8) const u8 {
        const len = r.word();
        const start = r.at;
        r.at += std.mem.alignForward(usize, len, 8);
        if (r.at > r.bytes.len) @panic("truncated checker kernel blob");
        return @alignCast(r.bytes[start..][0..len]);
    }

    fn key(r: *Input, c: *Made.CSpelling) Made {
        return switch (@as(std.meta.Tag(Made), @fromBackingInt(@intCast(r.word())))) {
            .instance => .{ .instance = .{ .generic = @intCast(r.word()), .args = std.mem.bytesAsSlice(C.Type, r.blob()) } },
            .array => .{ .array = r.word() },
            .func => .{ .func = .{ .ret = r.word() != 0, .modes = std.mem.bytesAsSlice(C.Mode, r.blob()) } },
            .bare_func => .bare_func,
            .pointer => .pointer,
            .export_fn => .{ .export_fn = @fromBackingInt(@intCast(r.word())) },
            .c_record => blk: {
                c.* = .{ .header = r.blob(), .spelling = r.blob() };
                break :blk .{ .c_record = c };
            },
        };
    }

    fn row(r: *Input) Info {
        const generic = r.word();
        return .{
            .generic = if (generic == trace.none) null else @intCast(generic),
            .name_start = @intCast(r.word()),
            .name = r.blob(),
            .args = std.mem.bytesAsSlice(C.Type, r.blob()),
            .src = undefined,
            .line = 0,
            .in_test_file = false,
            .fields = &.{},
        };
    }

    fn names(r: *Input, a: A) !std.StringHashMapUnmanaged(u32) {
        var map: std.StringHashMapUnmanaged(u32) = .empty;
        const count: u32 = @intCast(r.word());
        try map.ensureTotalCapacity(a, count);
        for (0..count) |_| map.putAssumeCapacity(r.blob(), @intCast(r.word()));
        return map;
    }
};

const Counts = struct {
    key_bytes: u64 = 0,
    row_bytes: u64 = 0,
    sync_bytes: u64 = 0,
};

fn ownedKey(a: A, key: Made, counts: *Counts) !Made {
    return switch (key) {
        .instance => |x| blk: {
            counts.key_bytes += x.args.len * @sizeOf(C.Type);
            break :blk .{ .instance = .{ .generic = x.generic, .args = try a.dupe(C.Type, x.args) } };
        },
        .func => |x| blk: {
            counts.key_bytes += x.modes.len;
            break :blk .{ .func = .{ .ret = x.ret, .modes = try a.dupe(C.Mode, x.modes) } };
        },
        .c_record => |x| blk: {
            const copy = try a.create(Made.CSpelling);
            counts.key_bytes += @sizeOf(Made.CSpelling) + x.header.len + x.spelling.len;
            copy.* = .{ .header = try a.dupe(u8, x.header), .spelling = try a.dupe(u8, x.spelling) };
            break :blk .{ .c_record = copy };
        },
        else => key,
    };
}

fn replay(in: *Input, out: *trace.Tape, backing: A, counts: *Counts) !void {
    var command: Scratch = .{ .backing = backing };
    defer command.deinit();
    var body: Scratch = .{ .backing = backing };
    defer body.deinit();
    const a = command.allocator();
    var scopes: std.AutoHashMapUnmanaged(u32, tables.FileScope) = .empty;
    var modules: tables.Modules = undefined;
    var table: tables.Table = undefined;
    var names: tables.Names = .empty;
    var frozen: @FieldType(Types, "made") = .empty;
    var frozen_count: u64 = 0;
    var base: Types = .{ .arena = a, .diags = undefined, .target = undefined, .list_allocator = backing };
    var local: Types = .{ .arena = a, .diags = undefined, .target = undefined, .input = &base, .list_allocator = backing };
    defer base.list.deinit(backing);
    defer local.list.deinit(backing);
    var job: Job = .{ .scratch = body.allocator() };
    while (true) {
        switch (std.enums.fromInt(trace.Op, in.word()) orelse return error.UnknownEvent) {
            .lane => {
                frozen_count = in.word();
                table = .{ .list = &base, .by_name = .{ .own = try in.names(a) }, .type_by_name = .empty, .rejected = &.{}, .nominal = undefined, .consts = undefined };
                names = .{ .own = try in.names(a) };
                table.by_name.parent = &names;
                for ([_]*Made.Map{ &base.made.own, &frozen.own }) |map| {
                    const n = in.word();
                    try map.ensureTotalCapacity(a, @intCast(n));
                    for (0..@intCast(n)) |_| {
                        var spelling: Made.CSpelling = undefined;
                        const key = try ownedKey(a, in.key(&spelling), counts);
                        map.putAssumeCapacity(key, @intCast(in.word()));
                    }
                }
                base.made.parent = &frozen;
                modules.by_path = try in.names(a);
                modules.by_names = try in.names(a);
            },
            .scope => {
                const id: u32 = @intCast(in.word());
                const n = in.word();
                const binds = try a.alloc(?[]const u8, n);
                @memset(binds, null);
                const imports = try a.alloc(?u32, n);
                @memset(imports, null);
                const used = in.word();
                for (0..@intCast(used)) |_| {
                    const m = in.word();
                    imports[m] = @intCast(in.word());
                    binds[m] = in.blob();
                }
                try scopes.put(a, id, .{ .src = undefined, .is_test_file = false, .bad_imports = &.{}, .modules = &modules, .imports = imports, .binds = binds });
            },
            .lookup_scope => {
                const f = scopes.get(@intCast(in.word())) orelse return error.MissingScope;
                try out.word(f.lookup(in.blob()) orelse trace.none);
            },
            .lookup_symbol => try out.word(table.find(in.blob()) orelse trace.none),
            .lookup_made, .put_made => |op| {
                const made = if (in.word() == 0) &base.made else &local.made;
                var spelling: Made.CSpelling = undefined;
                const key = in.key(&spelling);
                if (op == .lookup_made) {
                    try out.word(made.get(key) orelse trace.none);
                } else {
                    try made.put(a, try ownedKey(a, key, counts), @intCast(in.word()));
                }
            },
            .begin_job => {
                local.made = .{ .parent = &base.made, .scratch = job.scratch };
                job.edits = .empty;
            },
            .publish => {
                job.prefix = in.word();
                const added = in.word();
                const edited = in.word();
                // Rows inserted outside this boundary occupy their IDs but
                // are never interpreted by the storage replay.
                try base.list.resize(backing, job.prefix);
                counts.sync_bytes += (job.prefix - local.list.items.len) * @sizeOf(Info);
                var workspace: jobs.Workspace = .{ .allocator = backing, .list = local.list };
                try workspace.sync(&base);
                local.list = workspace.list;
                try local.list.ensureUnusedCapacity(backing, added);
                for (0..added) |_| local.list.appendAssumeCapacity(in.row());
                for (0..edited) |_| {
                    const index: u32 = @intCast(in.word());
                    try job.edits.append(job.scratch, index);
                    local.typeAt(index).* = in.row();
                }
                try job.publish(&local, &table, .kernel);
                counts.row_bytes += (added + edited) * @sizeOf(Info);
                try out.word(base.list.items.len + frozen_count);
                for (job.prefix..base.list.items.len) |i| try out.row(base.typeAt(i));
                for (job.edits.items) |i| try out.row(base.typeAt(i));
            },
            .end_job => body.reset(1024 * 1024),
            .end_lane => {
                scopes = .empty;
                base.made = .empty;
                frozen = .empty;
                base.list.clearRetainingCapacity();
                local.list.clearRetainingCapacity();
                command.reset(0);
            },
            .end => {
                if (in.at != in.bytes.len) return error.TrailingEvents;
                return;
            },
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 2 or args.len > 3) return error.ExpectedTraceAndOptionalRepetitions;
    const reps = if (args.len == 3) try std.fmt.parseInt(usize, args[2], 10) else 1;
    if (reps == 0) return error.ExpectedPositiveRepetitions;
    const file = try std.Io.Dir.cwd().openFile(init.io, args[1], .{});
    defer file.close(init.io);
    const size = (try file.stat(init.io)).size;
    const bytes = try a.alignedAlloc(u8, .@"8", size);
    if (try file.readPositionalAll(init.io, bytes, 0) != size) return error.ShortRead;
    if (!std.mem.startsWith(u8, bytes, trace.magic)) return error.UnknownTrace;
    var out: trace.Tape = .{ .a = a };
    var counts: Counts = .{};
    for (0..reps) |_| {
        var input: Input = .{ .bytes = bytes };
        out.bytes.clearRetainingCapacity();
        try replay(&input, &out, std.heap.c_allocator, &counts);
        std.mem.doNotOptimizeAway(out.bytes.items);
    }
    try std.Io.File.stdout().writeStreamingAll(init.io, out.bytes.items);
    if (init.environ_map.contains("CHECKER_KERNEL_COUNTS")) {
        var buf: [256]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "key bytes {d}; row bytes {d}; sync bytes {d}\n", .{ counts.key_bytes, counts.row_bytes, counts.sync_bytes });
        try std.Io.File.stderr().writeStreamingAll(init.io, line);
    }
}

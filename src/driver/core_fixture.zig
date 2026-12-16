//! Replay planning, verified lowering and native emission from checked rows.
const std = @import("std");
const wire = @import("fixture_rows.zig");
const c = @import("../checked.zig");
const c_wire = @import("../c_header_wire.zig");
const c_table = @import("../c_header_table.zig");
const Target = @import("../target.zig").Target;
const Machine = @import("../native/machine.zig").Machine;
const core = @import("../core/build.zig");
const plan = @import("../core/plan.zig");
const g = @import("../core/graph.zig");
const values = @import("../core/values.zig");
const graphs = @import("../core/graph_receipt.zig");
const keys = @import("../checker/body_receipt.zig");
const Io = std.Io;
const A = std.mem.Allocator;
const std_pack = @import("../std_pack.zig");
const Warm = @import("warm_fixture.zig").Replay;

pub const Action = enum { build, run, tests };

pub const Options = struct {
    machine: Machine,
    action: Action,
    admission: union(enum) { program: plan.ProgramAdmission, tests: plan.TestAdmission, library: bool },
    route: enum { hosted, system, written },
    optimise: @import("../core/opt_policy.zig").Config,
    handoff: bool,
    system_link: bool,
    hosted_program: bool,
    checked_heap: bool,
    sanitizer: g.Sanitizer,
    trace: bool,
    release: bool,
    checks: bool,
};

const Image = struct {
    std_link: []const []const u8,
    snapshot: [16]u8,
    prefix_functions: u32,
    prefix_types: u32,
    main: ?u32,
    tables: []const c.Table,
    thunks: []const c.Thunk,
    fn_entries: []const c.FnEntry,
    hashing: ?c.Hashing,
    constants: []const c.ExportConst,
};
/// Checked-to-core inputs: ABI and route options, image roots, C tables, local and changed prefix layouts and functions.
pub const ksc = wire.Format("KSC\x03", struct {
    options: Options,
    image: Image,
    c_tables: []const u8,
    c_roots: []const u8,
    c_headers: c.CHeader,
    local_types: c.TypeDecl,
    prefix_types: CType,
    functions: Function,
    prefix_functions: PrefixFunction,
    tests: Test,
    files: File,
    packs: std_pack.Opened,
});
const CType = struct { slot: u32, row: c.TypeDecl };
const Function = struct { row: c.Function, key: ?keys.CoreKeys.Key };
const PrefixFunction = struct { slot: u32, function: Function };
const Test = struct { row: c.Test, key: ?keys.CoreKeys.Key };
const File = struct { name: []const u8, file: keys.File };

pub fn record(sink: *wire.Sink, module: c.Module, opts: Options) !void {
    const observed = keys.core_keys orelse return error.MissingKeys;
    if (observed.failed) return error.MissingKeys;
    var arena: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tables = try a.alloc(*const c_table.Table, module.c_headers.len);
    const blobs = try a.alloc([]const u8, tables.len);
    const headers = try a.dupe(c.CHeader, module.c_headers);
    for (headers, tables, blobs) |*h, *t, *blob| {
        t.* = h.table;
        blob.* = try c_wire.writeTable(a, c_wire.rootOf(h.path), h.table);
        h.path = h.shown;
    }
    var e: wire.Encoder = .init(a, .{ .files = &.{}, .c_tables = tables }, ksc.layout);
    try e.add(Options, &.{opts});
    try e.add(Image, &.{.{
        .std_link = sink.std_link,
        .snapshot = observed.snapshot,
        .prefix_functions = @intCast(module.firstLocal()),
        .prefix_types = @intCast(module.types.frozen.len),
        .main = module.main,
        .tables = module.tables,
        .thunks = module.thunks,
        .fn_entries = module.fn_entries,
        .hashing = module.hashing,
        .constants = module.constants,
    }});
    try e.add([]const u8, blobs);
    // Paths must be available before decoding records that refer into the C tables.
    const roots = try a.alloc([]const u8, headers.len);
    for (headers, roots) |h, *path| path.* = h.path;
    try e.add([]const u8, roots);
    try e.add(c.CHeader, headers);
    try e.add(c.TypeDecl, module.types.local);
    var edits: std.ArrayList(CType) = .empty;
    if (module.types.changed) |map| {
        var it = map.iterator();
        while (it.next()) |row| try edits.append(a, .{ .slot = row.key_ptr.*, .row = row.value_ptr.* });
        std.mem.sort(CType, edits.items, {}, struct {
            fn less(_: void, x: CType, y: CType) bool {
                return x.slot < y.slot;
            }
        }.less);
    }
    try e.add(CType, edits.items);
    const locals = try a.alloc(Function, module.localFunctions().len);
    for (module.localFunctions(), locals) |f, *row| row.* = functionRow(observed, f);
    try e.add(Function, locals);
    const changed = try a.alloc(PrefixFunction, module.functions.changed.count());
    for (module.functions.changed.keys(), module.libraryFunctions(), changed) |slot, f, *row|
        row.* = .{ .slot = slot, .function = functionRow(observed, f) };
    try e.add(PrefixFunction, changed);
    const tests = try a.alloc(Test, module.tests.len);
    for (module.tests, tests) |t, *row| row.* = .{ .row = t, .key = bodyKey(observed, t.identity) };
    try e.add(Test, tests);
    const files = try a.alloc(File, observed.files.count());
    var it = observed.files.iterator();
    for (files) |*row| {
        const entry = it.next().?;
        row.* = .{ .name = entry.key_ptr.*, .file = entry.value_ptr.* };
    }
    std.mem.sort(File, files, {}, struct {
        fn less(_: void, x: File, y: File) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.less);
    try e.add(File, files);
    // Last, so readers of the sections above need no change.
    try e.add(std_pack.Opened, &.{if (module.pack) |p| p.opened() else .none});
    const i = sink.core;
    sink.core += 1;
    try e.save(sink.*, try std.fmt.allocPrint(a, "core-{d}.ksc", .{i}));
}

fn bodyKey(k: *const keys.CoreKeys, id: ?[]const u8) ?keys.CoreKeys.Key {
    return if (id) |identity| k.bodies.get(identity.ptr) else null;
}

fn functionRow(k: *const keys.CoreKeys, f: c.Function) Function {
    return .{ .row = f, .key = bodyKey(k, f.identity) };
}

pub fn replay(a: A, io: Io, env: *const std.process.Environ.Map, path: []const u8, warm_paths: []const [:0]const u8, out: *Io.Writer) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(512 * 1024 * 1024));
    var d = try wire.Decoder.open(a, bytes, ksc.layout);
    const opts = try d.one(Options);
    const input = try d.one(Image);
    const blobs = try d.read([]const u8);
    const paths = try d.read([]const u8);
    if (paths.len != blobs.len) return error.BadFixture;
    const tables = try a.alloc(c_table.Table, blobs.len);
    const refs = try a.alloc(*const c_table.Table, blobs.len);
    for (tables, refs, blobs, paths) |*t, *ref, blob, p| {
        t.* = try c_wire.readFreshTable(a, c_wire.rootOf(p), blob, opts.machine.target);
        ref.* = t;
    }
    d.rows.bindings.c_tables = refs;
    const headers = try d.read(c.CHeader);
    const local_types = try d.read(c.TypeDecl);
    const type_edits = try d.read(CType);
    const funcs = try d.read(Function);
    const fn_edits = try d.read(PrefixFunction);
    const tests = try d.read(Test);
    const files = try d.read(File);
    const packs = try d.one(std_pack.Opened);
    try d.end();
    var module: c.Module = .{
        .main = input.main,
        .types = .init(local_types),
        .functions = .{},
        .tests = try a.alloc(c.Test, tests.len),
        .tables = input.tables,
        .thunks = input.thunks,
        .fn_entries = input.fn_entries,
        .hashing = input.hashing,
        .c_headers = headers,
        .constants = input.constants,
        .pack = try std_pack.Installed.reopen(a, io, packs),
    };
    if (input.prefix_types != 0 or input.prefix_functions != 0) {
        const prefix = try @import("std_units.zig").fixturePrefix(a, io, env, opts.machine.target, input.std_link);
        module.types.frozen = prefix.table.layouts;
        module.functions.frozen = prefix.stubs;
        if (module.types.frozen.len != input.prefix_types or module.functions.frozen.len != input.prefix_functions) return error.BadFixture;
        module.types.len += input.prefix_types;
    }
    for (type_edits) |edit| {
        if (edit.slot >= input.prefix_types) return error.BadFixture;
        (try module.types.edit(a, edit.slot)).* = edit.row;
    }
    if (keys.core_keys) |k| {
        k.snapshot = input.snapshot;
        for (files) |entry| try k.files.put(k.a, entry.name, entry.file);
        for (funcs) |f| try putKey(k, f.row.identity, f.key);
        for (fn_edits) |f| try putKey(k, f.function.row.identity, f.function.key);
        for (tests) |t| try putKey(k, t.row.identity, t.key);
    }
    try module.functions.local.ensureTotalCapacity(a, funcs.len);
    for (funcs) |f| module.functions.local.appendAssumeCapacity(f.row);
    for (fn_edits) |f| {
        if (f.slot >= input.prefix_functions) return error.BadFixture;
        try module.functions.changed.put(a, f.slot, f.function.row);
    }
    for (tests, module.tests) |t, *dst| dst.* = t.row;
    if (module.main) |i| if (i >= module.functionCount()) return error.BadFixture;
    const warm: Warm = if (warm_paths.len == 0) .{} else try Warm.open(a, io, env, warm_paths[0], warm_paths[1], warm_paths[2]);
    try compile(a, opts, module, warm, out);
}

fn putKey(k: *keys.CoreKeys, id: ?[]const u8, key: ?keys.CoreKeys.Key) !void {
    if (key) |value| try k.bodies.put(k.a, (id orelse return error.BadFixture).ptr, value);
}

fn compile(a: A, opts: Options, module: c.Module, warm: Warm, out: *Io.Writer) !void {
    var layouts: values.Layouts = try .init(a, module.typeDecls());
    layouts.error_traces = opts.trace;
    const outer = values.Layouts.active;
    values.Layouts.active = &layouts;
    defer values.Layouts.active = outer;
    const convention = @import("../core/abi.zig").ofTarget(opts.machine.target) orelse return error.BadFixture;
    const roots: []const u32 = if (module.main) |i| &.{i} else &.{};
    const inputs: plan.Inputs = .{ .summaries = if (warm.summaries.count() == 0) null else &warm.summaries };
    var p = switch (opts.admission) {
        .program => |admitted| try plan.scan(a, module, inputs, convention, roots, admitted, opts.system_link, opts.checked_heap, opts.sanitizer, opts.optimise),
        .tests => |admitted| try plan.scanTests(a, module, inputs, convention, admitted, opts.system_link, opts.checked_heap, opts.sanitizer, opts.optimise),
        .library => |admitted| try plan.scanLibrary(a, module, inputs, convention, admitted, opts.checked_heap, opts.sanitizer, opts.optimise),
    };
    p.hosted_program = opts.hosted_program;
    try p.planCHandoff(opts.handoff);
    p.trace = opts.trace;
    p.release = opts.release;
    p.checks = opts.checks;
    var lane: graphs.Lane = undefined;
    if (graphs.active) |d| {
        lane.start(d, a);
        try @import("plan_receipt.zig").header(&lane, &p, opts.machine.target, opts.action, @tagName(opts.route));
    }
    defer if (graphs.active != null) lane.stop();
    if (p.gaps.items.len != 0) return error.PlanningGap;
    var batch: ?@import("../core/fragment_cache.zig").TestBatch = null;
    const built = try core.fragments(a, &p, opts.machine, &batch, warm);
    switch (built) {
        .fragments => |frags| try out.print("fragments\t{d}\n", .{frags.len}),
        else => return error.EmissionGap,
    }
}

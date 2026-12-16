//! Compile embedded std and encode a pack for one native development image form.
const std = @import("std");
const checker = @import("../checker.zig");
const units = @import("std_units.zig");
const host = @import("../host/target.zig");
const V = @import("../core/values.zig");
const plan = @import("../core/plan.zig");
const pack = @import("../std_pack.zig");
const Form = pack.Form;
const Flags = pack.Flags;
const std_c_slots = @import("../std_c_slots.zig");
const fingerprints = @import("../checker/fingerprints.zig");
const artifact = @import("../std_artifact.zig");
const header = artifact.header;
const word = artifact.word;
const put = artifact.put;
const image = @import("../native/image.zig");
const wire = @import("../native/wire.zig");
const Io = std.Io;
const A = std.mem.Allocator;

pub fn write(a: A, io: Io, env: *const std.process.Environ.Map, err: *std.Io.Writer, args: []const [:0]const u8) !u8 {
    if (args.len != 2) return 2;
    const hosted = std.mem.eql(u8, args[0], "hosted");
    if (!hosted and !std.mem.eql(u8, args[0], "written")) return 2;
    const machine = (if (hosted) @import("../host/hosted.zig").native_target else @import("../native/machine.zig").Machine.written(host.target, host.writes(host.target))) orelse return error.UnsupportedTarget;
    var c: units.StdC = .{ .io = io, .env = env, .target = host.target };
    var all: units.StdUnits = .{ .c = &c };
    var diags: @import("../diag.zig").List = .{ .arena = a };
    var demand: @import("../checked.zig").StdRoots = .{};
    const module = try checker.check(a, try all.every(a, &diags), units.std_modules, &diags, .{ .purpose = .fast, .require_std = true, .emit = true, .export_facts = true, .std_roots = &demand }, "") orelse {
        for (diags.items.items) |d| try err.print("{s}:{d}: {s}\n", .{ d.file, d.line, d.message });
        return 1;
    };
    var layouts: V.Layouts = try .init(a, module.typeDecls());
    layouts.error_traces = true;
    const outer = V.Layouts.active;
    V.Layouts.active = &layouts;
    defer V.Layouts.active = outer;
    const planning = @import("planning.zig");
    const p = try plan.standard(a, module, planning.inputs(), @import("../core/abi.zig").ofTarget(host.target).?, &demand, hosted);
    if (p.gaps.items.len != 0) {
        for (p.gaps.items) |gap| try err.print("{s}: {s}\n", .{ gap.entry, gap.reason });
        return 1;
    }
    var batch: ?@import("../core/fragment_cache.zig").TestBatch = null;
    const fragments = switch (try @import("../core/build.zig").fragments(a, &p, machine, &batch, planning.replay())) {
        .fragments => |fs| fs,
        else => return error.StdEmissionFailed,
    };
    const bytes = try encode(a, &p, fragments);
    try artifact.install(io, args[1], bytes);
    return 0;
}

const Entry = struct { flags: Flags = .{}, modes: []const u8 = &.{}, body_patch: usize = undefined };

fn encode(a: A, p: *const plan.Plan, fragments: []const image.Fragment) ![]const u8 {
    var index: image.NameMap(usize) = .empty;
    const entries = try a.alloc(Entry, fragments.len);
    @memset(entries, .{});
    for (fragments, 0..) |f, i| {
        const name = f.symbols[0].linkage.global.name;
        try index.putNoClobber(a, name, i);
        for (f.symbols) |sym| std.debug.assert(sym.local_code == null);
    }
    for (p.entries.items) |job| {
        const e = &entries[index.get(job.name).?];
        const f = p.module.functionAt(job.function);
        if (f.c_call_mark == .thread_bound) e.flags.threaded = true;
        if (f.runtime == .os and std.mem.eql(u8, f.name, "sim_new")) e.flags.simulated = true;
        if (job.os) |op| if (@import("../core/os.zig").binding(op)) |binding| {
            e.flags.own_file = binding.written_test;
        };
        if (p.module.hashing) |h| e.flags.seed = job.function == h.seed or job.function == h.bytes;
        if (f.body.facts) |facts| {
            const modes = try a.alloc(u8, f.params + 1);
            modes[0] = @backingInt(facts.template.signature.result.mode);
            for (modes[1..], 0..) |*m, i| m.* = @backingInt(facts.binding(facts.formal(@intCast(i))).type.mode);
            e.modes = modes;
        }
    }
    // Cycles (including recursive value recipes) share all image requirements.
    var changed = true;
    while (changed) {
        changed = false;
        for (fragments, entries) |f, *e| {
            const before: u32 = @bitCast(e.flags);
            for (f.fixups) |fix| switch (f.symbols[fix.symbol].linkage) {
                .imported => |n| {
                    if (index.get(n)) |i| {
                        e.flags.merge(entries[i].flags);
                    } else if (std.mem.startsWith(u8, n.scope, @import("../native/symbols.zig").std_c_prefix)) {
                        const module = n.scope[@import("../native/symbols.zig").std_c_prefix.len..];
                        for (std_c_slots.modules, 0..) |m, i| if (std.mem.eql(u8, m, module)) {
                            e.flags.c |= @as(u28, 1) << @intCast(i);
                        };
                    }
                },
                else => {},
            };
            if (before != @as(u32, @bitCast(e.flags))) changed = true;
        }
    }
    var out: Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    const form: Form = if (p.hosted()) .hosted else .written;
    const slots = fragments.len * 2 + 1;
    const headers = try fingerprints.packHeaderHashes(p.module.c_headers);
    try artifact.writeHeader(w, form.stamp(), slots, &headers);
    try w.splatByteAll(0, slots * 4);
    // The checker probes declarations, not just the definitions the linker
    // will pull. Keep even colliding names out of the fragment pages.
    for (fragments, entries) |f, *e| {
        const n = f.symbols[0].linkage.global.name;
        var slot = n.hash % slots;
        while (word(out.written(), header + slot * 4) != 0) slot = (slot + 1) % slots;
        put(w.buffered(), header + slot * 4, w.end);
        try wire.putBytes(w, n.scope);
        try wire.putBytes(w, n.spelling);
        try w.writeInt(u32, @bitCast(e.flags), .little);
        try wire.putBytes(w, e.modes);
        e.body_patch = w.end;
        try w.writeInt(u32, 0, .little);
    }
    for (fragments, entries) |f, e| {
        put(w.buffered(), e.body_patch, w.end);
        try wire.writeFragment(w, f);
    }
    try artifact.finish(w);
    return out.written();
}

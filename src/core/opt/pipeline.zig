//! The optimiser's driver: runs the passes over each body between
//! verification and selection, alternating two arenas, and verifies the
//! output. A pass that decides no edit hands its input and index on.
const std = @import("std");
const G = @import("../graph.zig");
const Receipts = @import("../graph_receipt.zig");
const Ix = @import("../index.zig");
const Policy = @import("../opt_policy.zig");
const Pass = Policy.Pass;
const Simplify = @import("simplify.zig");
const Promote = @import("promote.zig");
const Inline = @import("inline.zig");
const Specialise = @import("specialise.zig");
const Variant = @import("variant.zig");
const Select = @import("select.zig");
const Switches = @import("switches.zig");
const CallAccess = @import("access.zig");
const ForwardSnapshots = @import("forward_snapshots.zig");
const SnapshotPaths = @import("snapshot_paths.zig");
const CombineLoads = @import("combine_loads.zig");
const Memory = @import("memory.zig");
const LookupTable = @import("lookup_table.zig");

const Hoist = @import("hoist_invariants.zig");

/// Debug and `-Dverify-lowered` builds verify after every pass that edited.
pub const verify_each = @import("builtin").mode == .debug or @import("build_options").verify_lowered;

pub const Work = struct {
    const Scratch = @import("../../scratch_arena.zig");
    // Keep a small warm buffer, not the high-water mark of an earlier pass.
    // Both arenas can sit on the build stack while a callee is compiled.
    const retain = 128 * 1024;
    arenas: [2]Scratch = @splat(.{}),
    graphs: [2]G.Graph = undefined,

    pub fn reset(w: *Work) void {
        for (&w.arenas) |*arena| arena.reset(retain);
    }

    pub fn deinit(w: *Work) void {
        for (&w.arenas) |*arena| arena.deinit();
    }
};

pub const Driver = struct {
    config: Policy.Config,
    totals: std.EnumArray(Pass, Total) = .initFill(.{}),

    const Total = struct { bodies: u32 = 0, edited: u32 = 0, ns: u64 = 0, simplify: Simplify.Counts = .{}, promote: Promote.Counts = .{}, graft: Inline.Counts = .{}, spec: Specialise.Counts = .{}, selects: u32 = 0, switches: u32 = 0, forwarded: u32 = 0, paths: SnapshotPaths.Counts = .{}, hoisted: Hoist.Counts = .{}, combined: CombineLoads.Counts = .{}, memory: Memory.Counts = .{}, tables: u32 = 0 };

    /// The index of the optimised body, including its graph, valid until
    /// `work` is reused. Suspended callers and their callees use separate work.
    pub fn run(d: *Driver, work: *Work, ix: Ix.Index, checker: anytype, resolver: anytype) !Ix.Index {
        const dev = @TypeOf(resolver) == *const Inline.Operators;
        const interprocedural = @TypeOf(resolver) != void and !dev;
        const g = ix.g;
        std.debug.assert(g.access_lines.items.len == 0); // lowering records none for a body a pass may edit
        // Leave near-limit frames to the backend unchanged. Promotion can
        // erase oversized slots before inline admission sees them, changing
        // which body reports the limit. Keep headroom for spills, outgoing
        // arguments and spliced storage too.
        var slot_bytes: u64 = 0;
        for (g.slots.items) |s| {
            slot_bytes += Variant.slotCost(s);
            if (slot_bytes >= std.math.maxInt(i32) - 16 * 1024 * 1024) {
                if (Receipts.lane) |l| l.event("optimizer-declined", .{ checker.name, slot_bytes });
                if (comptime @hasDecl(@TypeOf(checker), "skips")) checker.skips(d.config, g);
                return ix;
            }
        }
        work.reset();
        var current = g;
        var index: ?Ix.Index = ix;
        var next: u1 = 0;
        var unverified: ?Pass = null;
        var promoted = false;
        var spliced = false;
        var forwarded = false;
        // The body has snapshot copies before splicing, which splicing and
        // path leaves ask, with forwarding on or not.
        var snapshots = false;
        for (std.enums.values(Pass)) |pass| {
            if (pass == .@"forward-snapshots") snapshots = interprocedural and CallAccess.hasSnapshot(current);
            if (!d.config.passes.contains(pass)) continue;
            const skip = switch (pass) {
                .specialise => !interprocedural,
                .@"inline" => @TypeOf(resolver) == void,
                .@"promote-after-inline" => !spliced and !forwarded,
                .@"simplify-after-promote" => !promoted and !spliced and !forwarded,
                .memory => !Memory.hasCandidate(current, d.config.memory_all),
                .switches => !Switches.hasCandidate(current),
                .select => index == null and !Select.hasCandidate(current, d.config.select_reductions),
                // Copies a splice brings in were placed in their own body.
                .@"forward-snapshots", .@"path-leaves" => !snapshots,
                .@"combine-loads" => !CombineLoads.hasCandidate(current),
                .@"hoist-invariants" => !Hoist.hasCandidate(current),
                // Whether the body returns through a hidden home comes from the image.
                .@"lookup-table" => !interprocedural or !LookupTable.hasCandidate(current),
                else => false,
            };
            if (skip) {
                if (comptime @hasDecl(@TypeOf(checker), "observe")) checker.observe(@tagName(pass), "skipped", current);
                continue;
            }
            const recording_inline = if (pass == .@"inline") Receipts.lane else null;
            const caller = if (recording_inline) |l| l.caller else null;
            if (recording_inline) |l| l.caller = checker.name;
            defer if (recording_inline) |l| {
                l.caller = caller;
            };
            const total = d.totals.getPtr(pass);
            const start = if (d.config.report) now() else 0;
            const nested_start = if (interprocedural) resolver.nested_ns else 0;
            const a = work.arenas[next].allocator();
            if (index == null) {
                var fault: Ix.Fault = .{};
                index = try Ix.build(a, current, &fault);
            }
            const out = switch (pass) {
                .simplify => try Simplify.runNamed(a, current, &index.?, d.config.simplify, &total.simplify, checker.name, false),
                .@"simplify-after-promote" => try Simplify.runNamed(a, current, &index.?, d.config.simplify, &total.simplify, checker.name, dev),
                .promote, .@"promote-after-inline" => try Promote.run(a, current, &index.?, interprocedural, &total.promote),
                .specialise => if (interprocedural) try Specialise.run(a, &index.?, resolver, &total.spec) else unreachable,
                .@"inline" => if (dev) try Inline.operators(a, g.a, &index.?, resolver, &total.graft) else if (interprocedural) try Inline.run(a, g.a, current, &index.?, resolver, .{ .recursive = d.config.recursive_large and snapshots, .once = d.config.called_once }, &total.graft) else unreachable,
                .switches => try Switches.run(a, &index.?, &total.switches),
                .select => try Select.run(a, &index.?, d.config.select_reductions, d.config.select_branch_bools, &total.selects),
                .@"forward-snapshots" => if (interprocedural) try ForwardSnapshots.run(a, &index.?, resolver, &total.forwarded) else unreachable,
                .@"path-leaves" => if (interprocedural) try SnapshotPaths.run(a, &index.?, resolver, d.config.lane_loads, &total.paths) else unreachable,
                .@"hoist-invariants" => try Hoist.run(a, &index.?, &total.hoisted),
                .@"combine-loads" => try CombineLoads.run(a, &index.?, &total.combined),
                .memory => if (interprocedural) try Memory.run(a, &index.?, resolver, d.config.memory_all, &total.memory) else try Memory.run(a, &index.?, {}, d.config.memory_all, &total.memory),
                .@"lookup-table" => if (interprocedural) try LookupTable.run(a, &index.?, resolver.ownResultHome(), &total.tables) else unreachable,
            };
            if (pass == .promote) promoted = out != null;
            if (pass == .@"inline") spliced = out != null;
            if (pass == .memory) forwarded = out != null;
            total.bodies += 1;
            if (out) |graph| {
                total.edited += 1;
                work.graphs[next] = graph;
                current = &work.graphs[next];
                if (verify_each) {
                    index = try checker.verify(current, @tagName(pass));
                    unverified = null;
                } else {
                    unverified = pass;
                    index = null;
                }
                next +%= 1;
                work.arenas[next].reset(Work.retain);
            }
            if (d.config.report) {
                const nested = if (interprocedural) resolver.nested_ns - nested_start else 0;
                total.ns += now() - start - nested;
            }
            if (comptime @hasDecl(@TypeOf(checker), "observe")) checker.observe(@tagName(pass), if (out != null) "edited" else "unchanged", current);
        }
        if (unverified) |pass| return checker.verify(current, @tagName(pass));
        return index.?;
    }

    /// Each pass's bodies, time and counts, for the internal report.
    pub fn write(d: *const Driver, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var it = d.config.passes.iterator();
        while (it.next()) |pass| {
            const t = d.totals.get(pass);
            try w.print("opt {s}: {d} bodies, {d} edited, {d}.{d:0>3} ms", .{ @tagName(pass), t.bodies, t.edited, t.ns / std.time.ns_per_ms, t.ns / std.time.ns_per_us % 1000 });
            switch (pass) {
                .simplify, .@"simplify-after-promote" => inline for (@typeInfo(Simplify.Counts).@"struct".field_names) |f| {
                    try w.print(", {s} {d}", .{ f, @field(t.simplify, f) });
                },
                .promote, .@"promote-after-inline" => inline for (@typeInfo(Promote.Counts).@"struct".field_names) |f| {
                    try w.print(", {s} {d}", .{ f, @field(t.promote, f) });
                },
                .specialise => try w.print(", redirected {d}", .{t.spec.redirected}),
                .switches => try w.print(", formed {d}", .{t.switches}),
                .select => try w.print(", formed {d}", .{t.selects}),
                .@"forward-snapshots" => try w.print(", forwarded {d}", .{t.forwarded}),
                .@"path-leaves" => try w.print(", copies {d}, moved {d}, lanes {d}", .{ t.paths.copies, t.paths.moved, t.paths.lanes }),
                .@"hoist-invariants" => inline for (@typeInfo(Hoist.Counts).@"struct".field_names) |f| {
                    try w.print(", {s} {d}", .{ f, @field(t.hoisted, f) });
                },
                .@"combine-loads" => try w.print(", words {d}, compares {d}", .{ t.combined.words, t.combined.compares }),
                .@"lookup-table" => try w.print(", tables {d}", .{t.tables}),
                .memory => inline for (@typeInfo(Memory.Counts).@"struct".field_names) |f| {
                    try w.print(", {s} {d}", .{ f, @field(t.memory, f) });
                },
                .@"inline" => inline for (@typeInfo(Inline.Counts).@"struct".field_names) |f| {
                    try w.print(", {s} {d}", .{ f, @field(t.graft, f) });
                },
            }
            try w.writeByte('\n');
        }
    }
};

pub const now = @import("../../host/clock.zig").monotonicNs;

test {
    _ = Promote;
    _ = Memory;
    _ = @import("unroll.zig");
    _ = @import("inline_test.zig");
    _ = @import("memory_test.zig");
}

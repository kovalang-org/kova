//! The optimiser's driver: runs the passes over each body between
//! verification and selection, alternating two arenas, and verifies the
//! output. A pass that decides no edit hands its input and index on.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Simplify = @import("simplify.zig");
const Promote = @import("promote.zig");
const Inline = @import("inline.zig");
const Specialise = @import("specialise.zig");
const Variant = @import("variant.zig");
const Select = @import("select.zig");
const PlaceRecord = @import("place_record.zig");
const ForwardSnapshots = @import("forward_snapshots.zig");
const SnapshotPaths = @import("snapshot_paths.zig");
const OptionalMiss = @import("optional_miss.zig");

const Hoist = @import("hoist_invariants.zig");

// Optional-miss checks for payload reads after hoist-invariants has moved them.
pub const Pass = enum { simplify, promote, specialise, @"forward-snapshots", @"inline", @"path-leaves", @"promote-after-inline", @"simplify-after-promote", select, @"place-record", @"hoist-invariants", @"optional-miss" };
/// Debug and `-Dverify-lowered` builds verify after every pass that edited.
const verify_each = @import("builtin").mode == .debug or @import("build_options").verify_lowered;

/// Which passes run, from the tier and `KOVA_INTERNAL_OPT`.
pub const Config = struct {
    passes: std.EnumSet(Pass) = .empty,
    dev_operators: bool = false,
    simplify: Simplify.Parts = .{},
    select_reductions: bool = false,
    defer_copy: bool = false,
    argument_leaves: bool = false,
    /// Path leaves load only the lanes read below a moved copy.
    lane_loads: bool = false,
    /// A directly self-recursive body splices large callees at any call.
    recursive_large: bool = false,
    owner_result_home: bool = false,
    optional_result_home: bool = false,
    tagged_return_home: bool = false,
    /// The image holds a body whose whole variant is kept and emits it only
    /// if an emitted fragment still names it.
    drop_spliced: bool = false,
    /// `KOVA_INTERNAL_OPT_REPORT`: each pass's time and counts on stderr.
    report: bool = false,

    pub fn on(c: Config) bool {
        return c.passes.count() != 0;
    }

    /// The release default; `beyond` adds the beyond-baseline switches
    /// (src/design/optimiser.md, "Beyond the baseline").
    pub fn release(beyond: bool) Config {
        var c: Config = .{ .passes = .full, .simplify = .{ .@"open-frame-leaves" = beyond, .@"known-joins" = beyond }, .select_reductions = beyond, .defer_copy = true, .argument_leaves = true, .lane_loads = beyond, .recursive_large = beyond, .owner_result_home = beyond, .optional_result_home = beyond, .tagged_return_home = true, .drop_spliced = beyond };
        if (!beyond) {
            c.passes.remove(.@"forward-snapshots");
            c.passes.remove(.@"path-leaves");
            c.passes.remove(.@"hoist-invariants");
            c.passes.remove(.@"optional-miss");
        }
        return c;
    }

    /// `KOVA_INTERNAL_OPT`: `off`, `baseline` (the release default without
    /// the beyond-baseline switches), or names separated by commas: a pass,
    /// a rule or switch, or `simplify.<part>` to run simplify with only the
    /// parts named.
    pub fn parse(c: *Config, text: []const u8) error{UnknownPass}!void {
        if (std.mem.eql(u8, text, "baseline")) {
            c.* = .release(false);
            return;
        }
        c.passes = .empty;
        c.dev_operators = false;
        c.select_reductions = false;
        c.defer_copy = false;
        c.argument_leaves = false;
        c.lane_loads = false;
        c.recursive_large = false;
        c.owner_result_home = false;
        c.optional_result_home = false;
        c.tagged_return_home = false;
        c.drop_spliced = false;
        c.simplify = .{};
        if (std.mem.eql(u8, text, "off")) return;
        var parts: ?Simplify.Parts = null;
        var it = std.mem.tokenizeScalar(u8, text, ',');
        while (it.next()) |word| {
            if (std.mem.eql(u8, word, "place-record.defer-copy")) {
                c.passes.insert(.@"place-record");
                c.defer_copy = true;
            } else if (std.mem.eql(u8, word, "select.reductions")) {
                c.passes.insert(.select);
                c.select_reductions = true;
            } else if (std.mem.eql(u8, word, "promote.argument-leaves")) {
                c.passes.insert(.promote);
                c.argument_leaves = true;
            } else if (std.mem.eql(u8, word, "forward-snapshots.path-leaves")) {
                c.passes.insert(.@"forward-snapshots");
                c.passes.insert(.@"path-leaves");
            } else if (std.mem.eql(u8, word, "forward-snapshots.lane-loads")) {
                c.passes.insert(.@"forward-snapshots");
                c.passes.insert(.@"path-leaves");
                c.lane_loads = true;
            } else if (std.mem.eql(u8, word, "inline.recursive")) {
                // It admits calls that pass a snapshot, which that lowering marks.
                c.passes.insert(.@"forward-snapshots");
                c.passes.insert(.@"inline");
                c.recursive_large = true;
            } else if (std.mem.eql(u8, word, "inline.drop-spliced")) {
                c.passes.insert(.@"inline");
                c.drop_spliced = true;
            } else if (std.mem.eql(u8, word, "owner-result-home")) {
                c.owner_result_home = true;
            } else if (std.mem.eql(u8, word, "optional-result-home")) {
                c.optional_result_home = true;
            } else if (std.mem.eql(u8, word, "tagged-return-home")) {
                c.tagged_return_home = true;
            } else if (std.meta.stringToEnum(Pass, word)) |pass| {
                c.passes.insert(pass);
            } else if (std.mem.startsWith(u8, word, "simplify.")) {
                if (parts == null) parts = std.mem.zeroes(Simplify.Parts);
                inline for (@typeInfo(Simplify.Parts).@"struct".field_names) |f| {
                    if (std.mem.eql(u8, word["simplify.".len..], f)) {
                        @field(parts.?, f) = true;
                        break;
                    }
                } else return error.UnknownPass;
                c.passes.insert(.simplify);
            } else return error.UnknownPass;
        }
        if (parts) |p| c.simplify = p;
        if (c.simplify.@"open-frame-leaves") c.simplify.reuse = true;
        if (c.passes.contains(.@"inline") and c.passes.contains(.promote)) c.passes.insert(.@"promote-after-inline");
        if (c.passes.contains(.simplify) and (c.passes.contains(.promote) or c.passes.contains(.@"inline"))) c.passes.insert(.@"simplify-after-promote");
    }
};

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
    config: Config,
    totals: std.EnumArray(Pass, Total) = .initFill(.{}),

    const Total = struct { bodies: u32 = 0, edited: u32 = 0, ns: u64 = 0, simplify: Simplify.Counts = .{}, promote: Promote.Counts = .{}, graft: Inline.Counts = .{}, spec: Specialise.Counts = .{}, selects: u32 = 0, forwarded: u32 = 0, paths: SnapshotPaths.Counts = .{}, placed: u32 = 0, hoisted: Hoist.Counts = .{}, narrowed: u32 = 0 };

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
            if (slot_bytes >= std.math.maxInt(i32) - 16 * 1024 * 1024) return ix;
        }
        work.reset();
        var current = g;
        var index: ?Ix.Index = ix;
        var next: u1 = 0;
        var unverified: ?Pass = null;
        var promoted = false;
        var spliced = false;
        // The body has snapshot copies before splicing.
        var snapshots = false;
        for (std.enums.values(Pass)) |pass| {
            if (!d.config.passes.contains(pass)) continue;
            switch (pass) {
                .specialise => if (!interprocedural) continue,
                .@"inline" => if (@TypeOf(resolver) == void) continue,
                .@"promote-after-inline", .@"optional-miss" => if (!spliced) continue,
                .@"simplify-after-promote" => if (!promoted and !spliced) continue,
                .select => if (index == null and !Select.hasCandidate(current, d.config.select_reductions)) continue,
                .@"forward-snapshots" => {
                    snapshots = interprocedural and ForwardSnapshots.hasCandidate(current);
                    if (!snapshots) continue;
                },
                // Copies a splice brings in were placed in their own body.
                .@"path-leaves" => if (!snapshots) continue,
                .@"place-record" => if (!PlaceRecord.hasCandidate(current)) continue,
                .@"hoist-invariants" => if (!Hoist.hasCandidate(current)) continue,
                else => {},
            }
            const total = d.totals.getPtr(pass);
            const start = if (d.config.report) now() else 0;
            const nested_start = if (interprocedural) resolver.nested_ns else 0;
            const a = work.arenas[next].allocator();
            if (index == null) {
                var fault: Ix.Fault = .{};
                index = try Ix.build(a, current, &fault);
            }
            const out = switch (pass) {
                .simplify, .@"simplify-after-promote" => try Simplify.runNamed(a, current, &index.?, d.config.simplify, &total.simplify, checker.name),
                .promote, .@"promote-after-inline" => try Promote.run(a, current, &index.?, &total.promote),
                .specialise => if (interprocedural) try Specialise.run(a, &index.?, resolver, &total.spec) else unreachable,
                .@"inline" => if (dev) try Inline.operators(a, g.a, &index.?, resolver, &total.graft) else if (interprocedural) try Inline.run(a, g.a, current, &index.?, resolver, d.config.recursive_large and snapshots, &total.graft) else unreachable,
                .select => try Select.run(a, &index.?, d.config.select_reductions, &total.selects),
                .@"forward-snapshots" => if (interprocedural) try ForwardSnapshots.run(a, &index.?, resolver, &total.forwarded) else unreachable,
                .@"path-leaves" => if (interprocedural) try SnapshotPaths.run(a, &index.?, resolver, d.config.lane_loads, &total.paths) else unreachable,
                .@"place-record" => try PlaceRecord.run(a, &index.?, d.config.defer_copy, &total.placed),
                .@"hoist-invariants" => try Hoist.run(a, &index.?, &total.hoisted),
                .@"optional-miss" => try OptionalMiss.run(a, &index.?, &total.narrowed),
            };
            if (pass == .promote) promoted = out != null;
            if (pass == .@"inline") spliced = out != null;
            total.bodies += 1;
            if (out) |graph| {
                total.edited += 1;
                // Placement retains IDs and the input arena's operand lists.
                // All other edits own their output in the next arena.
                const shares_input = pass == .@"place-record";
                const dest = if (shares_input) next ^ 1 else next;
                work.graphs[dest] = graph;
                current = &work.graphs[dest];
                if (verify_each) {
                    index = try checker.verify(current, @tagName(pass));
                    unverified = null;
                } else {
                    unverified = pass;
                    index = null;
                }
                if (!shares_input) next +%= 1;
                work.arenas[next].reset(Work.retain);
            }
            if (d.config.report) {
                const nested = if (interprocedural) resolver.nested_ns - nested_start else 0;
                total.ns += now() - start - nested;
            }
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
                .select => try w.print(", formed {d}", .{t.selects}),
                .@"forward-snapshots" => try w.print(", forwarded {d}", .{t.forwarded}),
                .@"path-leaves" => try w.print(", copies {d}, moved {d}, lanes {d}", .{ t.paths.copies, t.paths.moved, t.paths.lanes }),
                .@"place-record" => try w.print(", placed {d}", .{t.placed}),
                .@"hoist-invariants" => inline for (@typeInfo(Hoist.Counts).@"struct".field_names) |f| {
                    try w.print(", {s} {d}", .{ f, @field(t.hoisted, f) });
                },
                .@"optional-miss" => try w.print(", narrowed {d}", .{t.narrowed}),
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
    _ = @import("specialise_test.zig");
    _ = @import("inline_test.zig");
}

test "KOVA_INTERNAL_OPT turns passes off or names them and simplify's parts" {
    var c: Config = .{ .passes = .full };
    try c.parse("off");
    try std.testing.expect(!c.on());
    try c.parse("simplify");
    try std.testing.expect(c.on() and c.simplify.thread);
    try c.parse("simplify.fold,simplify.dead");
    try std.testing.expect(c.simplify.fold and c.simplify.dead and !c.simplify.thread);
    try std.testing.expectError(error.UnknownPass, c.parse("simplify.nothing"));
    try c.parse("simplify,promote,specialise,inline,select,forward-snapshots,path-leaves,place-record,hoist-invariants,optional-miss");
    try std.testing.expectEqual(std.EnumSet(Pass).full, c.passes);
    try std.testing.expect(!c.defer_copy and !c.argument_leaves and !c.owner_result_home);
    try c.parse("select.reductions");
    try std.testing.expect(c.select_reductions and c.passes.contains(.select));
    try c.parse("baseline");
    try std.testing.expect(!c.select_reductions and Config.release(true).select_reductions);
    try std.testing.expectEqualDeep(Config.release(false), c);
    try std.testing.expect(c.defer_copy and c.argument_leaves and !c.owner_result_home);
    try std.testing.expect(Config.release(true).owner_result_home);
    try std.testing.expect(Config.release(true).optional_result_home and !c.optional_result_home);
    try std.testing.expect(Config.release(true).passes.contains(.@"hoist-invariants") and !c.passes.contains(.@"hoist-invariants"));
    try std.testing.expect(Config.release(true).passes.contains(.@"path-leaves") and !c.passes.contains(.@"path-leaves"));
    try std.testing.expect(Config.release(true).lane_loads and Config.release(true).recursive_large and !c.recursive_large);
    try c.parse("forward-snapshots.path-leaves");
    try std.testing.expect(c.passes.contains(.@"path-leaves") and c.passes.contains(.@"forward-snapshots") and !c.lane_loads);
    try c.parse("forward-snapshots.lane-loads");
    try std.testing.expect(c.lane_loads and c.passes.contains(.@"path-leaves"));
    try c.parse("inline.recursive");
    try std.testing.expect(c.recursive_large and c.passes.contains(.@"inline") and !c.drop_spliced);
    try std.testing.expect(Config.release(true).drop_spliced and !Config.release(false).drop_spliced);
    try c.parse("inline.drop-spliced");
    try std.testing.expect(c.drop_spliced and c.passes.contains(.@"inline"));
    try c.parse("forward-snapshots");
    try std.testing.expect(!c.passes.contains(.@"path-leaves"));
    try c.parse("optional-result-home");
    try std.testing.expect(c.optional_result_home and !c.owner_result_home);
    try std.testing.expect(Config.release(true).simplify.@"open-frame-leaves");
    try std.testing.expect(!c.simplify.@"open-frame-leaves");
    try c.parse("simplify.open-frame-leaves");
    try std.testing.expect(c.simplify.reuse and c.simplify.@"open-frame-leaves" and !c.simplify.fold);
    try c.parse("simplify");
    try std.testing.expect(!c.simplify.@"open-frame-leaves");
}

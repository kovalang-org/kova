//! The optimiser's driver: runs the passes over each body between
//! verification and selection, alternating two arenas, and verifies the
//! output. A pass that decides no edit hands its input and index on.
const std = @import("std");
const G = @import("../graph.zig");
const Ix = @import("../index.zig");
const Image = @import("../../native/image.zig");
const ElfNames = @import("../../native/elf_names.zig");
const Simplify = @import("simplify.zig");
const Promote = @import("promote.zig");
const Inline = @import("inline.zig");
const Specialise = @import("specialise.zig");
const Variant = @import("variant.zig");
const Select = @import("select.zig");
const Switches = @import("switches.zig");
const MoveHomes = @import("move_homes.zig");
const CallAccess = @import("access.zig");
const ForwardSnapshots = @import("forward_snapshots.zig");
const SnapshotPaths = @import("snapshot_paths.zig");
const CombineLoads = @import("combine_loads.zig");
const Memory = @import("memory.zig");
const LookupTable = @import("lookup_table.zig");

const Hoist = @import("hoist_invariants.zig");

// Dead writes see the payload reads hoist-invariants moved.
pub const Pass = enum { simplify, promote, specialise, @"forward-snapshots", @"inline", @"path-leaves", memory, @"promote-after-inline", @"simplify-after-promote", switches, select, @"combine-loads", @"move-homes", @"hoist-invariants", @"dead-writes", @"lookup-table" };
/// Debug and `-Dverify-lowered` builds verify after every pass that edited.
pub const verify_each = @import("builtin").mode == .debug or @import("build_options").verify_lowered;

/// Which passes run, from the tier and `KOVA_INTERNAL_OPT`.
pub const Config = struct {
    passes: std.EnumSet(Pass) = .empty,
    dev_operators: bool = false,
    literal_switches: bool = false,
    simplify: Simplify.Parts = .{},
    select_reductions: bool = false,
    select_branch_bools: bool = false,
    argument_leaves: bool = false,
    /// Path leaves load only the lanes read below a moved copy.
    lane_loads: bool = false,
    /// A directly self-recursive body splices large callees at any call.
    recursive_large: bool = false,
    /// A body past the large size called from one site splices there.
    called_once: bool = false,
    owner_result_home: bool = false,
    optional_result_home: bool = false,
    narrow_result_place: bool = false,
    tagged_return_home: bool = false,
    /// A wide record that owns nothing is built where it is kept: a
    /// return's result home, a field of an enclosing literal, a yield's item.
    record_result_home: bool = false,
    /// The image holds a body whose whole variant is kept and emits it only
    /// if an emitted fragment still names it.
    drop_spliced: bool = false,
    /// The memory pass runs on every body with a load and forwards whole
    /// values too, as simplify's reuse does along chains.
    memory_all: bool = false,
    /// Small homes of private entries travel as lanes (`transport.zig`); the
    /// image's convention, so unsanitized release images only.
    transport: bool = false,
    loop_text: bool = false,
    /// A small counted loop that checks runs four iterations a test of its
    /// trip count, as its body is emitted (`unroll.zig`).
    unroll: bool = false,
    /// `KOVA_INTERNAL_OPT_REPORT`: each pass's time and counts on stderr.
    report: bool = false,
    /// `KOVA_INTERNAL_OUT_OF_LINE`: link names, separated by commas, of
    /// functions no call splices, for the native probes that read one
    /// function's code.
    out_of_line: ?[]const u8 = null,

    pub fn on(c: Config) bool {
        return c.passes.count() != 0;
    }

    /// Whether `out_of_line` names `name` as its symbol spells it
    /// (`app::Row.shift`).
    pub fn outOfLine(c: Config, name: Image.Name) bool {
        const list = c.out_of_line orelse return false;
        var buf: [512]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        ElfNames.write(&w, name) catch return false;
        var it = std.mem.tokenizeScalar(u8, list, ',');
        while (it.next()) |word| {
            if (std.mem.eql(u8, word, w.buffered())) return true;
        }
        return false;
    }

    /// The development default, with operators spliced where the image traces
    /// frames on the plain runtime.
    pub fn development(operators: bool) Config {
        return .{ .dev_operators = operators, .literal_switches = true };
    }

    /// What an image compiles with, from `base` (`release`, `development` or
    /// `KOVA_INTERNAL_OPT`'s): without the passes and homes a development or
    /// sanitized image can't take. The std pack's configuration is a plain
    /// development image's (`plan.pack_optimise`).
    pub fn image(base: Config, in_release: bool, sanitized: bool) Config {
        var c = base;
        if (!in_release) {
            c.passes.remove(.specialise);
            c.passes.remove(.@"forward-snapshots");
            c.passes.remove(.@"path-leaves");
            c.passes.remove(.@"hoist-invariants");
            c.unroll = false;
        }
        if (sanitized) {
            c.passes = .empty;
            c.unroll = false;
        }
        if (!in_release or sanitized) {
            c.owner_result_home = false;
            c.optional_result_home = false;
            c.narrow_result_place = false;
            c.record_result_home = false;
            c.argument_leaves = false;
            c.transport = false;
            c.loop_text = false;
        }
        return c;
    }

    /// The release default: every pass, rule and switch.
    pub const release: Config = .{ .passes = .full, .simplify = .{ .@"known-joins" = true, .@"branch-bools" = true }, .literal_switches = true, .select_reductions = true, .select_branch_bools = true, .argument_leaves = true, .lane_loads = true, .recursive_large = true, .called_once = true, .owner_result_home = true, .optional_result_home = true, .narrow_result_place = true, .tagged_return_home = true, .record_result_home = true, .drop_spliced = true, .transport = true, .loop_text = true, .unroll = true };

    /// `KOVA_INTERNAL_OPT`: `off`, or names separated by commas: a pass, a
    /// rule or switch, or `simplify.<part>` to run simplify with only the
    /// parts named.
    pub fn parse(c: *Config, text: []const u8) error{UnknownPass}!void {
        c.passes = .empty;
        c.dev_operators = false;
        c.literal_switches = false;
        c.select_reductions = false;
        c.select_branch_bools = false;
        c.argument_leaves = false;
        c.lane_loads = false;
        c.recursive_large = false;
        c.called_once = false;
        c.owner_result_home = false;
        c.optional_result_home = false;
        c.narrow_result_place = false;
        c.tagged_return_home = false;
        c.record_result_home = false;
        c.drop_spliced = false;
        c.memory_all = false;
        c.transport = false;
        c.loop_text = false;
        c.unroll = false;
        c.simplify = .{};
        if (std.mem.eql(u8, text, "off")) return;
        var parts: ?Simplify.Parts = null;
        var it = std.mem.tokenizeScalar(u8, text, ',');
        while (it.next()) |word| {
            if (std.mem.eql(u8, word, "select.reductions")) {
                c.passes.insert(.select);
                c.select_reductions = true;
            } else if (std.mem.eql(u8, word, "select.branch-bools")) {
                c.passes.insert(.select);
                c.select_branch_bools = true;
            } else if (std.mem.eql(u8, word, "promote.argument-leaves")) {
                c.passes.insert(.promote);
                c.argument_leaves = true;
            } else if (std.mem.eql(u8, word, "forward-snapshots.path-leaves")) {
                c.passes.insert(.@"path-leaves");
            } else if (std.mem.eql(u8, word, "forward-snapshots.lane-loads")) {
                c.passes.insert(.@"path-leaves");
                c.lane_loads = true;
            } else if (std.mem.eql(u8, word, "inline.recursive")) {
                c.passes.insert(.@"inline");
                c.recursive_large = true;
            } else if (std.mem.eql(u8, word, "inline.called-once")) {
                c.passes.insert(.@"inline");
                c.called_once = true;
            } else if (std.mem.eql(u8, word, "inline.drop-spliced")) {
                c.passes.insert(.@"inline");
                c.drop_spliced = true;
            } else if (std.mem.eql(u8, word, "owner-result-home")) {
                c.owner_result_home = true;
            } else if (std.mem.eql(u8, word, "optional-result-home")) {
                c.optional_result_home = true;
            } else if (std.mem.eql(u8, word, "narrow-result-place")) {
                c.narrow_result_place = true;
            } else if (std.mem.eql(u8, word, "tagged-return-home")) {
                c.tagged_return_home = true;
            } else if (std.mem.eql(u8, word, "record-result-home")) {
                c.record_result_home = true;
            } else if (std.mem.eql(u8, word, "memory.all")) {
                c.passes.insert(.memory);
                c.memory_all = true;
            } else if (std.mem.eql(u8, word, "transport")) {
                c.transport = true;
            } else if (std.mem.eql(u8, word, "loop-text")) {
                c.loop_text = true;
            } else if (std.mem.eql(u8, word, "unroll")) {
                c.unroll = true;
            } else if (std.mem.eql(u8, word, "literal-switches")) {
                c.literal_switches = true;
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

    const Total = struct { bodies: u32 = 0, edited: u32 = 0, ns: u64 = 0, simplify: Simplify.Counts = .{}, promote: Promote.Counts = .{}, graft: Inline.Counts = .{}, spec: Specialise.Counts = .{}, selects: u32 = 0, switches: u32 = 0, forwarded: u32 = 0, paths: SnapshotPaths.Counts = .{}, moved: u32 = 0, hoisted: Hoist.Counts = .{}, combined: CombineLoads.Counts = .{}, memory: Memory.Counts = .{}, tables: u32 = 0 };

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
        var forwarded = false;
        // The body has snapshot copies before splicing, which splicing and
        // path leaves ask, with forwarding on or not.
        var snapshots = false;
        for (std.enums.values(Pass)) |pass| {
            if (pass == .@"forward-snapshots") snapshots = interprocedural and CallAccess.hasSnapshot(current);
            if (!d.config.passes.contains(pass)) continue;
            switch (pass) {
                .specialise => if (!interprocedural) continue,
                .@"inline" => if (@TypeOf(resolver) == void) continue,
                .@"promote-after-inline" => if (!spliced and !forwarded) continue,
                .@"dead-writes" => if (!Memory.hasFill(current)) continue,
                .@"simplify-after-promote" => if (!promoted and !spliced and !forwarded) continue,
                .memory => if (!Memory.hasCandidate(current, d.config.memory_all)) continue,
                .switches => if (!Switches.hasCandidate(current)) continue,
                .select => if (index == null and !Select.hasCandidate(current, d.config.select_reductions)) continue,
                // Copies a splice brings in were placed in their own body.
                .@"forward-snapshots", .@"path-leaves" => if (!snapshots) continue,
                // Which call lanes a callee keeps comes from the image.
                .@"move-homes" => if (!interprocedural or !MoveHomes.hasCandidate(current)) continue,
                .@"combine-loads" => if (!CombineLoads.hasCandidate(current)) continue,
                .@"hoist-invariants" => if (!Hoist.hasCandidate(current)) continue,
                // Whether the body returns through a hidden home comes from the image.
                .@"lookup-table" => if (!interprocedural or !LookupTable.hasCandidate(current)) continue,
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
                .@"inline" => if (dev) try Inline.operators(a, g.a, &index.?, resolver, &total.graft) else if (interprocedural) try Inline.run(a, g.a, current, &index.?, resolver, .{ .recursive = d.config.recursive_large and snapshots, .once = d.config.called_once }, &total.graft) else unreachable,
                .switches => try Switches.run(a, &index.?, &total.switches),
                .select => try Select.run(a, &index.?, d.config.select_reductions, d.config.select_branch_bools, &total.selects),
                .@"forward-snapshots" => if (interprocedural) try ForwardSnapshots.run(a, &index.?, resolver, &total.forwarded) else unreachable,
                .@"path-leaves" => if (interprocedural) try SnapshotPaths.run(a, &index.?, resolver, d.config.lane_loads, &total.paths) else unreachable,
                .@"move-homes" => if (interprocedural) try MoveHomes.run(a, &index.?, resolver, &total.moved) else unreachable,
                .@"hoist-invariants" => try Hoist.run(a, &index.?, &total.hoisted),
                .@"dead-writes" => try Memory.deadWrites(a, &index.?, &total.memory),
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
                // Placement and moves retain IDs and the input arena's operand lists.
                // All other edits own their output in the next arena.
                const shares_input = pass == .@"move-homes";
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
                .switches => try w.print(", formed {d}", .{t.switches}),
                .select => try w.print(", formed {d}", .{t.selects}),
                .@"forward-snapshots" => try w.print(", forwarded {d}", .{t.forwarded}),
                .@"path-leaves" => try w.print(", copies {d}, moved {d}, lanes {d}", .{ t.paths.copies, t.paths.moved, t.paths.lanes }),
                .@"move-homes" => try w.print(", moved {d}", .{t.moved}),
                .@"hoist-invariants" => inline for (@typeInfo(Hoist.Counts).@"struct".field_names) |f| {
                    try w.print(", {s} {d}", .{ f, @field(t.hoisted, f) });
                },
                .@"combine-loads" => try w.print(", words {d}, compares {d}", .{ t.combined.words, t.combined.compares }),
                .@"lookup-table" => try w.print(", tables {d}", .{t.tables}),
                .memory, .@"dead-writes" => inline for (@typeInfo(Memory.Counts).@"struct".field_names) |f| {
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
    _ = MoveHomes;
    _ = Memory;
    _ = @import("specialise_test.zig");
    _ = @import("unroll.zig");
    _ = @import("inline_test.zig");
    _ = @import("memory_test.zig");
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
    try c.parse("simplify,promote,specialise,inline,switches,select,combine-loads,forward-snapshots,path-leaves,move-homes,hoist-invariants,memory,dead-writes,lookup-table");
    try std.testing.expectEqual(std.EnumSet(Pass).full, c.passes);
    try std.testing.expect(!c.argument_leaves and !c.lane_loads and !c.owner_result_home and !c.memory_all);
    try c.parse("select.reductions");
    try std.testing.expect(c.select_reductions and c.passes.contains(.select));
    try std.testing.expectError(error.UnknownPass, c.parse("baseline"));
    try c.parse("forward-snapshots.path-leaves");
    try std.testing.expect(c.passes.contains(.@"path-leaves") and !c.lane_loads);
    try c.parse("forward-snapshots.lane-loads");
    try std.testing.expect(c.lane_loads and c.passes.contains(.@"path-leaves"));
    try c.parse("inline.recursive");
    try std.testing.expect(c.recursive_large and c.passes.contains(.@"inline") and !c.drop_spliced);
    try c.parse("inline.called-once");
    try std.testing.expect(c.called_once and c.passes.contains(.@"inline") and !c.recursive_large);
    try c.parse("inline.drop-spliced");
    try std.testing.expect(c.drop_spliced and c.passes.contains(.@"inline"));
    try c.parse("forward-snapshots");
    try std.testing.expect(!c.passes.contains(.@"path-leaves"));
    try c.parse("memory.all");
    try std.testing.expect(c.memory_all and c.passes.contains(.memory));
    try c.parse("optional-result-home");
    try std.testing.expect(c.optional_result_home and !c.owner_result_home);
    try c.parse("record-result-home");
    try std.testing.expect(c.record_result_home and !c.optional_result_home);
    try c.parse("unroll");
    try std.testing.expect(c.unroll and !c.on());
}

test "KOVA_INTERNAL_OUT_OF_LINE names functions as their symbols spell them" {
    const func: Image.Name = .init("kova", "FP3:pkg8:pkg::modN4:func");
    try std.testing.expect(!Config.release.outOfLine(func));
    var c: Config = .{ .out_of_line = "pkg::mod,pkg::mod::func" };
    try std.testing.expect(c.outOfLine(func));
    c.out_of_line = "pkg::mod,func";
    try std.testing.expect(!c.outOfLine(func));
}

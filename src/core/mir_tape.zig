//! Portable projection of the selected MIR read by register allocation.
const std = @import("std");
const G = @import("graph.zig");
const M = @import("../mir/mir.zig");
const A = @import("../mir/allocate.zig");
const R = @import("regs.zig");
const root = @import("root");

pub const env_name = "KOVA_INTERNAL_MIR_KERNEL";
pub const enabled = @hasDecl(root, "enable_mir_kernel") and root.enable_mir_kernel;
pub threadlocal var active: ?*Trace = null;
/// Independently scoped to the one selected graph being recorded or replayed.
pub threadlocal var fixture: ?*Trace = null;

pub inline fn observe(m: *const M.Func, reserved: u64, mode: A.Mode, plan: A.Plan) void {
    if (comptime enabled) if (active) |trace| trace.body(m, reserved, mode, plan);
    if (fixture) |trace| trace.body(m, reserved, mode, plan);
}
pub const magic = 0x3252494d; // MIR2
pub const none = std.math.maxInt(u32);
pub const end = none;
pub const Tag = enum(u32) { other, dead, reuse, dead_reuse, imm, wide_imm, address, exit, exit_reuse, jump, branch, multiway };

pub const Words = struct {
    rows: std.ArrayList(u32) = .empty,
    a: std.mem.Allocator = std.heap.c_allocator,

    pub fn put(w: *Words, cells: []const u32) !void {
        try w.rows.appendSlice(w.a, cells);
    }
    fn wide(w: *Words, value: u64) !void {
        try w.put(&.{ @truncate(value), @truncate(value >> 32) });
    }
    pub fn bytes(w: Words) []const u8 {
        // The hosts that record and replay these words are little-endian.
        return std.mem.sliceAsBytes(w.rows.items);
    }
    pub fn deinit(w: *Words) void {
        w.rows.deinit(w.a);
    }
};

pub const Trace = struct {
    input: Words = .{},
    output: Words = .{},
    failed: bool = false,

    pub fn deinit(t: *Trace) void {
        t.output.deinit();
        t.input.deinit();
    }
    pub fn write(t: *Trace, io: std.Io, path: []const u8) !void {
        if (t.failed or t.input.rows.items.len == 0) return;
        try t.input.put(&.{end});
        const out_path = try std.fmt.allocPrint(t.input.a, "{s}.out", .{path});
        defer t.input.a.free(out_path);
        const dir = std.Io.Dir.cwd();
        try dir.writeFile(io, .{ .sub_path = out_path, .data = t.output.bytes(), .flags = .{ .exclusive = true } });
        try dir.writeFile(io, .{ .sub_path = path, .data = t.input.bytes(), .flags = .{ .exclusive = true } });
    }
    pub fn body(t: *Trace, m: *const M.Func, reserved: u64, mode: A.Mode, plan: A.Plan) void {
        if (t.failed) return;
        t.record(m, reserved, mode, plan) catch {
            t.failed = true;
        };
    }
    fn record(t: *Trace, m: *const M.Func, reserved: u64, mode: A.Mode, plan: A.Plan) !void {
        const w = &t.input;
        if (w.rows.items.len == 0) try w.put(&.{magic});
        try w.put(&.{
            @intCast(m.insts.items.len),       @intCast(m.operands.items.len),  @intCast(m.types.items.len),
            @intCast(m.blocks.len),            @intCast(m.spare_constants.len), @backingInt(mode),
            @intFromBool(m.sanitize != .none), @intFromBool(m.env.two_address), @intFromBool(m.env.preserve_across_calls),
        });
        for (m.env.classes) |bank| try w.wide(bank);
        try w.wide(m.env.call_clobbers);
        try w.wide(reserved);
        for (m.params) |p| try w.put(&.{ p.start, p.len });
        std.debug.assert(m.params.len == m.blocks.len);
        for (m.types.items) |ty| try w.put(&.{@intFromBool(ty.isFloat())});
        for (m.spare_constants) |v| try w.put(&.{@backingInt(v)});
        for (m.operands.items) |u| try w.put(&.{ @backingInt(u.value), reg(u.fixed) });
        for (m.insts.items) |i| {
            var x: u32 = 0;
            var y: u32 = 0;
            const tag: Tag = if (M.exitTarget(i.op)) |to| edge: {
                x = @backingInt(to);
                break :edge if (M.reusesFirstOp(i.op)) .exit_reuse else .exit;
            } else switch (i.op) {
                .imm => |bits| if (m.env.wide_constant) |wide| (if (wide(bits)) .wide_imm else .imm) else .imm,
                .address => .address,
                .jump => |to| edge: {
                    x = @backingInt(to);
                    break :edge .jump;
                },
                .branch => |b| edge: {
                    x = @backingInt(b.yes);
                    y = @backingInt(b.no);
                    break :edge .branch;
                },
                .switch_ => |s| edge: {
                    x = @intCast(s.cases.len);
                    y = @backingInt(s.default);
                    break :edge .multiway;
                },
                .lea, .lea_disp, .compare, .load, .alu_shifted => .dead,
                .mul, .mul_imm, .alu, .alu_imm, .shift_imm, .canonical => if (M.reusesFirstOp(i.op)) .dead_reuse else .dead,
                else => if (M.reusesFirstOp(i.op)) .reuse else .other,
            };
            try w.put(&.{ @backingInt(i.block), @backingInt(tag), i.src.start, i.src.len, if (i.dst) |d| @backingInt(d.value) else none, if (i.dst) |d| reg(d.fixed) else none, x, y });
            try w.wide(i.clobbers);
            if (i.op == .switch_) for (i.op.switch_.cases) |c| try w.put(&.{@backingInt(c.to)});
        }
        try receipt(&t.output, m, plan);
    }
};

fn reg(r: ?R.PReg) u32 {
    return if (r) |n| @backingInt(n) else none;
}

pub fn receipt(w: *Words, m: *const M.Func, p: A.Plan) !void {
    try w.put(&.{ @backingInt(p.outcome), @intCast(p.points.len), @intCast(p.edits.len), @intCast(p.slots.len), @intCast(p.homes.len), @intCast(p.depth.len), @intCast(p.inner_loops.len) });
    try w.wide(p.written);
    for (m.insts.items, p.points) |i, point| {
        try w.put(&.{ point.before.start, point.before.len, point.after.start, point.after.len, reg(point.def) });
        if (point.emits(i)) for (p.uses[i.src.start..][0..i.src.len]) |r| try w.put(&.{reg(r)});
    }
    for (p.edits) |edit| switch (edit) {
        .move => |e| try w.put(&.{ 0, reg(e.to), reg(e.from) }),
        .reload => |e| try w.put(&.{ 1, reg(e.to), e.spill }),
        .spill => |e| try w.put(&.{ 2, reg(e.from), e.spill }),
        .save => |e| try w.put(&.{ 3, reg(e.from), e.spill }),
        .argument => |e| try w.put(&.{ 4, reg(e.from), e.spill }),
        .swap => |e| try w.put(&.{ 5, reg(e.a), reg(e.b) }),
        .remat => |e| try w.put(&.{ 6, reg(e.to), e.inst }),
    };
    for (p.slots) |v| try w.put(&.{@backingInt(v)});
    for (p.homes) |h| switch (h) {
        .none => try w.put(&.{ 0, 0 }),
        .reg => |r| try w.put(&.{ 1, reg(r) }),
        .slot => |slot| try w.put(&.{ 2, slot }),
    };
    for (p.depth) |d| try w.put(&.{d});
    for (p.inner_loops) |l| try w.put(&.{ l.first, @backingInt(l.skip), l.run_end });
    if (p.cfg) |cfg| {
        try w.put(&.{ @intCast(cfg.len()), @intCast(cfg.succ.len) });
        for (cfg.ids) |id| try w.put(&.{@backingInt(id)});
        for ([_][]const u32{ cfg.index, cfg.first, cfg.end, cfg.succ_start, cfg.term_start, cfg.succ, cfg.exit_at, cfg.post }) |column| try w.put(column);
    }
}

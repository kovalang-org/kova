//! Standalone ReleaseFast baseline: replay the compiler's actual allocator.
const std = @import("std");
const T = @import("mir_tape.zig");
const A = @import("../mir/allocate.zig");
const M = @import("../mir/mir.zig");
const G = @import("graph.zig");
const R = @import("regs.zig");
const Scratch = @import("../scratch_arena.zig");

const Cursor = struct {
    bytes: []const u8,
    at: usize = 0,
    fn word(c: *Cursor) u32 {
        if (c.at + 4 > c.bytes.len) @panic("truncated MIR tape");
        const n = std.mem.readInt(u32, c.bytes[c.at..][0..4], .little);
        c.at += 4;
        return n;
    }
    fn wide(c: *Cursor) u64 {
        const lo = c.word();
        return lo | @as(u64, c.word()) << 32;
    }
};

fn register(n: u32) ?R.PReg {
    return if (n == T.none) null else .of(@intCast(n));
}

// Unread fields have no meaning in this replay: e.g. a reuse-only tag may be
// represented by an ALU memory op with a dummy memory index.
const Bank = struct {
    env: R.RegEnv,
    m: M.Func,
    reserved: u64,
    mode: A.Mode,
};

fn wideConstant(bits: u64) bool {
    return bits != 0;
}

fn body(c: *Cursor, a: std.mem.Allocator, n: usize, b: *Bank) !void {
    const operands = c.word();
    const values = c.word();
    const blocks = c.word();
    const spare = c.word();
    b.mode = @fromBackingInt(@intCast(c.word()));
    const sanitize = c.word() != 0;
    const two_address = c.word() != 0;
    const preserve = c.word() != 0;
    b.env = .{
        .classes = .{ c.wide(), c.wide() },
        .call_clobbers = c.wide(),
        .scratch = 0,
        .private = undefined,
        .c = undefined,
        .two_address = two_address,
        .vec_base = 0,
        .wide_constant = if (two_address) null else wideConstant,
        .preserve_across_calls = preserve,
    };
    b.reserved = c.wide();
    const params = try a.alloc(G.Range, blocks);
    for (params) |*p| p.* = .{ .start = c.word(), .len = c.word() };
    const lanes = try a.alloc(G.Ty, values);
    for (lanes) |*v| v.* = if (c.word() == 0) .ptr else .f64;
    const constants = try a.alloc(G.Value, spare);
    for (constants) |*v| v.* = @fromBackingInt(@intCast(c.word()));
    const args = try a.alloc(M.Operand, operands);
    for (args) |*u| u.* = .{ .value = @fromBackingInt(@intCast(c.word())), .fixed = register(c.word()) };
    const insts = try a.alloc(M.Inst, n);
    for (insts) |*i| {
        const block: G.Block = @fromBackingInt(@intCast(c.word()));
        const tag: T.Tag = @fromBackingInt(@intCast(c.word()));
        const start, const len = .{ c.word(), c.word() };
        const dst = c.word();
        const fixed = register(c.word());
        const x, const y = .{ c.word(), c.word() };
        const clobbers = c.wide();
        const op: M.Op = switch (tag) {
            .other => .parameter,
            .dead => .{ .lea_disp = 0 },
            .reuse => .{ .alu_mem = .{ .op = .add, .mem = 0 } },
            .dead_reuse => .{ .alu = .add },
            .imm => .{ .imm = 0 },
            .wide_imm => .{ .imm = 1 },
            .address => .{ .address = @fromBackingInt(@intCast(0)) },
            .exit => .{ .exit_nonzero = @fromBackingInt(@intCast(x)) },
            .exit_reuse => .{ .exit_alu = .{ .op = .add, .int = undefined, .imm = null, .failure = @fromBackingInt(@intCast(x)) } },
            .jump => .{ .jump = @fromBackingInt(@intCast(x)) },
            .branch => .{ .branch = .{ .yes = @fromBackingInt(@intCast(x)), .no = @fromBackingInt(@intCast(y)) } },
            .multiway => sw: {
                const cases = try a.alloc(M.Switch.Case, x);
                for (cases) |*k| k.* = .{ .bits = 0, .to = @fromBackingInt(@intCast(c.word())) };
                const s = try a.create(M.Switch);
                s.* = .{ .cases = cases, .default = @fromBackingInt(@intCast(y)), .signed = false, .dispatch = .search };
                break :sw .{ .switch_ = s };
            },
        };
        i.* = .{ .block = block, .src = .{ .start = start, .len = len }, .dst = if (dst == T.none) null else .{ .value = @fromBackingInt(@intCast(dst)), .fixed = fixed }, .op = op, .clobbers = clobbers };
    }
    b.m = .{ .env = &b.env, .a = a, .insts = .{ .items = insts, .capacity = n, .pointer_stability = .{} }, .types = .{ .items = lanes, .capacity = values, .pointer_stability = .{} }, .operands = .{ .items = args, .capacity = operands, .pointer_stability = .{} }, .params = params, .blocks = try a.alloc(?u32, blocks), .slots = &.{}, .spare_constants = constants, .sanitize = if (sanitize) .address else .none };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or args.len > 4) return error.Usage;
    const times = if (args.len >= 3) try std.fmt.parseInt(usize, args[2], 10) else 1;
    if (times == 0) return error.Usage;
    const decode_only = args.len == 4 and std.mem.eql(u8, args[3], "decode");
    var scratch: Scratch = .{};
    defer scratch.deinit();
    var input: Scratch = .{};
    defer input.deinit();
    const a = std.heap.c_allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], a, .limited(std.math.maxInt(u32)));
    defer a.free(bytes);
    var out: T.Words = .{};
    defer out.deinit();
    var c: Cursor = .{ .bytes = bytes };
    if (c.word() != T.magic) return error.BadMirTape;
    while (true) {
        const n = c.word();
        if (n == T.end) break;
        var b: Bank = undefined;
        try body(&c, input.allocator(), n, &b);
        if (decode_only) {
            var summary: u32 = 0;
            for (b.m.insts.items) |i| summary +%= @backingInt(i.block) +% i.src.len;
            try out.put(&.{summary});
        } else {
            b.m.a = scratch.allocator();
            for (0..times) |round| {
                const plan = try A.allocate(&b.m, b.reserved, b.mode);
                if (round + 1 == times) try T.receipt(&out, &b.m, plan);
                scratch.reset(1024 * 1024);
            }
        }
        input.reset(256 * 1024);
    }
    if (c.at != bytes.len) return error.TrailingMirTape;
    var buf: [8192]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buf);
    try stdout.interface.writeAll(out.bytes());
    try stdout.interface.flush();
}

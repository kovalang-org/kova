//! The placement functions against Clang: each table in `tables/` (written
//! by `tools/c_abi_tables.py`, which documents the format) lists cases, a
//! signature and where Clang passes each leaf; a case passes when its plan,
//! spelled the same way, gives the same lines. `tables/sysv_corpus.txt`, in
//! the same format, holds what the x86-64 lowering gives every C signature
//! the test cases bind, which the SysV plan must match too.
const std = @import("std");
const abi = @import("../abi.zig");
const Allocator = std.mem.Allocator;

const Arch = enum { x86_64, arm64 };

fn archOf(c: abi.Convention) Arch {
    return switch (c) {
        .sysv, .win64, .private => .x86_64,
        .aapcs64, .apple_arm64 => .arm64,
    };
}

const x86_gprs = [_][]const u8{ "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15" };

fn writeReg(w: *std.Io.Writer, arch: Arch, r: abi.Reg) !void {
    switch (r) {
        .x87 => try w.writeAll("st0"),
        .gpr => |n| if (arch == .x86_64) try w.writeAll(x86_gprs[n]) else try w.print("x{d}", .{n}),
        .fpr => |n| if (arch == .x86_64) try w.print("xmm{d}", .{n}) else try w.print("v{d}", .{n}),
    }
}

fn writeLoc(w: *std.Io.Writer, arch: Arch, loc: abi.Loc, at: u32) !void {
    switch (loc) {
        .reg => |r| {
            try writeReg(w, arch, r);
            try w.print("+{d}", .{at});
        },
        .stack => |s| try w.print("stack+{d}", .{s + at}),
    }
}

/// The bytes of a leaf the table follows: an x87 `long double` holds ten, arm64's quad sixteen.
fn significant(arch: Arch, l: abi.Leaf) u32 {
    return if (arch == .x86_64 and l.kind == .float and l.size == 16) 10 else l.size;
}

/// `off=place` for each leaf but an unnamed bit-field's, as the table spells it.
fn writeLeaves(a: Allocator, w: *std.Io.Writer, arch: Arch, v: abi.Value, parts: []const abi.Part) !void {
    var first = true;
    for (v.leaves) |l| {
        if (l.kind == .unnamed) continue;
        if (!first) try w.writeByte(' ');
        first = false;
        try w.print("{d}=", .{l.offset});
        const end = l.offset + significant(arch, l);
        var whole: std.ArrayList([]const u8) = .empty;
        for (parts) |p| if (p.offset <= l.offset and end <= p.offset + p.size) {
            var one: std.Io.Writer.Allocating = .init(a);
            try writeLoc(&one.writer, arch, p.loc, l.offset - p.offset);
            switch (p.extend) {
                .none => {},
                .sign => try one.writer.writeAll("!s"),
                .zero => try one.writer.writeAll("!z"),
            }
            try whole.append(a, one.written());
        };
        if (whole.items.len != 0) {
            std.mem.sort([]const u8, whole.items, {}, lessThan);
            for (whole.items, 0..) |s, k| {
                if (k != 0) try w.writeByte('|');
                try w.writeAll(s);
            }
            continue;
        }
        // Split across parts: each piece with its length.
        var at = l.offset;
        while (at < end) {
            const p = for (parts) |p| {
                if (p.offset <= at and at < p.offset + p.size) break p;
            } else {
                try w.writeAll("nowhere");
                break;
            };
            const stop = @min(end, p.offset + p.size);
            if (at != l.offset) try w.writeByte(',');
            try writeLoc(w, arch, p.loc, at - p.offset);
            try w.print(":{d}", .{stop - at});
            at = stop;
        }
    }
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

/// The table's lines for `plan`.
pub fn render(a: Allocator, convention: abi.Convention, sig: abi.Signature, plan: abi.Plan) ![]const u8 {
    const arch = archOf(convention);
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    for (plan.args, sig.params) |arg, v| {
        try w.writeAll("arg ");
        switch (arg) {
            .indirect => |loc| {
                try w.writeAll("ref ");
                switch (loc) {
                    .reg => |r| try writeReg(w, arch, r),
                    .stack => |s| try w.print("stack+{d}", .{s}),
                }
            },
            .direct => |parts| try writeLeaves(a, w, arch, v, parts),
        }
        try w.writeByte('\n');
    }
    try w.writeAll("ret ");
    switch (plan.ret) {
        .none => try w.writeAll("none"),
        .direct => |parts| try writeLeaves(a, w, arch, sig.result.?, parts),
        .indirect => |r| {
            try w.writeAll("ref ");
            try writeReg(w, arch, r.address);
            if (r.echo) |e| {
                try w.writeAll(" echo ");
                try writeReg(w, arch, e);
            }
        },
    }
    try w.print("\nstack {d}\n", .{plan.stack_bytes});
    if (plan.vector_count) |v| try w.print("al {d}\n", .{v.count});
    return out.written();
}

fn parseValue(a: Allocator, text: []const u8) !abi.Value {
    if (text[0] != '{') {
        const l = try parseLeaf(text);
        return .{ .leaves = try a.dupe(abi.Leaf, &.{l}), .size = l.size, .alignment = l.size };
    }
    const close = std.mem.indexOfScalar(u8, text, '}') orelse return error.Syntax;
    var leaves: std.ArrayList(abi.Leaf) = .empty;
    var words = std.mem.tokenizeScalar(u8, text[1..close], ' ');
    while (words.next()) |word| {
        const at = std.mem.indexOfScalar(u8, word, '@') orelse return error.Syntax;
        var l = try parseLeaf(word[0..at]);
        l.offset = try std.fmt.parseInt(u32, word[at + 1 ..], 10);
        try leaves.append(a, l);
    }
    // `:size:align`, then `/natural` where it differs.
    var fields = std.mem.tokenizeAny(u8, text[close + 1 ..], ":/");
    const size = try std.fmt.parseInt(u32, fields.next() orelse return error.Syntax, 10);
    const alignment = try std.fmt.parseInt(u32, fields.next() orelse return error.Syntax, 10);
    const natural = if (fields.next()) |n| try std.fmt.parseInt(u32, n, 10) else null;
    return .{ .leaves = leaves.items, .size = size, .alignment = alignment, .record = true, .natural_alignment = natural };
}

fn parseLeaf(text: []const u8) !abi.Leaf {
    const kind: abi.Kind = switch (text[0]) {
        'i' => .signed,
        'u' => .unsigned,
        'f' => .float,
        'v' => .vector,
        'b' => .bits,
        'n' => .unnamed,
        else => return error.Syntax,
    };
    return .{ .offset = 0, .size = try std.fmt.parseInt(u8, text[1..], 10), .kind = kind };
}

/// `A0, A1 -> R`, `A0, ... A1 -> R`.
pub fn parseSignature(a: Allocator, text: []const u8) !abi.Signature {
    const arrow = std.mem.lastIndexOf(u8, text, "->") orelse return error.Syntax;
    const left = std.mem.trim(u8, text[0..arrow], " ");
    const right = std.mem.trim(u8, text[arrow + 2 ..], " ");
    var params: std.ArrayList(abi.Value) = .empty;
    var named: ?u32 = null;
    var items = std.mem.tokenizeSequence(u8, left, ", ");
    while (items.next()) |item| {
        var t = item;
        if (std.mem.startsWith(u8, t, "...")) {
            named = @intCast(params.items.len);
            t = std.mem.trim(u8, t[3..], " ");
            if (t.len == 0) continue;
        }
        try params.append(a, try parseValue(a, t));
    }
    const result = if (std.mem.eql(u8, right, "void")) null else try parseValue(a, right);
    return .{ .params = params.items, .result = result, .named = named };
}

/// The cases of `table` whose plans under `convention` don't give its
/// lines, each with what the plan gives; empty when all agree.
fn mismatches(a: Allocator, convention: abi.Convention, table: []const u8, extension: bool) ![]const u8 {
    var report: std.Io.Writer.Allocating = .init(a);
    var cases = std.mem.splitSequence(u8, table, "\ncase ");
    _ = cases.next(); // the header
    var count: usize = 0;
    while (cases.next()) |block| {
        count += 1;
        const name_end = std.mem.indexOfScalar(u8, block, '\n') orelse return error.Syntax;
        const name = block[0..name_end];
        const rest = block[name_end + 1 ..];
        if (!std.mem.startsWith(u8, rest, "sig ")) return error.Syntax;
        const sig_end = std.mem.indexOfScalar(u8, rest, '\n') orelse return error.Syntax;
        const sig = try parseSignature(a, rest[4..sig_end]);
        const want = std.mem.trimEnd(u8, rest[sig_end + 1 ..], "\n");
        var got: []const u8 = if (abi.place(convention, a, sig)) |plan|
            std.mem.trimEnd(u8, try render(a, convention, sig, plan), "\n")
        else |e|
            @errorName(e);
        if (!extension) for ([_][]const u8{ "!s", "!z" }) |mark| {
            got = try std.mem.replaceOwned(u8, a, got, mark, "");
        };
        if (!std.mem.eql(u8, want, got))
            try report.writer.print("{t} {s}: {s}\n--- Clang\n{s}\n--- plan\n{s}\n\n", .{ convention, name, rest[4..sig_end], want, got });
    }
    if (count == 0) return error.Syntax;
    return report.written();
}

fn checkTable(convention: abi.Convention, table: []const u8, extension: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const report = try mismatches(arena.allocator(), convention, table, extension);
    if (report.len != 0) {
        std.debug.print("{s}", .{report});
        return error.TestUnexpectedResult;
    }
}

test "x86-64 SysV agrees with Clang" {
    try checkTable(.sysv, @embedFile("tables/sysv.txt"), true);
}

test "x86-64 SysV agrees with today's lowering on every C signature the cases bind" {
    try checkTable(.sysv, @embedFile("tables/sysv_corpus.txt"), false);
}

test "AAPCS64 agrees with Clang" {
    try checkTable(.aapcs64, @embedFile("tables/aapcs64.txt"), true);
}

test "Apple arm64 agrees with Clang" {
    try checkTable(.apple_arm64, @embedFile("tables/apple_arm64.txt"), true);
}

test "Win64 agrees with Clang" {
    try checkTable(.win64, @embedFile("tables/win64.txt"), true);
}

fn leafValue(kind: abi.Kind, size: u8) abi.Value {
    const leaves = switch (kind) {
        inline else => |k| switch (size) {
            inline 1, 2, 4, 8, 16, 32 => |n| &[_]abi.Leaf{.{ .offset = 0, .size = n, .kind = k }},
            else => unreachable,
        },
    };
    return .{ .leaves = leaves, .size = size, .alignment = size };
}

test "shapes no convention admits yet" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (std.enums.values(abi.Convention)) |c| {
        for ([_]abi.Value{
            leafValue(.signed, 16),
            leafValue(.vector, 32),
            .{ .leaves = &.{}, .size = 0, .alignment = 1, .record = true },
        }) |v| {
            try std.testing.expectError(error.Unsupported, abi.place(c, a, .{ .params = &.{v} }));
            try std.testing.expectError(error.Unsupported, abi.place(c, a, .{ .params = &.{}, .result = v }));
        }
        // A sixteen-byte float is x87's `long double` on x86-64 SysV and a quad on AAPCS64
        // (which Apple's C has no type for).
        const wide = abi.place(c, a, .{ .params = &.{leafValue(.float, 16)} });
        if (c == .win64 or c == .private) try std.testing.expectError(error.Unsupported, wide) else _ = try wide;
    }
    try std.testing.expectError(error.Unsupported, abi.place(.private, a, .{ .params = &.{leafValue(.vector, 16)} }));
}

test "stack alignment, home bytes and registers a call keeps" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sig = try parseSignature(a, "i8, i8, i8, i8, i8, i8, {i8@0 i8@8 i8@16 i8@24}:32:32 -> void");
    try std.testing.expectEqual(32, (try abi.place(.sysv, a, sig)).stack_align);
    for ([_]abi.Convention{ .aapcs64, .apple_arm64, .win64, .private }) |c|
        try std.testing.expectEqual(16, (try abi.place(c, a, try parseSignature(a, "i8 -> void"))).stack_align);
    const none = try parseSignature(a, "-> void");
    try std.testing.expectEqual(32, (try abi.place(.win64, a, none)).shadow);
    try std.testing.expectEqual(32, (try abi.place(.win64, a, none)).stack_bytes);
    try std.testing.expectEqual(0, (try abi.place(.sysv, a, none)).shadow);
    const apple = (try abi.place(.apple_arm64, a, none)).clobbers;
    try std.testing.expect(apple.reserved == abi.bit(18) and apple.gpr & abi.bit(18) == 0);
    const linux = (try abi.place(.aapcs64, a, none)).clobbers;
    try std.testing.expect(linux.gpr & abi.bit(18) != 0 and linux.gpr & abi.bit(19) == 0 and linux.fpr_upper == 0xff00);
    try std.testing.expect(abi.win64.clobbers.fpr & abi.bit(6) == 0);
}

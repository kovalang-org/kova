const std = @import("std");
const alloc = std.heap.smp_allocator;
const Line = struct {
    cents: u64,
    quantity: u16,
    tax_bps: u16,
    voided: bool,
    fn charge(self: Line) u128 {
        const rate = 10000 + @as(u128, self.tax_bps);
        return @as(u128, self.cents) * self.quantity * rate;
    }
};
fn invoices(seed: u64, rounds: usize) u128 {
    var lines: std.ArrayList(Line) = .empty;
    defer lines.deinit(alloc);
    for (0..1024) |i| lines.append(alloc, .{ .cents = seed + i, .quantity = @intCast(i % 19 + 1), .tax_bps = @intCast(i % 7 * 100), .voided = i % 23 == 0 }) catch @trap();
    var total: u128 = 0;
    for (0..rounds) |r| {
        lines.items[r % 1024].cents += 1;
        for (lines.items) |line| {
            if (!line.voided) total += line.charge();
        }
    }
    return total;
}
const Page = struct {
    region: u256,
    active: u256,
    deleted: u256,
    fn visible(self: Page) u256 {
        return self.region & self.active & ~self.deleted;
    }
};
fn bitmap(seed: u64, rounds: usize) u256 {
    var pages: std.ArrayList(Page) = .empty;
    defer pages.deinit(alloc);
    var x: u256 = seed;
    for (0..1024) |_| {
        x = x *% 6364136223846793005 +% 1;
        pages.append(alloc, .{ .region = x, .active = x ^ (x << 13), .deleted = x >> 9 }) catch @trap();
    }
    var digest: u256 = 0;
    for (0..rounds) |r| {
        pages.items[r % 1024].deleted |= @as(u256, 1) << @intCast(r % 256);
        for (pages.items) |page| {
            const mask = page.visible();
            if (mask != 0) digest +%= mask;
        }
    }
    return digest;
}
const Grant = struct {
    cliff: u32,
    rate: u64,
    paid: u128,
    fn vested(self: Grant, height: u32) u128 {
        if (height < self.cliff) return 0;
        return (@as(u128, height - self.cliff) + 1) * self.rate;
    }
};
fn vesting(seed: u64, rounds: usize) u128 {
    var grants: std.ArrayList(Grant) = .empty;
    defer grants.deinit(alloc);
    for (0..1024) |i| grants.append(alloc, .{ .cliff = @intCast(i), .rate = seed + i, .paid = 0 }) catch @trap();
    var sent: u128 = 0;
    for (0..rounds) |r| {
        for (grants.items) |*g| {
            const due = g.vested(@intCast(r));
            if (due > g.paid) {
                sent += due - g.paid;
                g.paid = due;
            }
        }
    }
    return sent;
}
fn execute(code: []const u8, input: u256) u256 {
    var stack: [16]u256 = @splat(0);
    stack[0] = input;
    var top: usize = 0;
    var pc: usize = 0;
    while (pc < code.len) {
        const op = code[pc];
        pc += 1;
        switch (op) {
            0x60 => {
                top += 1;
                stack[top] = code[pc];
                pc += 1;
            },
            0x80 => {
                stack[top + 1] = stack[top];
                top += 1;
            },
            1, 2, 0x18 => {
                const rhs = stack[top];
                top -= 1;
                if (op == 1) stack[top] +%= rhs else if (op == 2) stack[top] *%= rhs else stack[top] ^= rhs;
            },
            else => @trap(),
        }
    }
    return stack[top];
}
fn evm(seed: u64, rounds: usize) u256 {
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(alloc);
    for (0..128) |i| code.appendSlice(alloc, &.{ 0x80, 0x60, 34, 2, 0x60, @intCast(i), 1, 0x18 }) catch @trap();
    var result: u256 = seed;
    for (0..rounds) |_| result = execute(code.items, result);
    return result;
}
extern fn puts(s: [*:0]const u8) c_int;
pub export fn main(argc: c_int, argv: [*][*:0]u8) c_int {
    if (argc != 4) return 2;
    const name = std.mem.span(argv[1]);
    const seed = std.fmt.parseInt(u64, std.mem.span(argv[2]), 10) catch return 2;
    const rounds = std.fmt.parseInt(usize, std.mem.span(argv[3]), 10) catch return 2;
    const result: u256 = if (std.mem.eql(u8, name, "invoices")) invoices(seed, rounds) else if (std.mem.eql(u8, name, "bitmap")) bitmap(seed, rounds) else if (std.mem.eql(u8, name, "vesting")) vesting(seed, rounds) else if (std.mem.eql(u8, name, "evm")) evm(seed, rounds) else return 2;
    var buf: [80]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{d}", .{result}, 0) catch @trap();
    _ = puts(text.ptr);
    return 0;
}

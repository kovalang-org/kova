const std = @import("std");
extern fn read(fd: c_int, dest: [*]u8, size: usize) isize;
extern fn printf(fmt: [*:0]const u8, ...) c_int;
fn input(value: anytype) void {
    var buf: []u8 = std.mem.asBytes(value);
    while (buf.len != 0) {
        const n = read(0, buf.ptr, buf.len);
        if (n <= 0) @trap();
        buf = buf[@intCast(n)..];
    }
}
fn trace(h: u64, x: anytype) u64 {
    var result = h *% 33;
    inline for (0..@bitSizeOf(@TypeOf(x)) / 64) |i| {
        result +%= @truncate(x >> (64 * i));
    }
    return result;
}
fn ledger(bank: *const [256][3]u128, count: usize) u128 {
    var h: u64 = 0;
    var state: u128 = 0;
    for (0..count) |_| {
        var total: i128 = 0;
        var units: i128 = 0;
        for (bank) |row| {
            const price = @as(i128, @as(i64, @bitCast(@as(u64, @truncate(row[0]))))) * 1000000 + @as(i128, @intCast(state & 65535));
            const quantity: i128 = @intCast(row[1]);
            total += price * quantity;
            units += quantity;
        }
        state = @bitCast(total ^ @divTrunc(total, units));
        h = trace(h, state);
    }
    return state ^ h;
}
fn swaps(bank: *const [256][3]u256, count: usize) u256 {
    var h: u64 = 0;
    var left: u256 = 1000000000000000000000000000;
    var right = left * 2;
    for (0..count) |_| {
        for (bank) |row| {
            const paid = row[0] * 997;
            const out: u256 = @intCast(@as(u512, paid) * right / (left * 1000 + paid));
            right -= out;
            left += row[0];
            std.mem.swap(u256, &left, &right);
            h = trace(h, left ^ right);
        }
    }
    return left ^ right ^ h;
}
fn evm(bank: *const [256][3]u256, count: usize) u256 {
    var code: [21]u8 = undefined;
    input(&code);
    var depth: i32 = 0;
    for (code) |op| {
        depth += switch (op) {
            0, 1, 2, 10 => @as(i32, 1),
            7 => -2,
            3...6, 8, 9 => -1,
            else => @trap(),
        };
        if (depth < 0 or depth >= 4) @trap();
    }
    var h: u64 = 0;
    var s: [4]u256 = @splat(0);
    for (0..count) |_| {
        for (bank) |row| {
            var i: usize = 0;
            for (code) |op| switch (op) {
                0, 1, 2, 10 => {
                    i += 1;
                    s[i] = if (op == 10) 1 else row[op];
                },
                7 => {
                    i -= 2;
                    s[i] = @intCast(@as(u512, s[i]) * s[i + 1] % s[i + 2]);
                },
                else => {
                    i -= 1;
                    const x = s[i];
                    const y = s[i + 1];
                    s[i] = switch (op) {
                        3 => x +% y,
                        4 => x *% y,
                        5 => x / y,
                        6 => x % y,
                        8 => x << @truncate(y),
                        9 => @intFromBool(x < y),
                        else => @trap(),
                    };
                },
            };
            h = trace(h, s[0]);
        }
    }
    return s[0] ^ h;
}
const Op = enum { sadd, ssub, smul, sshift, sless, sdiv, smuldiv, add, sub, mul, shift, less, div64, div128, div256, muldiv, mulmod, checked_add, checked_sub, checked_mul, decimal, hex, ledger, evm, swap };
fn step(comptime T: type, comptime op: Op, x: T, b: T, d: T) T {
    const W = if (T == u128) u256 else u512;
    const bits = @bitSizeOf(T);
    switch (op) {
        .sadd, .ssub, .smul, .sshift, .sless, .sdiv, .smuldiv => {
            const S = if (T == u128) i128 else i256;
            const Wide = if (T == u128) i256 else i512;
            const left: S = @bitCast(x);
            const right: S = @bitCast(b);
            const result: S = switch (op) {
                .sadd => left +% right,
                .ssub => left -% right,
                .smul => left *% right,
                .sshift => left >> @truncate(b),
                .sless => if (left < right) -1 else 0,
                .sdiv => @divTrunc(left, right),
                .smuldiv => @intCast(@divTrunc(@as(Wide, left) * right, @as(S, @bitCast(d)))),
                else => unreachable,
            };
            return @bitCast(result);
        },
        .add => return x +% b,
        .sub => return x -% b,
        .mul => return x *% b,
        .shift => return x << @truncate(b),
        .less => return if (x < b) std.math.maxInt(T) else 0,
        .div64, .div128, .div256 => return x / b,
        .muldiv => return @truncate(@as(W, x) * b / d),
        .mulmod => return @truncate(@as(W, x) * b % d),
        .checked_add, .checked_sub, .checked_mul => {
            const r = switch (op) {
                .checked_add => @addWithOverflow(x >> 1, b),
                .checked_sub => @subWithOverflow(x | (@as(T, 1) << (bits - 1)), b),
                else => @mulWithOverflow(x >> (bits / 2), b),
            };
            if (r[1] != 0) @trap();
            return r[0];
        },
        .decimal, .hex => {
            const base = if (op == .decimal) 10 else 16;
            var buf: [80]u8 = undefined;
            const n = std.fmt.printInt(&buf, x, base, .lower, .{});
            return (std.fmt.parseUnsigned(T, buf[0..n], base) catch @trap()) +% n;
        },
        else => unreachable,
    }
}
fn run(comptime T: type, comptime chains: usize, op: Op, count: usize) void {
    var bank: [256][3]T = undefined;
    input(&bank);
    var state: [chains]T = @splat(0);
    switch (op) {
        .ledger => if (T == u128) {
            state[0] = ledger(&bank, count);
        } else unreachable,
        .swap => if (T == u256) {
            state[0] = swaps(&bank, count);
        } else unreachable,
        .evm => if (T == u256) {
            state[0] = evm(&bank, count);
        } else unreachable,
        inline else => |which| {
            var history: [chains]u64 = @splat(0);
            for (0..count) |_| {
                for (&bank, 0..) |r, i| {
                    const x = &state[i % chains];
                    x.* = step(T, which, x.* ^ r[0], r[1], r[2]);
                    history[i % chains] = trace(history[i % chains], x.*);
                }
            }
            for (&state, history) |*x, h| x.* ^= h;
        },
    }
    var h: u64 = 14695981039346656037;
    for (state) |x| {
        inline for (0..@bitSizeOf(T) / 64) |i| {
            h = (h ^ @as(u64, @truncate(x >> (64 * i)))) *% 1099511628211;
        }
    }
    _ = printf("%lu\n", h);
}
pub export fn main(argc: c_int, argv: [*][*:0]u8) c_int {
    if (argc != 5) return 2;
    const op = std.meta.stringToEnum(Op, std.mem.span(argv[1])) orelse return 2;
    const count = std.fmt.parseUnsigned(usize, std.mem.span(argv[4]), 10) catch return 2;
    if (argv[2][0] == '1') {
        if (argv[3][0] == '1') run(u128, 1, op, count) else run(u128, 4, op, count);
    } else {
        if (argv[3][0] == '1') run(u256, 1, op, count) else run(u256, 4, op, count);
    }
    return 0;
}

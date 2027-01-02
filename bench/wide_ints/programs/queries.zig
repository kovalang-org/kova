const std = @import("std");
const alloc = std.heap.smp_allocator;

fn asof(seed: u64, n: usize, ordered: bool) u128 {
    var times: std.ArrayList(u64) = .empty;
    defer times.deinit(alloc);
    for (0..4096) |i| times.append(alloc, seed + i * 13) catch @trap();
    var total: u128 = 0;
    var x = seed;
    for (0..n) |i| {
        x = x *% 6364136223846793005 +% 1;
        const t = seed + if (ordered) i % 53248 else (x >> 32) % 53248;
        var first: usize = 0;
        var last = times.items.len;
        while (first != last) {
            const pivot = (first + last) >> 1;
            if (t < times.items[pivot]) last = pivot else first = pivot + 1;
        }
        total += @as(u128, t) * times.items[first - 1];
    }
    return total;
}

fn mark(seed: u64, n: usize) i128 {
    var total: i128 = 0;
    var x = seed;
    for (0..n) |_| {
        const prev: u32 = @truncate(x);
        x = x *% 6364136223846793005 +% 1;
        const price: u32 = @truncate(x);
        const lots: i32 = @bitCast(@as(u32, @truncate(x >> 32)));
        total += (@as(i128, price) - prev) * lots;
    }
    return total;
}

extern fn puts(s: [*:0]const u8) c_int;
pub export fn main(argc: c_int, argv: [*][*:0]u8) c_int {
    if (argc != 4) return 2;
    const name = std.mem.span(argv[1]);
    const seed = std.fmt.parseInt(u64, std.mem.span(argv[2]), 10) catch return 2;
    const n = std.fmt.parseInt(usize, std.mem.span(argv[3]), 10) catch return 2;
    const ordered = std.mem.eql(u8, name, "ordered");
    const result: i129 = if (std.mem.eql(u8, name, "mark")) mark(seed, n) else if (ordered or std.mem.eql(u8, name, "asof")) asof(seed, n, ordered) else return 2;
    var buf: [48]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{d}", .{result}, 0) catch @trap();
    _ = puts(text.ptr);
    return 0;
}

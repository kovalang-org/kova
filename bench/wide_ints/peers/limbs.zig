const std = @import("std");
const Limb = struct { n: u64, q: u64, t: u64 };
const Limbs = std.ArrayList(Limb);
const alloc = std.heap.smp_allocator;
fn refine(xs: *Limbs, k: u16) void {
    const factor = 2 * @as(u128, k) + 1;
    var nc: u128 = 0;
    var qc: u128 = 0;
    var tc: u128 = 0;
    for (xs.items) |*x| {
        const n = x.n * factor + @as(u128, x.q) * (k - 1) + nc;
        const q = @as(u128, x.q) * k + qc;
        const t = x.t * factor + tc;
        x.* = .{ .n = @truncate(n), .q = @truncate(q), .t = @truncate(t) };
        nc = n >> 64;
        qc = q >> 64;
        tc = t >> 64;
    }
    if (nc | qc | tc != 0) xs.append(alloc, .{ .n = @truncate(nc), .q = @truncate(qc), .t = @truncate(tc) }) catch @trap();
}
fn atLeast(xs: []const Limb, with_q: bool, factor: u64) bool {
    var lc: u128 = 0;
    var rc: u128 = 0;
    var ge = true;
    for (xs) |x| {
        const lhs = x.n + lc + if (with_q) x.q else 0;
        const rhs = @as(u128, x.t) * factor + rc;
        const l: u64 = @truncate(lhs);
        const r: u64 = @truncate(rhs);
        if (l != r) ge = l > r;
        lc = lhs >> 64;
        rc = rhs >> 64;
    }
    return if (lc == rc) ge else lc > rc;
}
fn extract(xs: []const Limb) ?u64 {
    const hi = xs[xs.len - 1];
    var n = hi.n >> 4;
    var q = hi.q >> 4;
    var t = hi.t >> 4;
    if (hi.t < 65536) {
        n = hi.n;
        q = hi.q;
        t = hi.t;
        if (xs.len > 1) {
            const next = xs[xs.len - 2];
            n = n << 32 | next.n >> 32;
            q = q << 32 | next.q >> 32;
            t = t << 32 | next.t >> 32;
        }
    }
    var d = n / t;
    if (n >= d * (t + 1) and n + q + 2 <= (d + 1) * t) return d;
    if (n + 1 <= (d + 1) * t and n + q >= (d + 1) * (t + 1)) return null;
    while (!atLeast(xs, false, d)) d -= 1;
    return if (atLeast(xs, true, d + 1)) null else d;
}
fn emit(xs: *Limbs, digit: u64) void {
    var borrow: u128 = 0;
    var nc: u128 = 0;
    var qc: u128 = 0;
    for (xs.items) |*x| {
        const p = @as(u128, x.t) * digit + borrow;
        const sub: u64 = @truncate(p);
        const n = @as(u128, x.n -% sub) * 10 + nc;
        const q = @as(u128, x.q) * 10 + qc;
        borrow = (p >> 64) + @as(u128, @intFromBool(x.n < sub));
        x.n = @truncate(n);
        x.q = @truncate(q);
        nc = n >> 64;
        qc = q >> 64;
    }
    if (nc | qc != 0) xs.append(alloc, .{ .n = @truncate(nc), .q = @truncate(qc), .t = 0 }) catch @trap();
}
fn pidigits() u64 {
    var xs: Limbs = .empty;
    defer xs.deinit(alloc);
    xs.append(alloc, .{ .n = 3, .q = 1, .t = 1 }) catch @trap();
    var k: u16 = 0;
    var h: u64 = 14695981039346656037;
    for (0..5000) |_| {
        const d = while (true) {
            if (extract(xs.items)) |digit| break digit;
            k += 1;
            refine(&xs, k);
        };
        h = (h ^ d) *% 1099511628211;
        emit(&xs, d);
    }
    return h;
}
extern fn printf(fmt: [*:0]const u8, ...) c_int;
pub export fn main(argc: c_int, argv: [*][*:0]u8) c_int {
    if (argc != 2) return 2;
    if (std.mem.eql(u8, std.mem.span(argv[1]), "pidigits")) {
        _ = printf("%lu\n", pidigits());
    } else if (std.mem.eql(u8, std.mem.span(argv[1]), "mulhash")) {
        var x: u64 = 88172645463325252;
        var h: u64 = 0xa0761d6478bd642f;
        for (0..100000000) |_| {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            const product = @as(u128, h ^ 0xe7037ed1a0b428db) * x;
            h = @truncate(product ^ (product >> 64));
        }
        _ = printf("%lu %lu\n", x, h);
    } else return 2;
    return 0;
}

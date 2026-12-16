//! Check that the fragment loader borrows its bytes from the package store.
const std = @import("std");
const image = @import("../image/image.zig");
const Pool = @import("../core/constant.zig").Pool;
const cache = @import("../core/fragment_cache.zig");
const store = @import("../body_store.zig");

test "package blocks: loader borrows the exact fragment, pool and optional test digest" {
    const t = std.testing;
    const Key = store.Key;
    const root_a: Key = @splat(1);
    const first: Key = @splat(3);
    const second: Key = @splat(4);
    var f = try @import("../package_store.zig").TestFixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var pool: Pool = .{ .a = a, .pointer = @fromBackingInt(7) };
    const object = try pool.name(.{ .bytes = "0000000000000000data", .alignment = 8, .texts = &.{.{ .offset = 0, .bytes = "text" }} });
    const fragment: image.Fragment = .{
        .sections = &.{.{ .permissions = .read_only, .bytes = "payload", .alignment = .@"8" }},
        .symbols = &.{.{ .linkage = .{ .imported = object } }},
        .fixups = &.{.{ .section = 0, .offset = 0, .symbol = 0, .kind = pool.pointer, .addend = -3 }},
    };
    var buf: [512]u8 = undefined;
    var expected: std.Io.Writer = .fixed(&buf);
    const wire_len = try cache.encode(&expected, fragment, &pool);
    var digest: Key = undefined;
    std.crypto.hash.Blake3.hash(expected.buffered()[0..wire_len], &digest, .{});
    const pkg = f.package(.check);
    var w = pkg.begin(root_a, "m").?;
    var direct: std.Io.Writer = .fixed(w.reserve(.fragment, 0).?);
    _ = try cache.encode(&direct, fragment, &pool);
    try direct.writeAll(&digest);
    w.commit(first, direct.end);
    w.add(.fragment, second, expected.buffered());
    try t.expect(w.finish(a));
    const index = pkg.open(a, root_a).?.load(a, .fragment);
    for ([_]Key{ first, second }, 0..) |key, i| {
        var restored: Pool = .{ .a = a, .pointer = pool.pointer };
        const bytes = index.get(key).?;
        const hit = try cache.decode(a, bytes, &restored);
        const data = hit.fragment.sections[0].bytes;
        const at = std.mem.indexOf(u8, bytes, "payload").?;
        try t.expect(data.ptr == bytes[at..].ptr);
        try t.expectEqual(i == 0, hit.digest != null);
        if (hit.digest) |d| try t.expectEqualSlices(u8, &digest, d);
        var out: [512]u8 = undefined;
        var encoded: std.Io.Writer = .fixed(&out);
        try t.expectEqual(wire_len, try cache.encode(&encoded, hit.fragment, &restored));
        try t.expectEqualSlices(u8, expected.buffered(), encoded.buffered());
    }
}

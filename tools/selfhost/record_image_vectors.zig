//! Emit Kova test calls from the Zig image encoders, after a Zig round trip.
//! Run from a scratch directory with the repository's src/ linked as src/.
const std = @import("std");
const image = @import("src/image/image.zig");
const wire = @import("src/image/wire.zig");
const elf_names = @import("src/image/elf_names.zig");

const code: image.Range = .{ .section = 0, .size = 4 };
const fragments: []const image.Fragment = &.{
    .{
        .from_pack = true,
        .sections = &.{
            .{ .permissions = .code, .alignment = .@"16", .bytes = "\x90\xcc\xc3\x00" },
            .{ .permissions = .read_only, .alignment = .@"8", .bytes = "\x34\x12\x00\xff", .pc_table = true },
            .{ .permissions = .writable, .alignment = .@"32", .zero_fill = 0x1_0000_0040, .storage = .thread_local },
        },
        .symbols = &.{
            .{ .linkage = .{ .local = code }, .local_code = .{ .role = "body", .size = 4 } },
            .{ .linkage = .{ .exported = .{ .name = .init("C", "entry"), .range = code } } },
            .{ .storage = .thread_local, .linkage = .{ .global = .{ .name = .init("pkg::mod", "state"), .range = .{ .section = 2, .offset = 0x1_0000_0000, .size = 8 } } } },
            .{ .linkage = .{ .imported = .init("runtime", "kova_caller") } },
        },
        .fixups = &.{
            .{ .section = 0, .offset = 1, .symbol = 3, .kind = @fromBackingInt(0x1234), .addend = std.math.minInt(i64) },
            .{ .section = 1, .offset = 0, .symbol = 0, .kind = @fromBackingInt(39), .addend = -4 },
            .{ .section = 2, .offset = 0x1_0000_0008, .symbol = 2, .kind = @fromBackingInt(0xffff), .addend = std.math.maxInt(i64) },
        },
        .inlined_digests = &.{@splat(7)},
    },
    .{
        .sections = &.{.{ .permissions = .code, .bytes = "\xc3" }},
        .symbols = &.{.{ .linkage = .{ .local = .{ .section = 0, .size = 1 } } }},
    },
};
const input: image.Image = .{ .fragments = fragments, .entry = .{ .fragment = 0, .symbol = 1 } };
const real: wire.Test = .{ .seed = 77, .note = "/note", .capability = .{ .real = "/pkg/src" } };
const simulated: wire.Test = .{ .seed = std.math.maxInt(u64), .note = "/panic", .capability = .{ .simulated = .{ .testdata = "/pkg/src/testdata" } }, .backend = .threads };
const no_io: wire.Test = .{ .seed = 0, .note = null };
const requests: []const wire.Request = &.{
    .{ .image = input, .mode = .release, .checked_heap = true, .entry = .{ .program = .{ .status = .returned_u8, .backend = .threads, .argv = &.{ "package name", "", "one two" } } } },
    .{ .image = input, .mode = .dev, .entry = .{ .program = .{ .status = .zero, .argv = &.{} } } },
    .{ .image = input, .mode = .dev, .entry = .{ .test_case = .{ .parent = 42, .guard = 7, .launch = simulated } } },
    .{ .image = input, .mode = .dev, .entry = .{ .tests = .{ .parent = 9, .backend = .threads, .roots = &.{ .{ .fragment = 1, .symbol = 0 }, input.entry }, .sockets = &.{ 7, 5 } } } },
};
const forked: []const wire.ForkedTest = &.{
    .{ .root = 3, .launch = real }, .{ .root = 1, .launch = simulated }, .{ .root = 0, .launch = no_io },
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var buffer: [4096]u8 = undefined;
    var file = std.Io.File.Writer.initStreaming(.stdout(), init.io, &buffer);
    const w = &file.interface;
    var encoded: std.Io.Writer.Allocating = .init(a);
    var again: std.Io.Writer.Allocating = .init(a);
    try w.writeAll("// Recorded by tools/selfhost/record_image_vectors.zig.\n\ntest \"neutral fragment vectors recorded from Zig\" {\n");
    for (fragments, 0..) |f, i| {
        try wire.writeFragment(&encoded.writer, f);
        var reader: wire.Reader = .{ .rest = encoded.written() };
        const read = try reader.fragment(a);
        if (reader.rest.len != 0) return error.TrailingBytes;
        try wire.writeFragment(&again.writer, read);
        try record(w, &encoded, &again, "fragment", i);
    }
    try w.writeAll("}\n\ntest \"launch request vectors recorded from Zig\" {\n");
    for (requests, 0..) |req, i| {
        try wire.write(&encoded.writer, req);
        try wire.write(&again.writer, try wire.read(a, encoded.written()));
        try record(w, &encoded, &again, "request", i);
    }
    try w.writeAll("}\n\ntest \"forked test vectors recorded from Zig\" {\n");
    for (forked, 0..) |t, i| {
        try wire.writeForkedTest(&encoded.writer, t);
        try wire.writeForkedTest(&again.writer, try wire.readForkedTest(encoded.written()));
        try record(w, &encoded, &again, "forked", i);
    }
    try w.writeAll("}\n\ntest \"ELF display name vectors recorded from Zig\" {\n");
    const plain = "FS9:std::sortMS9:std::sort4:List4:sort";
    for ([_]image.Name{
        .init("C", "verbatim name"),
        .init("runtime", "kova_hash_seed"),
        .init("scope with space", "name with space"),
        .init("kova", plain),
        .init("kova", "FP3:pkg8:pkg::modN4:func"),
        .init("kova", "XP5:probe5:probe10:a bad read"),
        .init("kova", std.fmt.comptimePrint("I{d}:{s}1:B2:u8", .{ plain.len, plain })),
        .init("kova specialization", std.fmt.comptimePrint("{d}:{s}1:B2:u8", .{ plain.len, plain })),
        .init("kova closure", std.fmt.comptimePrint("C0:L1:D+{d}:{s}", .{ plain.len, plain })),
        .init("kova iterator private v1", std.fmt.comptimePrint("L2:D+{d}:{s}", .{ plain.len, plain })),
        .init("kova closure", "malformed"),
        .init("kova", "FA0:B?4:read"),
        .init("kova", "WS0:BB2:u84:emit"),
        .init("kova", "GA0:N4:emit"),
        .init("kova", "VA0:N4:emit"),
        .init("kova", "FA0:N99:bad length"),
        .init("kova", "FA-0:N+1_0:tenletters"),
    }) |name| {
        try elf_names.write(&encoded.writer, name);
        try w.print("    try check_elf(\"{s}\", \"{s}\", \"{s}\")\n", .{ name.scope, name.spelling, encoded.written() });
        encoded.clearRetainingCapacity();
    }
    try w.writeAll("}\n\ntest \"spelling hash vectors recorded from Zig\" {\n");
    const spelling = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-" ++ "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-";
    for ([_]usize{ 0, 1, 2, 3, 4, 7, 8, 15, 16, 17, 31, 32, 47, 48, 49, 95, 96, 97 }) |n| {
        try w.print("    check_hash({d}, 0x{x})\n", .{ n, image.Name.hashOf(spelling[0..n]) });
    }
    try w.writeAll("}\n");
    try w.flush();
}

fn record(w: *std.Io.Writer, encoded: *std.Io.Writer.Allocating, again: *std.Io.Writer.Allocating, kind: []const u8, i: usize) !void {
    if (!std.mem.eql(u8, encoded.written(), again.written())) return error.RoundTrip;
    try w.print("    try check_{s}({d}, \"{x}\")\n", .{ kind, i, encoded.written() });
    encoded.clearRetainingCapacity();
    again.clearRetainingCapacity();
}

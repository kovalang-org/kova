//! Record the cache decisions and opaque bytes used by the store replay tests.
//! Run with an empty, absolute fixture directory; see compiler/PORTING.md.
const std = @import("std");
const Io = std.Io;
const A = std.mem.Allocator;
const store = @import("store.zig");
const bodies = @import("body_store.zig");
const packages = @import("package_store.zig");
const image = @import("image/image.zig");
const fragment_cache = @import("core/fragment_cache.zig");
const Pool = @import("core/constant.zig").Pool;
const Key = store.Key;
const budget = 256 << 20;
const input = "fragment\x00bytes\xff";

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 2) return error.FixtureDirectoryRequired;
    try bodyRows(a, init.io, args[1]);
    try blobRows(a, init.io, args[1]);
    try packageRows(a, init.io, args[1]);
}

fn show(label: []const u8, bytes: ?[]const u8) void {
    if (bytes) |hit| std.debug.print("{s} hit {x}\n", .{ label, hit }) else std.debug.print("{s} miss\n", .{label});
}

fn bodyRead(db: *bodies.Store, key: Key, space: []u8, label: []const u8) void {
    var lens: [1]u32 = undefined;
    const got = db.read(&.{key}, space, &lens);
    show(label, if (got == 1 and lens[0] != bodies.miss) space[0..lens[0]] else null);
}

fn bodyRows(a: A, io: Io, root: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const path = try std.fs.path.join(a, &.{ root, "body" });
    try cwd.createDir(io, path, .default_dir);
    var space: [64]u8 = undefined;
    {
        var cold = bodies.Store.open(path, budget);
        defer cold.close();
        bodyRead(&cold, @splat(1), &space, "body cold");
        cold.stage(@splat(1), input);
        cold.stage(@splat(3), "");
        cold.flush();
    }
    {
        var warm = bodies.Store.open(path, budget);
        defer warm.close();
        bodyRead(&warm, @splat(1), &space, "body warm");
        bodyRead(&warm, @splat(3), &space, "body empty");
        bodyRead(&warm, @splat(2), &space, "body edit before");
        warm.stage(@splat(2), "edited");
        warm.stage(@splat(1), "not a replacement");
        warm.flush();
        bodyRead(&warm, @splat(2), &space, "body edit after");
        bodyRead(&warm, @splat(1), &space, "body unchanged");
        const guard_dir = try cwd.openDir(io, try std.fs.path.join(a, &.{ path, "v1" }), .{});
        defer guard_dir.close(io);
        try guard_dir.hardLink("write.lock", guard_dir, "alias", io, .{});
        {
            const guard = try guard_dir.openFile(io, "alias", .{ .lock = .exclusive });
            defer guard.close(io);
            warm.stage(@splat(6), "first attempt");
            warm.flush();
            bodyRead(&warm, @splat(6), &space, "body locked writer");
        }
        warm.stage(@splat(6), "retry");
        warm.flush();
        bodyRead(&warm, @splat(6), &space, "body retry");
        std.debug.print("body refused writes {d}\n", .{warm.lost()});
    }
    const filename = try std.fs.path.join(a, &.{ path, "v1/seg.1" });
    const contents = try cwd.readFileAlloc(io, filename, a, .limited(4096));
    const offset = std.mem.indexOf(u8, contents, input) orelse return error.MissingFixturePayload;
    const file = try cwd.openFile(io, filename, .{ .mode = .read_write });
    defer file.close(io);
    try file.writePositionalAll(io, "x", offset);
    var broken = bodies.Store.open(path, budget);
    defer broken.close();
    bodyRead(&broken, @splat(1), &space, "body corrupt");
    std.debug.print("body verification failures {d}\n", .{broken.stats().verify_failures});

    const small_path = try std.fs.path.join(a, &.{ root, "small" });
    try cwd.createDir(io, small_path, .default_dir);
    var tiny = bodies.Store.open(small_path, (1 << 20) - 1);
    defer tiny.close();
    std.debug.print("body below minimum enabled {}\n", .{tiny.handle != null});
    var small = bodies.Store.open(small_path, 1 << 20);
    defer small.close();
    const payload: [65536]u8 = @splat(42);
    var out: [payload.len]u8 = undefined;
    var lens: [1]u32 = undefined;
    small.stage(@splat(1), &payload);
    small.flush();
    for (4..24) |i| {
        small.stage(@splat(@intCast(i)), &payload);
        small.flush();
    }
    bodyRead(&small, @splat(1), &space, "body quota evicted");
    const answered = small.read(&.{@splat(23)}, &out, &lens);
    std.debug.print("body quota newest unchanged {}\n", .{answered == 1 and lens[0] == payload.len and std.mem.eql(u8, &out, &payload)});
}

fn blobRows(a: A, io: Io, root: []const u8) !void {
    const dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    const cap = 2 * ("KOVABLOB\x01".len + 32 + 4);
    const s: store.Store = .{ .dir = dir, .io = io, .shard_bytes = cap, .shard_entries = 2, .bounded_wait = true };
    const k1 = .{7} ++ @as([31]u8, @splat(1));
    const k2 = .{7} ++ @as([31]u8, @splat(2));
    const k3 = .{7} ++ @as([31]u8, @splat(3));
    const name = std.fmt.bytesToHex(k1, .lower);
    const path = name[0..2] ++ "/" ++ name[2..];
    show("blob cold", s.get(a, k1, 4));
    s.put(k1, "aaaa");
    s.put(k2, "bbbb");
    try Io.Clock.Duration.sleep(.{ .raw = .fromMilliseconds(20), .clock = .awake }, io);
    show("blob warm touched", s.get(a, k1, 4));
    s.put(k3, "cccc");
    show("blob quota evicted", s.get(a, k2, 4));
    show("blob quota kept", s.get(a, k1, 4));
    try dir.writeFile(io, .{ .sub_path = path, .data = "KOVABLOB\x01" });
    show("blob corrupt", s.get(a, k1, 4));
    s.put(k1, "aaaa");
    show("blob repaired", s.get(a, k1, 4));
    {
        const lock = try dir.openFile(io, "07/.lock", .{ .lock = .exclusive });
        defer lock.close(io);
        s.put(k1, "lost");
        show("blob locked reader", s.get(a, k1, 4));
    }
    show("blob refused writer left", s.get(a, k1, 4));
    try dir.deleteFile(io, path);
    try dir.createDir(io, path, .default_dir);
    s.put(k1, "lost");
    dir.access(io, "07/.writing", .{}) catch |e| std.debug.print("blob failed rename: sibling {s}\n", .{@errorName(e)});
    try dir.deleteDir(io, path);
    s.put(k1, "aaaa");
    show("blob retry", s.get(a, k1, 4));
}

fn packageRows(a: A, io: Io, root: []const u8) !void {
    const path = try std.fs.path.join(a, &.{ root, "package-body" });
    try Io.Dir.cwd().createDir(io, path, .default_dir);
    const dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var pool: Pool = .{ .a = a, .pointer = @fromBackingInt(7) };
    const object = try pool.name(.{ .bytes = "0000000000000000data", .alignment = 8, .texts = &.{.{ .offset = 0, .bytes = "text" }} });
    const fragment: image.Fragment = .{
        .sections = &.{.{ .permissions = .read_only, .bytes = "payload", .alignment = .@"8" }},
        .symbols = &.{.{ .linkage = .{ .imported = object } }},
        .fixups = &.{.{ .section = 0, .offset = 0, .symbol = 0, .kind = pool.pointer, .addend = -3 }},
    };
    var buf: [512]u8 = undefined;
    var expected: Io.Writer = .fixed(&buf);
    _ = try fragment_cache.encode(&expected, fragment, &pool);
    var digest: Key = undefined;
    std.crypto.hash.Blake3.hash(expected.buffered(), &digest, .{});
    std.debug.print("fragment {x}\ndigest {x}\n", .{ expected.buffered(), &digest });
    const heads: store.Store = .{ .dir = dir, .io = io };
    var db = bodies.Store.open(path, budget);
    defer db.close();
    const p = packages.Package.init(heads, &db, @splat(7), .image);
    const root_a: Key = @splat(1);
    const root_b: Key = @splat(2);
    const first: Key = @splat(3);
    const second: Key = @splat(4);
    const edit: Key = @splat(5);
    std.debug.print("package cold {}\n", .{p.open(a, root_a) != null});
    var w = p.begin(root_a, "m") orelse return error.NoWriter;
    const dest = w.reserve(.fragment, 0) orelse return error.NoReservation;
    var direct: Io.Writer = .fixed(dest);
    try direct.writeAll(expected.buffered());
    try direct.writeAll(&digest);
    w.commit(first, direct.end);
    w.add(.fragment, second, expected.buffered());
    if (!w.finish(a)) return error.NoPublication;
    db.close();
    db = bodies.Store.open(path, budget);
    const snapshot = p.open(a, root_a) orelse return error.NoSnapshot;
    const warm = snapshot.load(a, .fragment);
    show("package warm with digest", warm.get(first));
    show("package warm without digest", warm.get(second));
    show("package edit before", warm.get(edit));
    const inherited = try snapshot.blocks(a, &.{.fragment}) orelse return error.NoInheritance;
    var edited = p.begin(root_b, "new dictionary") orelse return error.NoWriter;
    edited.inherit(inherited);
    edited.add(.fragment, edit, "next image");
    if (!edited.finish(a)) return error.NoPublication;
    const latest = p.open(a, null) orelse return error.NoSnapshot;
    const carried = latest.load(a, .fragment);
    show("package edit after", carried.get(edit));
    show("package inherited unchanged", carried.get(first));
    var veto = p.begin(@splat(6), "rejected") orelse return error.NoWriter;
    veto.add(.metadata, first, "not published");
    db.stage(@splat(9), "one");
    db.stage(@splat(9), "two");
    std.debug.print("package lost batch published {}\n", .{veto.finish(a)});
    std.debug.print("package lost root visible {}\n", .{p.open(a, @splat(6)) != null});
    var tiny = p;
    tiny.heads.shard_bytes = 64;
    var refused = tiny.begin(@splat(6), "refused") orelse return error.NoWriter;
    refused.add(.metadata, first, "not enough directory space");
    std.debug.print("package over quota published {}\n", .{refused.finish(a)});
}

//! The system C link: kova's relocatable object, then the system C driver's link of it with
//! the runtime, the program's C and `std`'s C.
const std = @import("std");
const wire = @import("fixture_rows.zig");
const link_fixture = @import("link_fixture.zig");
const image = @import("../image/image.zig");
const system_cc = @import("../system_cc.zig");
const Namespace = @import("../c_namespace.zig").Namespace;
const Defining = @import("link_report.zig").Defining;
const std_c_slots = @import("../std_c_slots.zig");
const temp = @import("../host/temp.zig");
const A = std.mem.Allocator;
const Io = std.Io;
/// The object writer's options, the fragments (one image-wire run) and the C namespace's
/// renames, then the link's objects, its argv and the driver's result.
pub const ksx = wire.Format("KSX\x01", struct { request: Request, fragments: []const u8, aliases: Alias, objects: Object, argv: Arg, outcome: Outcome });

const Request = struct {
    target: @import("../target.zig").Target,
    sanitizer: @import("../cflags.zig").Sanitizer,
    checked_heap: bool,
    entry: system_cc.Entry,
};

/// A row of the C namespace's renames, as the object writer reads them.
const Alias = struct { name: []const u8, alias: []const u8 };

/// A link input read from the install or a cache, by what it is, never where it was.
const Object = struct {
    role: union(enum) {
        runtime,
        /// A source of `[c] sources`: its package (`name@version`, empty for the package
        /// built) and its path in that package.
        source: struct { package: []const u8, path: []const u8 },
        /// The side file of a `c.h`, by the header as messages name it.
        side: []const u8,
        /// `std`'s C of a module, by its directory under `std/`.
        std: []const u8,
        /// `std`'s C of every module, the install's one archive (macOS).
        std_archive,
    },
    bytes: []const u8,
};

/// A word of the driver's argv: as it was, or the place of a file the link reads or writes.
const Arg = union(enum) {
    word: []const u8,
    output,
    kova,
    object: u32,
};

/// The driver's result, each path of an `Arg` in its streams replaced by that argument's
/// token (`token`).
const Outcome = struct {
    exited: ?u8,
    stdout: []const u8,
    stderr: []const u8,
};

pub const Link = struct {
    request: Request,
    /// The laid fragments the object writer took.
    fragments: []const image.Fragment,
    ns: *const Namespace,
    object: []const u8,
    argv: []const []const u8,
    /// How many of `argv`'s first words name the driver.
    driver: usize,
    output: []const u8,
    kova: []const u8,
    runtime: []const u8,
    /// The program's C objects, sources then side files, each described by `defining`'s
    /// entry of the same index.
    package: []const []const u8,
    defining: []const Defining,
    std_objs: []const []const u8,
    std_calls: []const bool,
    std_archive: bool,
    linked: std.process.RunResult,
};

pub fn record(sink: *wire.Sink, link: Link) void {
    const index = sink.system;
    sink.system += 1;
    save(sink.*, index, link) catch |err| wire.failed(sink.*, "system.failed", err);
}

const Place = struct { path: []const u8, arg: Arg };

fn save(sink: wire.Sink, index: usize, link: Link) !void {
    var arena: std.heap.ArenaAllocator = .init(@import("../arena_backing.zig").allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = Io.Dir.cwd();
    var objects: std.ArrayList(Object) = .empty;
    var places: std.ArrayList(Place) = .empty;
    try places.appendSlice(a, &.{ .{ .path = link.output, .arg = .output }, .{ .path = link.kova, .arg = .kova } });
    const add = struct {
        fn add(ar: A, io: Io, os: *std.ArrayList(Object), ps: *std.ArrayList(Place), path: []const u8, role: @FieldType(Object, "role")) !void {
            try ps.append(ar, .{ .path = path, .arg = .{ .object = @intCast(os.items.len) } });
            try os.append(ar, .{ .role = role, .bytes = try Io.Dir.cwd().readFileAlloc(io, path, ar, .unlimited) });
        }
    }.add;
    try add(a, sink.io, &objects, &places, link.runtime, .runtime);
    if (link.defining.len < link.package.len) return error.UnknownObject;
    for (link.package, link.defining[0..link.package.len]) |path, d| try add(a, sink.io, &objects, &places, path, switch (d.by) {
        .source => |s| .{ .source = .{ .package = if (s.owner.dep) try std.fmt.allocPrint(a, "{s}@{s}", .{ s.owner.name, s.owner.version }) else "", .path = s.path } },
        .side => |h| .{ .side = h.shown },
        else => return error.UnknownObject,
    });
    if (link.std_archive) {
        // The install's one archive of every module's C.
        if (link.std_objs.len > 1) return error.UnknownObject;
        if (link.std_objs.len == 1) try add(a, sink.io, &objects, &places, link.std_objs[0], .std_archive);
    } else {
        var k: usize = 0;
        for (link.std_calls, std_c_slots.modules) |called, module| if (called) {
            if (k == link.std_objs.len) return error.UnknownObject;
            try add(a, sink.io, &objects, &places, link.std_objs[k], .{ .std = module });
            k += 1;
        };
        if (k != link.std_objs.len) return error.UnknownObject;
    }
    const args = try a.alloc(Arg, link.argv.len);
    for (link.argv, args, 0..) |word, *arg, i| arg.* = for (places.items) |p| {
        if (std.mem.eql(u8, p.path, word)) break p.arg;
    } else if (i >= link.driver and std.mem.indexOfScalar(u8, word, '/') != null)
        // A path no role names would tie the fixture to this machine's caches.
        return error.UnmappedPath
    else
        .{ .word = word };
    var aliases: std.ArrayList(Alias) = .empty;
    var it = link.ns.aliases.iterator();
    while (it.next()) |entry| try aliases.append(a, .{ .name = entry.key_ptr.*, .alias = entry.value_ptr.* });
    std.mem.sortUnstable(Alias, aliases.items, {}, struct {
        fn less(_: void, x: Alias, y: Alias) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.less);
    var e: wire.Encoder = .init(a, .{ .files = &.{} }, ksx.layout);
    try e.add(Request, &.{link.request});
    try e.add([]const u8, &.{try link_fixture.fragmentRun(a, link.fragments)});
    try e.add(Alias, aliases.items);
    try e.add(Object, objects.items);
    try e.add(Arg, args);
    try e.add(Outcome, &.{try outcome(a, link.linked, places.items)});
    try e.save(sink, try std.fmt.allocPrint(a, "system-{d}.ksx", .{index}));
    var dir = try cwd.openDir(sink.io, sink.dir, .{});
    defer dir.close(sink.io);
    try dir.writeFile(sink.io, .{ .sub_path = try std.fmt.allocPrint(a, "system-{d}.o", .{index}), .data = link.object });
}

fn token(a: A, arg: Arg) ![]const u8 {
    return switch (arg) {
        .word => unreachable,
        .output => "<output>",
        .kova => "<kova>",
        .object => |i| std.fmt.allocPrint(a, "<object {d}>", .{i}),
    };
}

fn outcome(a: A, linked: std.process.RunResult, places: []const Place) !Outcome {
    // The longest first, so a path that starts another doesn't split it.
    const sorted = try a.dupe(Place, places);
    std.mem.sortUnstable(Place, sorted, {}, struct {
        fn less(_: void, x: Place, y: Place) bool {
            return x.path.len > y.path.len;
        }
    }.less);
    var streams = [2][]const u8{ linked.stdout, linked.stderr };
    for (&streams) |*s| for (sorted) |p| {
        // A bare name, as a relative output's, is no place to find in a stream.
        if (std.mem.indexOfScalar(u8, p.path, '/') != null) s.* = try std.mem.replaceOwned(u8, a, s.*, p.path, try token(a, p.arg));
    };
    return .{ .exited = if (linked.term == .exited) linked.term.exited else null, .stdout = streams[0], .stderr = streams[1] };
}

/// Writes `dir/kova-code.o` from the recorded request, then reruns the recorded link in `dir`
/// with the recorded objects, its executable `dir/program` or `dir/product/name`; fails
/// where the driver's result differs from the recorded one. Apple's linker signs the
/// executable under its file name, so a replay that is to match the build's names it as
/// the build did, in a separate directory so the name cannot collide with a link input.
pub fn replay(a: A, io: Io, path: []const u8, dir: []const u8, name: ?[]const u8, err_out: *Io.Writer) !void {
    const cwd = Io.Dir.cwd();
    const bytes = try cwd.readFileAlloc(io, path, a, .limited(1024 * 1024 * 1024));
    var d = try wire.Decoder.open(a, bytes, ksx.layout);
    const req = try d.one(Request);
    const runs = try d.read([]const u8);
    const aliases = try d.read(Alias);
    const objects = try d.read(Object);
    const args = try d.read(Arg);
    const recorded = try d.one(Outcome);
    try d.end();
    if (runs.len != 1) return error.BadFixture;
    const fragments = try link_fixture.readFragments(a, runs[0]);
    var ns: Namespace = .{};
    for (aliases) |row| try ns.aliases.put(a, row.name, row.alias);
    var object: Io.Writer.Allocating = .init(a);
    try system_cc.writeObject(a, .{ .fragments = fragments }, req.target, &ns, req.sanitizer, &object.writer);
    const output = if (name) |n| output: {
        if (n.len == 0 or std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, "..") or !std.mem.eql(u8, std.fs.path.basename(n), n))
            return error.BadOutputName;
        const product = try std.fs.path.join(a, &.{ dir, "product" });
        try cwd.createDirPath(io, product);
        break :output try std.fs.path.join(a, &.{ product, n });
    } else output: {
        try cwd.createDirPath(io, dir);
        break :output try std.fs.path.join(a, &.{ dir, "program" });
    };
    var places: std.ArrayList(Place) = .empty;
    const kova = try std.fs.path.join(a, &.{ dir, "kova-code.o" });
    try cwd.writeFile(io, .{ .sub_path = kova, .data = object.written() });
    try places.appendSlice(a, &.{ .{ .path = output, .arg = .output }, .{ .path = kova, .arg = .kova } });
    for (objects, 0..) |o, i| {
        const at = try std.fmt.allocPrint(a, "{s}/object-{d}.o", .{ dir, i });
        try cwd.writeFile(io, .{ .sub_path = at, .data = o.bytes });
        try places.append(a, .{ .path = at, .arg = .{ .object = @intCast(i) } });
    }
    const argv = try a.alloc([]const u8, args.len);
    for (args, argv) |arg, *word| word.* = switch (arg) {
        .word => |w| w,
        .output => places.items[0].path,
        .kova => kova,
        .object => |i| if (i < objects.len) places.items[2 + i].path else return error.BadFixture,
    };
    const got = try outcome(a, try temp.run(a, io, .{ .argv = argv }), places.items);
    if (got.exited == recorded.exited and std.mem.eql(u8, got.stdout, recorded.stdout) and std.mem.eql(u8, got.stderr, recorded.stderr)) return;
    try err_out.print("recorded: exit {?d}\n{s}{s}\nreplayed: exit {?d}\n{s}{s}\n", .{ recorded.exited, recorded.stdout, recorded.stderr, got.exited, got.stdout, got.stderr });
    return error.LinkOutcomeDiffers;
}

//! Two lookups: a small discovery record names the last observed closure; the table
//! itself is content addressed. The rooted lookup stat-validates unchanged inputs;
//! a second lookup by root content can reuse the result in another checkout.
const std = @import("std");
const arena_backing = @import("arena_backing.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const header = @import("c_header.zig");
const Table = @import("c_header_table.zig").Table;
const Target = @import("target.zig").Target;
const cache = @import("store.zig");
const closure = @import("c_include_closure.zig");
const wire = @import("c_header_wire.zig");
const build = @import("cache_options").compiler;
const schema = "5";
const limit = cache.max_payload;

pub fn read(arena: Allocator, io: Io, env: *const std.process.Environ.Map, target: Target, path: []const u8, text: ?[]const u8, names: []const []const u8) !Table {
    const result = try readWithStatus(arena, io, env, target, path, text, names);
    if (env.get("KOVA_TRACE_C_HEADER")) |v| if (std.mem.eql(u8, v, "1")) {
        std.debug.print("c.h table {s}: {s}\n", .{ if (result.hit) "hit" else "miss (Aro)", path });
    };
    return result.table;
}

const Result = struct { table: Table, hit: bool = false };

fn readWithStatus(arena: Allocator, io: Io, env: *const std.process.Environ.Map, target: Target, path: []const u8, text: ?[]const u8, names: []const []const u8) !Result {
    var scratch: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const root = wire.rootOf(path);
    const store = if (std.fs.path.isAbsolute(path)) cache.Store.open(io, env) else null;
    const s = store orelse return .{ .table = try header.read(arena, io, env, target, path, text, names) };
    defer s.close();
    const context = Context.init(temp, io, env, target, path, names) catch
        return .{ .table = try header.read(arena, io, env, target, path, text, names) };
    const rooted = context.rooted(path, text);
    if (load(arena, temp, s, rooted, root, null, target)) |table| return .{ .table = table, .hit = true };

    // Only cold or relocated reads hash the primary header. Never use this estimate
    // to publish: the trace below supplies the digest of the bytes Aro actually read.
    if (context.portable and std.mem.eql(u8, std.fs.path.basename(path), "c.h")) {
        const digest = if (text) |t| hash(t) else fileDigest(io, path, null) catch null;
        if (digest) |d| if (load(arena, temp, s, context.portableKey(d, text != null), root, rooted, target)) |table| return .{ .table = table, .hit = true };
    }
    var encoded = try header.readEncoded(temp, .{ .env = env, .includes = context.includes }, target, path, text, names, .traced);
    defer encoded.deinit();
    const table = try wire.readFreshTable(arena, root, encoded.tableBytes(), target);
    if (table.errors.len == 0) save(s, context, rooted, path, text, root, temp, &encoded) catch {};
    return .{ .table = table };
}

const Context = struct {
    key: cache.Key,
    portable: bool,
    includes: []const []const u8,
    profile: wire.Profile,

    fn init(temp: Allocator, io: Io, env: *const std.process.Environ.Map, target: Target, path: []const u8, names: []const []const u8) !Context {
        const includes = try header.systemIncludes(temp, io, env, target);
        const profile = try header.inspect(temp, .{ .env = env, .includes = includes }, target, path);
        var key = cache.KeyBuilder.init(build, "C preprocessing", schema);
        key.add(profile.triple);
        if (profile.cpu) |c| {
            key.add(c.triple);
            key.add(c.features);
        }
        key.add("gnu11 -nostdinc");
        var portable = true;
        var relative = false;
        for ([_][]const u8{ "CPATH", "C_INCLUDE_PATH", "SOURCE_DATE_EPOCH" }, 0..) |name, i| {
            const value = env.get(name);
            key.add(if (value != null) "set" else "unset");
            if (value) |v| {
                key.add(v);
                if (i < 2) {
                    // Custom paths can refer into this checkout from outside it.
                    portable = false;
                    var it = std.mem.splitScalar(u8, v, ':');
                    while (it.next()) |part| if (!std.fs.path.isAbsolute(part)) {
                        relative = true;
                    };
                }
            }
        }
        if (relative) key.add(try std.process.currentPathAlloc(io, temp));
        for (profile.includes) |include| {
            key.add(include.path);
            key.add(if (include.present) "present" else "absent");
        }
        // Reader.renamed inserts aliases in probe order. Linker diagnostics can
        // observe that order, so reuse only the same sequence as the cold reader.
        for (names) |name| key.add(name);
        return .{
            .key = key.finish(),
            .portable = portable,
            .includes = includes,
            .profile = profile,
        };
    }

    fn rooted(c: Context, path: []const u8, text: ?[]const u8) cache.Key {
        var key = cache.KeyBuilder.init(build, "C rooted lookup", schema);
        key.add(&c.key);
        key.add(path);
        if (text) |t| key.add(t);
        return key.finish();
    }

    fn portableKey(c: Context, digest: cache.Key, embedded: bool) cache.Key {
        var key = cache.KeyBuilder.init(build, "C portable lookup", schema);
        key.add(&c.key);
        key.add(if (embedded) "embedded" else "file");
        key.add(&digest);
        return key.finish();
    }
};

const Observation = wire.Observation;
const fileDigest = closure.fileDigest;
const validate = closure.validate;
const Manifest = struct { table_key: cache.Key, observations: []Observation };

fn hash(bytes: []const u8) cache.Key {
    var digest: cache.Key = undefined;
    std.crypto.hash.Blake3.hash(bytes, &digest, .{});
    return digest;
}

fn load(arena: Allocator, temp: Allocator, s: cache.Store, key: cache.Key, root: []const u8, refresh: ?cache.Key, target: Target) ?Table {
    const bytes = s.get(temp, key, limit) orelse return null;
    var decoder = wire.Decoder.init(temp, bytes, root);
    const m = decoder.read(Manifest, 0) catch return null;
    if (decoder.rest.len != 0 or m.observations.len > wire.max_inputs) return null;
    if (!(validate(s.io, temp, root, m.observations, refresh != null) catch false)) return null;
    const blob = s.get(temp, m.table_key, limit) orelse return null;
    const table = wire.readTable(arena, root, blob, target) catch return null;
    if (refresh) |k| saveManifest(s, k, temp, root, m) catch {};
    return table;
}

fn save(s: cache.Store, c: Context, rooted_key: cache.Key, path: []const u8, text: ?[]const u8, root: []const u8, temp: Allocator, encoded: *const header.Encoded) !void {
    const bytes = encoded.tableBytes();
    if (bytes.len > limit) return;
    const receipt = try wire.readReceipt(temp, encoded.receiptBytes());
    const trace = receipt.trace orelse return;
    const observations = trace.observations;
    if (observations.len > wire.max_inputs or !c.profile.eql(receipt.profile)) return;
    const portable = c.portable and trace.portable;
    const primary = if (text) |t| hash(t) else digest: {
        const wanted = wire.Path.from(root, path);
        for (observations) |o| {
            if (wanted.local == o.path.local and std.mem.eql(u8, wanted.name, o.path.name)) {
                break :digest (o.source orelse return).digest orelse return;
            }
        }
        return;
    };
    var key = cache.KeyBuilder.init(build, "C declaration table", schema);
    key.add(&c.key);
    key.add(std.fs.path.basename(path));
    key.add(&primary);
    if (!portable) key.add(path);
    for (observations) |o| {
        key.add(if (o.path.local) "relative" else "absolute");
        key.add(o.path.name);
        if (o.source) |f| key.add(&(f.digest orelse return)) else key.add("");
    }
    if (!try validate(s.io, temp, root, observations, false)) return;
    const table_key = key.finish();
    const m: Manifest = .{ .table_key = table_key, .observations = observations };
    s.put(table_key, bytes);
    try saveManifest(s, rooted_key, temp, root, m);
    if (portable and std.mem.eql(u8, std.fs.path.basename(path), "c.h")) try saveManifest(s, c.portableKey(primary, text != null), temp, root, m);
}

fn saveManifest(s: cache.Store, key: cache.Key, temp: Allocator, root: []const u8, m: Manifest) !void {
    var encoder: wire.Encoder = .{ .a = temp, .root = root, .limit = limit };
    try encoder.write(Manifest, m, 0);
    s.put(key, encoder.bytes.items);
}

const testing = std.testing;
const host = @import("host/target.zig");
const host_target = host.target;

fn putFile(dir: Io.Dir, path: []const u8, data: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

test "warm C table, worktree relocation, nested edits and negative include dependencies" {
    const io = testing.io;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("XDG_CACHE_HOME", root);
    for ([_][]const u8{ "first", "second" }) |checkout| {
        const d = try tmp.dir.createDirPathOpen(io, checkout, .{});
        defer d.close(io);
        try d.createDirPath(io, "include");
        try putFile(d, "c.h", "#include \"include/nested.h\"\n#define OTHER 23\n");
        try putFile(d, "include/nested.h", "#if __has_include(\"optional.h\")\n#include \"optional.h\"\n#else\n#define NUMBER 17\n#endif\nstruct node { int value; };\n");
    }
    const first = try std.fs.path.join(a, &.{ root, "first/c.h" });
    const second = try std.fs.path.join(a, &.{ root, "second/c.h" });
    const names: []const []const u8 = &.{ "NUMBER", "OTHER" };
    {
        const s = cache.Store.open(io, &env).?;
        defer s.close();
        var context = try Context.init(a, io, &env, host_target, first, names);
        const rooted = context.rooted(first, null);
        var encoded = try header.readEncoded(a, .{ .env = &env, .includes = context.includes }, host_target, first, null, names, .traced);
        defer encoded.deinit();
        const receipt = try wire.readReceipt(a, encoded.receiptBytes());
        try testing.expect(context.profile.eql(receipt.profile) and receipt.trace != null);
        context.profile.triple = "different";
        try save(s, context, rooted, first, null, wire.rootOf(first), a, &encoded);
        try testing.expect(s.get(a, rooted, limit) == null);
    }
    const cold = try readWithStatus(a, io, &env, host_target, first, null, names);
    try testing.expect(!cold.hit);
    try testing.expectEqual(@as(i128, 17), cold.table.constants.get("NUMBER").?.value.int);
    const warm = try readWithStatus(a, io, &env, host_target, first, null, names);
    try testing.expect(warm.hit);
    const relocated = try readWithStatus(a, io, &env, host_target, second, null, names);
    try testing.expect(relocated.hit);
    const nested = try std.fs.path.join(a, &.{ root, "second/include/nested.h" });
    try testing.expectEqualStrings(nested, relocated.table.records.get("struct node").?.at.file);
    try testing.expectEqualStrings(nested, relocated.table.files[1]);
    try testing.expect((try readWithStatus(a, io, &env, host_target, second, null, names)).hit);

    try putFile(tmp.dir, "second/include/optional.h", "#define NUMBER 31\n");
    const added = try readWithStatus(a, io, &env, host_target, second, null, names);
    try testing.expect(!added.hit);
    try testing.expectEqual(@as(i128, 31), added.table.constants.get("NUMBER").?.value.int);
    try putFile(tmp.dir, "second/include/optional.h", "#define NUMBER 41\n");
    const changed = try readWithStatus(a, io, &env, host_target, second, null, names);
    try testing.expect(!changed.hit);
    try testing.expectEqual(@as(i128, 41), changed.table.constants.get("NUMBER").?.value.int);
    const new_probes = try readWithStatus(a, io, &env, host_target, second, null, &.{"OTHER"});
    try testing.expect(!new_probes.hit and !new_probes.table.constants.contains("NUMBER"));
}

test "C table search paths and preprocessing time are not stale" {
    const io = testing.io;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("XDG_CACHE_HOME", root);
    try tmp.dir.createDirPath(io, "earlier");
    try tmp.dir.createDirPath(io, "later");
    const earlier = try std.fs.path.join(a, &.{ root, "earlier" });
    const later = try std.fs.path.join(a, &.{ root, "later" });
    try env.put("CPATH", try std.fmt.allocPrint(a, "{s}:{s}", .{ earlier, later }));
    try putFile(tmp.dir, "later/item.h", "#define NUMBER 11\n");
    try putFile(tmp.dir, "c.h", "#include <item.h>\n#define DATE __DATE__\n");
    const path = try std.fs.path.join(a, &.{ root, "c.h" });
    const names: []const []const u8 = &.{ "NUMBER", "DATE" };
    try testing.expect(!(try readWithStatus(a, io, &env, host_target, path, null, names)).hit);
    try testing.expect(!(try readWithStatus(a, io, &env, host_target, path, null, names)).hit);
    try env.put("SOURCE_DATE_EPOCH", "0");
    const pinned = try readWithStatus(a, io, &env, host_target, path, null, names);
    try testing.expect(!pinned.hit);
    try testing.expectEqual(@as(i128, 11), pinned.table.constants.get("NUMBER").?.value.int);
    try testing.expect((try readWithStatus(a, io, &env, host_target, path, null, names)).hit);
    try putFile(tmp.dir, "earlier/item.h", "#define NUMBER 25\n");
    const shadowed = try readWithStatus(a, io, &env, host_target, path, null, names);
    try testing.expect(!shadowed.hit);
    try testing.expectEqual(@as(i128, 25), shadowed.table.constants.get("NUMBER").?.value.int);
    try env.put("CPATH", later);
    const env_changed = try readWithStatus(a, io, &env, host_target, path, null, names);
    try testing.expect(!env_changed.hit);
    try testing.expectEqual(@as(i128, 11), env_changed.table.constants.get("NUMBER").?.value.int);
}

test "a disk header never inherits an embedded header's stat-free primary" {
    const io = testing.io;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("XDG_CACHE_HOME", root);
    const text = "#define NUMBER 12\n";
    try putFile(tmp.dir, "c.h", text);
    const path = try std.fs.path.join(a, &.{ root, "c.h" });
    const names: []const []const u8 = &.{"NUMBER"};
    try testing.expect(!(try readWithStatus(a, io, &env, host_target, path, text, names)).hit);
    try testing.expect((try readWithStatus(a, io, &env, host_target, path, text, names)).hit);
    try testing.expect(!(try readWithStatus(a, io, &env, host_target, path, null, names)).hit);
    try testing.expect((try readWithStatus(a, io, &env, host_target, path, null, names)).hit);
    try putFile(tmp.dir, "c.h", "#define NUMBER 42\n");
    const changed = try readWithStatus(a, io, &env, host_target, path, null, names);
    try testing.expect(!changed.hit);
    try testing.expectEqual(@as(i128, 42), changed.table.constants.get("NUMBER").?.value.int);
}

test "include-next from a checkout is cached only at its original path" {
    const io = testing.io;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("XDG_CACHE_HOME", root);
    for ([_][]const u8{ "first", "second" }) |checkout| {
        const d = try tmp.dir.createDirPathOpen(io, checkout, .{});
        defer d.close(io);
        try putFile(d, "c.h", "#include \"nested.h\"\n");
        try putFile(d, "nested.h", "#if __has_include_next(<kova_nonexistent_header.h>)\n#define NUMBER 1\n#else\n#define NUMBER 2\n#endif\n");
        const path = try std.fs.path.join(a, &.{ root, checkout, "c.h" });
        const cold = try readWithStatus(a, io, &env, host_target, path, null, &.{"NUMBER"});
        try testing.expect(!cold.hit);
        try testing.expectEqual(@as(i128, 2), cold.table.constants.get("NUMBER").?.value.int);
        try testing.expect((try readWithStatus(a, io, &env, host_target, path, null, &.{"NUMBER"})).hit);
    }
}

test "C alias insertion order matches a cold read" {
    const io = testing.io;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("XDG_CACHE_HOME", root);
    try putFile(tmp.dir, "c.h", "int original(void);\n#define A original\n#define B original\n");
    const path = try std.fs.path.join(a, &.{ root, "c.h" });
    const first = try readWithStatus(a, io, &env, host_target, path, null, &.{ "A", "B" });
    const reversed = try readWithStatus(a, io, &env, host_target, path, null, &.{ "B", "A" });
    try testing.expectEqualStrings("A", first.table.functions.keys()[1]);
    try testing.expect(!reversed.hit);
    try testing.expectEqualStrings("B", reversed.table.functions.keys()[1]);
    const warm = try readWithStatus(a, io, &env, host_target, path, null, &.{ "B", "A" });
    try testing.expect(warm.hit);
    try testing.expectEqualStrings("B", warm.table.functions.keys()[1]);
}

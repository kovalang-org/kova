//! Two lookups: a small discovery record names the last observed closure; the table
//! itself is content addressed. The rooted lookup stat-validates unchanged inputs;
//! a second lookup by root content can reuse the result in another checkout.
const std = @import("std");
const arena_backing = @import("arena_backing.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const header = @import("c_header.zig");
const Target = @import("target.zig").Target;
const cache = @import("store.zig");
const closure = @import("c_include_closure.zig");
const wire = @import("c_header_wire.zig");
const build = @import("cache_options").compiler;
const schema = "4";
const limit = cache.max_payload;

pub fn read(arena: Allocator, io: Io, env: *const std.process.Environ.Map, target: Target, path: []const u8, text: ?[]const u8, names: []const []const u8) !header.Table {
    const result = try readWithStatus(arena, io, env, target, path, text, names);
    if (env.get("KOVA_TRACE_C_HEADER")) |v| if (std.mem.eql(u8, v, "1")) {
        std.debug.print("c.h table {s}: {s}\n", .{ if (result.hit) "hit" else "miss (Aro)", path });
    };
    return result.table;
}

const Result = struct { table: header.Table, hit: bool = false };

fn readWithStatus(arena: Allocator, io: Io, env: *const std.process.Environ.Map, target: Target, path: []const u8, text: ?[]const u8, names: []const []const u8) !Result {
    var scratch: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const root = std.fs.path.dirname(path) orelse ".";
    const ctx = if (std.fs.path.isAbsolute(path)) Context.init(temp, io, env, target, names) catch null else null;
    const store = if (ctx != null) cache.Store.open(io, env) else null;
    defer if (store) |s| s.close();
    const s = store orelse return .{ .table = try header.read(arena, io, env, target, path, text, names) };
    const context = ctx.?;
    const rooted = context.rooted(path, text);
    if (load(arena, temp, s, rooted, root, null, target)) |table| return .{ .table = table, .hit = true };

    // Only cold or relocated reads hash the primary header. Never use this estimate
    // to publish: the trace below supplies the digest of the bytes Aro actually read.
    if (context.portable and std.mem.eql(u8, std.fs.path.basename(path), "c.h")) {
        const digest = if (text) |t| hash(t) else fileDigest(io, path, null) catch null;
        if (digest) |d| if (load(arena, temp, s, context.portableKey(d, text != null), root, rooted, target)) |table| return .{ .table = table, .hit = true };
    }
    var trace: Trace = .{ .temp = temp, .root = root, .portable = context.portable };
    const table = try header.readTraced(arena, io, env, target, path, text, names, trace.callbacks());
    if (trace.valid and table.errors.len == 0) save(s, context, rooted, path, text, &trace, &table) catch {};
    return .{ .table = table };
}

const Context = struct {
    key: cache.Key,
    portable: bool,

    fn init(temp: Allocator, io: Io, env: *const std.process.Environ.Map, target: Target, names: []const []const u8) !?Context {
        const how: header.Read = try .of(temp, io, env, target);
        var key = cache.KeyBuilder.init(build, "C preprocessing", schema);
        key.add(how.triple);
        if (how.native) {
            // Aro reads for the host's own CPU (its driver's `native`).
            const cpu = try host.nativeCpu(io, temp);
            key.add(cpu.triple);
            key.add(cpu.features);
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
        for (how.includes) |dir| {
            key.add(dir);
            Io.Dir.cwd().access(io, dir, .{}) catch {
                key.add("absent");
                continue;
            };
            key.add("present");
        }
        // Reader.renamed inserts aliases in probe order. Linker diagnostics can
        // observe that order, so reuse only the same sequence as the cold reader.
        for (names) |name| key.add(name);
        return .{ .key = key.finish(), .portable = portable };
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

const Stamp = closure.Stamp;
const Source = closure.Source;
const Observation = closure.Observation;
const fileDigest = closure.fileDigest;
const validate = closure.validate;
const Manifest = struct { table_key: cache.Key, observations: []Observation };

const Trace = struct {
    temp: Allocator,
    root: []const u8,
    portable: bool,
    valid: bool = true,
    inputs: std.StringArrayHashMapUnmanaged(?Source) = .empty,

    fn callbacks(t: *Trace) header.InputTrace {
        return .{ .context = t, .file = file, .candidate = candidate, .include_next = includeNext, .missing = missing, .uncacheable = uncacheable };
    }

    fn self(ctx: *anyopaque) *Trace {
        return @ptrCast(@alignCast(ctx));
    }

    fn file(ctx: *anyopaque, path: []const u8, data: []const u8, before: ?Io.File.Stat, after: ?Io.File.Stat) void {
        const t = self(ctx);
        if (!t.valid) return;
        const a = Stamp.of(before orelse return uncacheable(ctx)) orelse return uncacheable(ctx);
        const b = Stamp.of(after orelse return uncacheable(ctx)) orelse return uncacheable(ctx);
        if (!std.meta.eql(a, b) or a.size != data.len) return uncacheable(ctx);
        t.add(path, .{ .stamp = a, .digest = hash(data) });
    }

    fn candidate(ctx: *anyopaque, path: []const u8, base: []const u8, included: []const u8, absolute: bool) void {
        const t = self(ctx);
        const local = wire.Path.isWithin(t.root, path);
        if ((absolute and local) or (!absolute and local != wire.Path.isWithin(t.root, base))) t.portable = false;
        if (!absolute and wire.Path.isWithin(t.root, base)) {
            var parts = std.mem.splitScalar(u8, included, '/');
            while (parts.next()) |p| if (std.mem.eql(u8, p, "..")) {
                t.portable = false;
                break;
            };
        }
    }

    fn includeNext(ctx: *anyopaque, includer: []const u8) void {
        const t = self(ctx);
        // The lookup can skip the whole search path without observing a candidate.
        // Its starting directory must not move relative to the fixed search path.
        if (wire.Path.isWithin(t.root, includer)) t.portable = false;
    }

    fn missing(ctx: *anyopaque, path: []const u8, err: anyerror) void {
        const t = self(ctx);
        if (err != error.FileNotFound) return uncacheable(ctx);
        t.add(path, null);
    }

    fn add(t: *Trace, path: []const u8, source: ?Source) void {
        if (!t.valid) return;
        if (t.inputs.get(path)) |old| {
            if (!std.meta.eql(old, source)) t.valid = false;
            return;
        }
        // Limit indexing memory even for unusually large search paths/closures.
        if (t.inputs.count() >= closure.max_inputs) {
            t.valid = false;
            return;
        }
        const copied = t.temp.dupe(u8, path) catch {
            t.valid = false;
            return;
        };
        t.inputs.put(t.temp, copied, source) catch {
            t.valid = false;
        };
    }

    fn uncacheable(ctx: *anyopaque) void {
        self(ctx).valid = false;
    }
};

fn hash(bytes: []const u8) cache.Key {
    var digest: cache.Key = undefined;
    std.crypto.hash.Blake3.hash(bytes, &digest, .{});
    return digest;
}

fn load(arena: Allocator, temp: Allocator, s: cache.Store, key: cache.Key, root: []const u8, refresh: ?cache.Key, target: Target) ?header.Table {
    const bytes = s.get(temp, key, limit) orelse return null;
    var decoder = wire.Decoder.init(temp, bytes, root);
    const m = decoder.read(Manifest, 0) catch return null;
    if (decoder.rest.len != 0 or m.observations.len > closure.max_inputs) return null;
    if (!(validate(s.io, temp, root, m.observations, refresh != null) catch false)) return null;
    const blob = s.get(temp, m.table_key, limit) orelse return null;
    const table = wire.readTable(arena, root, blob, target) catch return null;
    if (refresh) |k| saveManifest(s, k, temp, root, m) catch {};
    return table;
}

fn save(s: cache.Store, c: Context, rooted_key: cache.Key, path: []const u8, text: ?[]const u8, trace: *Trace, table: *const header.Table) !void {
    const primary = if (text) |t| hash(t) else if (trace.inputs.get(path) orelse return) |f| f.digest orelse return else return;
    var key = cache.KeyBuilder.init(build, "C declaration table", schema);
    key.add(&c.key);
    key.add(std.fs.path.basename(path));
    key.add(&primary);
    if (!trace.portable) key.add(path);
    const observations = try trace.temp.alloc(Observation, trace.inputs.count());
    for (trace.inputs.keys(), trace.inputs.values(), observations) |name, source, *o| {
        const tagged = wire.Path.from(trace.root, name);
        o.* = .{ .path = tagged, .source = source };
        key.add(if (tagged.local) "relative" else "absolute");
        key.add(tagged.name);
        if (source) |f| key.add(&(f.digest orelse return)) else key.add("");
    }
    if (!try validate(s.io, trace.temp, trace.root, observations, false)) return;
    const table_key = key.finish();
    const encoded = try wire.writeTable(trace.temp, trace.root, table);
    const m: Manifest = .{ .table_key = table_key, .observations = observations };
    s.put(table_key, encoded);
    try saveManifest(s, rooted_key, trace.temp, trace.root, m);
    if (trace.portable and std.mem.eql(u8, std.fs.path.basename(path), "c.h")) try saveManifest(s, c.portableKey(primary, text != null), trace.temp, trace.root, m);
}

fn saveManifest(s: cache.Store, key: cache.Key, temp: Allocator, root: []const u8, m: Manifest) !void {
    var encoder: wire.Encoder = .{ .a = temp, .root = root };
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

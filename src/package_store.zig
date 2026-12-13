//! A package directory in store-v1 names immutable kstash blocks. Only the
//! directory needs a read/modify/write lock. A result is addressed by its
//! complete input key, never by its position in a build or patch.
const std = @import("std");
const A = std.mem.Allocator;
const store = @import("store.zig");
const bodies = @import("body_store.zig");
const Key = store.Key;
const Id = [16]u8;

/// Check summaries differ from image summaries. Image forms share a world:
/// a fragment's key names its form.
pub const Form = enum { check, image };
pub const Kind = enum(u8) { summary, fragment, metadata };
const manifest_tag = 255;
const framing = @sizeOf(Key) + 4;
pub const max_record = bodies.max_value - framing;

// Two recent worlds. Keep a cold fill and a rolling window of patches per
// world. Evict whole old patches instead of ever rewriting live payloads.
const max_manifest = 8 << 20;
const max_bytes = 32 << 20;
const max_blocks = 64;
const max_records = 65536;
const max_head = 2 * (@sizeOf(Header) + 2 * max_blocks * @sizeOf(Block) + max_blocks * @sizeOf(Inherited));

// Machine-local format, bound to the compiler. Only integers and byte arrays,
// with no padding or invalid bit patterns. The manifest is one generation;
// all but its last part are full. Result blocks can disappear independently.
const Header = extern struct {
    root: Key,
    dictionary: Id,
    generation: Id,
    size: u32 align(1),
    patches: u8,
    base: u8,
    inherited: u8,
};

const Block = extern struct {
    generation: Id,
    part: u8,
    kind: u8,
    size: u32 align(1),
    records: u32 align(1),
};

/// Another world's block, still read under that world's key: a new world
/// takes over results that need no rewriting instead of copying them.
pub const Inherited = extern struct {
    root: Key,
    dictionary: Id,
    size: u32 align(1),
    block: Block,

    fn origin(i: Inherited) Header {
        return .{ .root = i.root, .dictionary = i.dictionary, .generation = undefined, .size = i.size, .patches = 0, .base = 0, .inherited = 0 };
    }
};

const Limits = struct {
    bytes: usize = 0,
    records: usize = 0,

    fn include(l: *Limits, b: Block) bool {
        l.bytes += b.size;
        l.records += b.records;
        return l.bytes <= max_bytes and l.records <= max_records;
    }
};

const World = struct {
    header: Header,
    patches: []const Block,
    base: []const Block,
    inherited: []align(1) const Inherited,

    fn take(data: *[]const u8) ?World {
        if (data.len < @sizeOf(Header)) return null;
        const h = std.mem.bytesToValue(Header, data.*[0..@sizeOf(Header)]);
        if (h.size > max_manifest or h.patches > max_blocks or h.base > max_blocks or h.inherited > max_blocks) return null;
        const own = @sizeOf(Header) + (@as(usize, h.patches) + h.base) * @sizeOf(Block);
        const end = own + @as(usize, h.inherited) * @sizeOf(Inherited);
        if (end > data.len) return null;
        const refs = std.mem.bytesAsSlice(Block, data.*[@sizeOf(Header)..own]);
        const w: World = .{ .header = h, .patches = refs[0..h.patches], .base = refs[h.patches..], .inherited = std.mem.bytesAsSlice(Inherited, data.*[own..end]) };
        for ([_][]const Block{ w.patches, w.base }) |group| {
            var limits: Limits = .{};
            for (group) |b| if (!valid(b, &limits)) return null;
        }
        var limits: Limits = .{};
        for (w.inherited) |i| if (!valid(i.block, &limits) or i.size > max_manifest) return null;
        data.* = data.*[end..];
        return w;
    }

    fn valid(b: Block, limits: *Limits) bool {
        return b.kind <= @backingInt(Kind.metadata) and b.size <= bodies.max_value and
            b.records != 0 and b.records <= b.size / framing and limits.include(b);
    }
};

pub const Package = struct {
    heads: store.Store,
    db: *bodies.Store,
    head: Key,

    /// `hint` is checkout-independent. A hint collision cannot authorize a hit.
    pub fn init(heads: store.Store, db: *bodies.Store, hint: Key, form: Form) Package {
        var key = store.KeyBuilder.init(@import("cache_options").compiler, "package directory", "1");
        key.add(&hint);
        key.add(@tagName(form));
        var bounded = heads;
        bounded.bounded_wait = true;
        return .{ .heads = bounded, .db = db, .head = key.finish() };
    }

    /// Null root asks for the latest candidate, not permission to reuse it.
    /// The caller validates the manifest before looking up individual records.
    pub fn open(p: Package, arena: A, root: ?Key) ?Snapshot {
        if (p.db.handle == null) return null;
        var rest = p.heads.get(arena, p.head, max_head) orelse return null;
        for (0..2) |_| {
            const w = World.take(&rest) orelse return null;
            const h = w.header;
            if (root) |r| if (!std.mem.eql(u8, &h.root, &r)) continue;
            const data = arena.alloc(u8, h.size) catch return null;
            var i: u8 = 0;
            var remaining = data;
            while (remaining.len != 0) : (i += 1) {
                const part = remaining[0..@min(remaining.len, bodies.max_value)];
                remaining = remaining[part.len..];
                const key = p.blockKey(h, manifestPart(h, i, part.len));
                var lens: [1]u32 = undefined;
                if (p.db.read(&.{key}, part, &lens) != 1 or lens[0] != part.len) return null;
            }
            return .{ .package = p, .world = w, .manifest = data, .root = h.root };
        }
        return null;
    }

    // kstash verifies the whole key and its checksum over key + value. Bind
    // even the framing to it, without hashing a second copy of the payload.
    fn blockKey(p: Package, h: Header, b: Block) Key {
        var key = bodies.KeyBuilder.init(p.head, "package block", "1");
        key.add(&h.root);
        key.add(&h.dictionary);
        key.add(std.mem.asBytes(&h.size));
        key.add(std.mem.asBytes(&b));
        return key.finish();
    }

    /// Begin only after checking late eligibility. Until finish, the writer
    /// has exclusive use of this build's staging buffer. An abandoned writer
    /// can leave unreachable blocks, never a published result.
    pub fn begin(p: Package, root: Key, manifest: []const u8) ?Writer {
        if (manifest.len > max_manifest or p.db.handle == null) return null;
        var hash = store.BodyHash.init(.{});
        hash.update(manifest);
        var w = Writer.start(p, .{
            .root = root,
            .generation = undefined,
            .dictionary = hash.digest(),
            .size = @intCast(manifest.len),
            .patches = 0,
            .base = 0,
            .inherited = 0,
        });
        w.header.generation = w.generation;
        var parts = std.mem.window(u8, manifest, bodies.max_value, bodies.max_value);
        var i: u8 = 0;
        while (parts.next()) |part| : (i += 1) {
            p.db.stage(p.blockKey(w.header, manifestPart(w.header, i, part.len)), part);
        }
        w.parts = i;
        return w;
    }
};

fn manifestPart(h: Header, i: u8, len: usize) Block {
    return .{ .generation = h.generation, .kind = manifest_tag, .part = i, .size = @intCast(len), .records = 0 };
}

pub const Snapshot = struct {
    package: Package,
    world: World,
    root: Key,
    manifest: []const u8,

    /// Preserve the exact dictionary and its immutable parts. Body-specific
    /// metadata, like summaries and code, belongs in keyed patch records.
    pub fn patch(s: Snapshot) Writer {
        return Writer.start(s.package, s.world.header);
    }

    /// The index and the bytes it points to live in arena. No individual
    /// kstash probes, reassembly, or second copy for the loader to borrow.
    /// Every block of the kinds this world reads, as another world inherits
    /// them; null past the bounds of one set.
    pub fn blocks(s: Snapshot, arena: A, kinds: []const Kind) !?[]const Inherited {
        var out: std.ArrayList(Inherited) = .empty;
        const h = s.world.header;
        var limits: Limits = .{};
        for (kinds) |kind| {
            for ([_][]const Block{ s.world.patches, s.world.base }) |group| for (group) |b| {
                if (b.kind == @backingInt(kind)) try out.append(arena, .{ .root = h.root, .dictionary = h.dictionary, .size = h.size, .block = b });
            };
            for (s.world.inherited) |i| if (i.block.kind == @backingInt(kind)) try out.append(arena, i);
        }
        if (out.items.len > max_blocks) return null;
        for (out.items) |i| if (!limits.include(i.block)) return null;
        return out.items;
    }

    pub fn load(s: Snapshot, arena: A, kind: Kind) Index {
        var keys: [3 * max_blocks]Key = undefined;
        var refs: [keys.len]Block = undefined;
        var n: usize = 0;
        var bytes: usize = 0;
        var count: u32 = 0;
        for ([_][]const Block{ s.world.patches, s.world.base }) |group| {
            for (group) |b| {
                if (b.kind != @backingInt(kind)) continue;
                keys[n] = s.package.blockKey(s.world.header, b);
                refs[n] = b;
                n += 1;
                bytes += b.size;
                count += b.records;
            }
        }
        for (s.world.inherited) |i| {
            if (i.block.kind != @backingInt(kind)) continue;
            keys[n] = s.package.blockKey(i.origin(), i.block);
            refs[n] = i.block;
            n += 1;
            bytes += i.block.size;
            count += i.block.records;
        }
        if (n == 0) return .empty;
        var out = arena.alloc(u8, bytes) catch return .empty;
        var lens: [keys.len]u32 = undefined;
        const got = s.package.db.read(keys[0..n], out, lens[0..n]);
        var index: Index = .empty;
        index.ensureTotalCapacity(arena, count) catch return .empty;
        for (refs[0..got], lens[0..got]) |b, len| {
            if (len == bodies.miss) continue;
            defer out = out[len..];
            if (len != b.size) continue;
            if (!indexBlock(&index, b.records, out[0..len])) return .empty;
        }
        return index;
    }
};

pub const Index = std.AutoHashMapUnmanaged(Key, []const u8);

fn indexBlock(index: *Index, count: u32, bytes: []const u8) bool {
    var rest = bytes;
    for (0..count) |_| {
        if (rest.len < framing) return false;
        const key = rest[0..32].*;
        const len = std.mem.readInt(u32, rest[32..framing], .little);
        rest = rest[framing..];
        if (len > rest.len) return false;
        // Newest first. Several builds can publish the same exact key.
        const slot = index.getOrPutAssumeCapacity(key);
        if (!slot.found_existing) slot.value_ptr.* = rest[0..len];
        rest = rest[len..];
    }
    return rest.len == 0;
}

pub const Writer = struct {
    package: Package,
    header: Header,
    generation: Id,
    parts: usize = 0,
    /// The store's lost records when this writer began (`bodies.Store.lost`).
    lost: u64,
    refs: [max_blocks]Block = undefined,
    n: usize = 0,
    inherited: []const Inherited = &.{},
    limits: Limits = .{},
    block: ?[]u8 = null,
    kind: Kind = undefined,
    used: usize = 0,
    records: u32 = 0,

    fn start(p: Package, h: Header) Writer {
        var generation: Id = undefined;
        p.heads.io.random(&generation);
        return .{ .package = p, .header = h, .generation = generation, .lost = p.db.lost() };
    }

    fn seal(w: *Writer) void {
        if (w.package.db.holder) |h| if (h.context == @as(*anyopaque, w)) {
            w.package.db.holder = null;
        };
        defer w.block = null;
        if (w.used == 0) return;
        const b: Block = .{ .generation = w.generation, .part = @intCast(w.n), .kind = @backingInt(w.kind), .size = @intCast(w.used), .records = w.records };
        w.refs[w.n] = b;
        w.n += 1;
        w.package.db.commit(w.package.blockKey(w.header, b), w.used);
        w.used = 0;
        w.records = 0;
    }

    /// Encode straight into a block. For an unknown length, try minimum 0,
    /// then retry with max_record if the remaining space wasn't enough.
    pub fn reserve(w: *Writer, kind: Kind, minimum: usize) ?[]u8 {
        if (minimum > max_record or w.limits.records == max_records or
            max_bytes - w.limits.bytes < framing + minimum) return null;
        if (w.used != 0 and (w.kind != kind or bodies.max_value - w.used < framing + minimum)) w.seal();
        if (w.n == max_blocks) return null;
        // Anything else that uses the store's batch seals this block first.
        if (w.block == null) w.block = w.package.db.hold(.{ .context = w, .seal = sealHeld }) orelse return null;
        w.kind = kind;
        const space = w.block.?[w.used + framing ..];
        return space[0..@min(space.len, max_bytes - w.limits.bytes - framing)];
    }

    fn sealHeld(context: *anyopaque) void {
        const w: *Writer = @ptrCast(@alignCast(context));
        w.seal();
    }

    pub fn commit(w: *Writer, key: Key, len: usize) void {
        const dest = w.block.?[w.used..];
        std.debug.assert(len + framing <= dest.len and w.limits.bytes + framing + len <= max_bytes);
        dest[0..32].* = key;
        std.mem.writeInt(u32, dest[32..framing], @intCast(len), .little);
        w.used += framing + len;
        w.records += 1;
        w.limits.bytes += framing + len;
        w.limits.records += 1;
    }

    /// A new world reads these blocks of another world (`Snapshot.blocks`) as its own.
    pub fn inherit(w: *Writer, from: []const Inherited) void {
        std.debug.assert(w.header.patches == 0 and w.header.base == 0 and from.len <= max_blocks);
        w.inherited = from;
    }

    pub fn add(w: *Writer, kind: Kind, key: Key, bytes: []const u8) void {
        const dest = w.reserve(kind, bytes.len) orelse return;
        @memcpy(dest[0..bytes.len], bytes);
        w.commit(key, bytes.len);
    }

    /// Nothing but the small directory merge runs under the shard lock. True
    /// when the directory names the blocks. Either lock's bounded wait can
    /// expire behind a stalled publisher: then nothing is published.
    pub fn finish(w: *Writer, arena: A) bool {
        w.seal();
        w.package.db.flush();
        // Every block and manifest part must be stored before the directory names them.
        if ((w.n == 0 and w.inherited.len == 0) or w.package.db.lost() != w.lost) return false;
        const bytes = arena.alloc(u8, max_head) catch return false;
        return w.package.heads.update(arena, w.package.head, max_head, Merge{ .writer = w, .out = bytes }, Merge.run);
    }
};

const Merge = struct {
    writer: *const Writer,
    out: []u8,

    fn run(m: Merge, stored: []const u8) ?[]const u8 {
        const w = m.writer;
        var rest = stored;
        var other: []const u8 = "";
        var same: ?World = null;
        for (0..2) |_| {
            const before = rest;
            const old = World.take(&rest) orelse break;
            if (std.mem.eql(u8, &old.header.root, &w.header.root)) {
                if (std.mem.eql(u8, &old.header.dictionary, &w.header.dictionary)) same = old;
            } else if (other.len == 0) other = before[0 .. before.len - rest.len];
        }
        var h = w.header;
        var out: std.Io.Writer = .fixed(m.out);
        out.end = @sizeOf(Header);
        out.writeAll(std.mem.sliceAsBytes(w.refs[0..w.n])) catch unreachable;
        if (same) |old| {
            // A patch based on an older read must not replace a concurrent
            // refresh of the same manifest with possibly evicted parts.
            if (w.parts == 0) h = old.header;
            var limits = w.limits;
            var n = w.n;
            for (old.patches) |b| {
                if (n == max_blocks or !limits.include(b)) break;
                out.writeAll(std.mem.asBytes(&b)) catch unreachable;
                n += 1;
            }
            h.patches = @intCast(n);
            h.base = @intCast(old.base.len);
            // A concurrent fill of the same world keeps whichever inheritance it has.
            const inherited = if (old.inherited.len != 0) old.inherited else w.inherited;
            h.inherited = @intCast(inherited.len);
            out.writeAll(std.mem.sliceAsBytes(old.base)) catch unreachable;
            out.writeAll(std.mem.sliceAsBytes(inherited)) catch unreachable;
        } else {
            h.patches = 0;
            h.base = @intCast(w.n);
            h.inherited = @intCast(w.inherited.len);
            out.writeAll(std.mem.sliceAsBytes(w.inherited)) catch unreachable;
        }
        m.out[0..@sizeOf(Header)].* = std.mem.asBytes(&h).*;
        out.writeAll(other) catch unreachable;
        return out.buffered();
    }
};

const t = std.testing;
const Fixture = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    path: []const u8,
    db: bodies.Store,

    fn init() !Fixture {
        var tmp = t.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(t.allocator);
        errdefer arena.deinit();
        try tmp.dir.createDir(t.io, "bodies", .default_dir);
        const path = try tmp.dir.realPathFileAlloc(t.io, "bodies", arena.allocator());
        const db = bodies.Store.open(path, 256 << 20);
        if (!@import("cache_options").body_store) return error.SkipZigTest;
        try t.expect(db.handle != null);
        return .{ .tmp = tmp, .arena = arena, .path = path, .db = db };
    }

    fn deinit(f: *Fixture) void {
        f.db.close();
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn package(f: *Fixture, form: Form) Package {
        return Package.init(.{ .dir = f.tmp.dir, .io = t.io }, &f.db, @splat(7), form);
    }
};

const root_a: Key = @splat(1);
const root_b: Key = @splat(2);
const first: Key = @splat(3);
const second: Key = @splat(4);

test "package blocks: reopen by package, world and form, independent exact keys and late veto" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const pkg = f.package(.image);
    var w = pkg.begin(root_a, "dictionary").?;
    w.add(.summary, first, "summary");
    w.add(.fragment, second, "fragment");
    try t.expect(w.finish(a));
    f.db.close();
    f.db = bodies.Store.open(f.path, 256 << 20);
    const other = f.package(.image);
    try t.expect(f.package(.check).open(a, root_a) == null);
    try t.expect(other.open(a, root_b) == null);
    try t.expect(Package.init(pkg.heads, &f.db, first, .image).open(a, root_a) == null);
    const snapshot = other.open(a, root_a).?;
    try t.expectEqualStrings("dictionary", snapshot.manifest);
    try t.expectEqualStrings("summary", snapshot.load(a, .summary).get(first).?);
    try t.expect(snapshot.load(a, .fragment).get(first) == null);
    try t.expect(snapshot.load(a, .summary).get(second) == null);
    var veto = snapshot.patch();
    veto.add(.fragment, first, "not published");
    // No finish: even if the blocks have made it to disk they are unreachable.
    veto.seal();
    const before = f.db.stats();
    var patch = snapshot.patch();
    patch.add(.summary, second, "edit");
    try t.expect(patch.finish(a));
    const after = f.db.stats();
    try t.expectEqual(1, after.written - before.written);
    try t.expect(after.bytes_written - before.bytes_written < 256);
    const updated = other.open(a, root_a).?;
    const summaries = updated.load(a, .summary);
    try t.expectEqualStrings("summary", summaries.get(first).?);
    try t.expectEqualStrings("edit", summaries.get(second).?);
    try t.expect(updated.load(a, .fragment).get(first) == null);
    try t.expectEqualStrings("fragment", updated.load(a, .fragment).get(second).?);
}

test "package blocks: records staged and flushed while a block is open" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const pkg = f.package(.image);
    // A build of several programs keeps one world's block open while the
    // next check stages its span records and a stats read flushes the batch.
    var w = pkg.begin(root_a, "dictionary").?;
    w.add(.summary, first, "summary");
    f.db.stage(root_b, "span entry");
    _ = f.db.stats();
    w.add(.summary, second, "two");
    w.add(.fragment, first, "fragment");
    f.db.stage(@splat(9), "another");
    try t.expect(w.finish(a));
    const s = pkg.open(a, root_a).?;
    const summaries = s.load(a, .summary);
    try t.expectEqualStrings("summary", summaries.get(first).?);
    try t.expectEqualStrings("two", summaries.get(second).?);
    try t.expectEqualStrings("fragment", s.load(a, .fragment).get(first).?);
    var out: [64]u8 = undefined;
    var lens: [2]u32 = undefined;
    try t.expectEqual(2, f.db.read(&.{ root_b, @splat(9) }, &out, &lens));
    try t.expectEqualStrings("span entry", out[0..lens[0]]);
    try t.expectEqualStrings("another", out[lens[0]..][0..lens[1]]);

    // A record the store drops while a world is open (here a key repeated in
    // one batch) leaves that world unnamed: a later miss, never a partial world.
    var lost = pkg.begin(root_b, "dictionary").?;
    lost.add(.summary, first, "summary");
    f.db.stage(@splat(7), "one");
    f.db.stage(@splat(7), "two");
    try t.expect(!lost.finish(a));
    try t.expect(pkg.open(a, root_b) == null);
}

test "package blocks: maximum value, oversized record, split manifest and missing parts" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const pkg = f.package(.check);
    const bytes = try a.alloc(u8, bodies.max_value + 1);
    @memset(bytes, 42);
    bytes[bodies.max_value] = 11;
    var w = pkg.begin(root_a, bytes).?;
    w.add(.summary, first, bytes[0..max_record]);
    w.add(.summary, second, bytes[0 .. max_record + 1]);
    w.add(.summary, root_b, "next");
    try t.expect(w.finish(a));
    try t.expectEqual(4, f.db.stats().written);
    const s = pkg.open(a, root_a).?;
    try t.expectEqualSlices(u8, bytes, s.manifest);
    const index = s.load(a, .summary);
    try t.expectEqualSlices(u8, bytes[0..max_record], index.get(first).?);
    try t.expect(index.get(second) == null);
    // A well-formed directory with an absent block: only that block misses.
    const data = try a.dupe(u8, pkg.heads.get(a, pkg.head, max_head).?);
    // A truncated total must not turn the first part into a valid manifest.
    const header = std.mem.bytesAsValue(Header, data[0..@sizeOf(Header)]);
    header.size = bodies.max_value;
    pkg.heads.put(pkg.head, data);
    try t.expect(pkg.open(a, root_a) == null);
    header.size = bodies.max_value + 1;
    data[@sizeOf(Header)] ^= 1;
    pkg.heads.put(pkg.head, data);
    const partial = pkg.open(a, root_a).?.load(a, .summary);
    try t.expect(partial.get(first) == null);
    try t.expectEqualStrings("next", partial.get(root_b).?);
    data[@offsetOf(Header, "generation")] ^= 1;
    pkg.heads.put(pkg.head, data);
    try t.expect(pkg.open(a, root_a) == null);
}

test "package blocks: refuse damaged framing, wrong dictionary and low budget" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var pkg = f.package(.image);
    var tiny = bodies.Store.open(f.path, (1 << 20) - 1);
    defer tiny.close();
    try t.expect(Package.init(pkg.heads, &tiny, first, .image).begin(root_a, "m") == null);
    pkg.heads.shard_bytes = 64;
    var lost = pkg.begin(root_a, "m").?;
    lost.add(.metadata, first, "not enough directory space");
    try t.expect(!lost.finish(a));
    try t.expect(pkg.open(a, root_a) == null);
    pkg = f.package(.image);
    var w = pkg.begin(root_a, "m").?;
    w.add(.metadata, first, "body guards");
    try t.expect(w.finish(a));
    const data = try a.dupe(u8, pkg.heads.get(a, pkg.head, max_head).?);
    for (0..data.len) |end| {
        var prefix: []const u8 = data[0..end];
        try t.expect(World.take(&prefix) == null);
    }
    data[@offsetOf(Header, "dictionary")] ^= 1;
    pkg.heads.put(pkg.head, data);
    try t.expect(pkg.open(a, root_a) == null);
    var invalid: [framing]u8 = @splat(0xff);
    var index: Index = .empty;
    try index.ensureTotalCapacity(a, 1);
    try t.expect(!indexBlock(&index, 1, &invalid));
    try t.expect(!indexBlock(&index, 1, invalid[0 .. framing - 1]));
    try t.expect(!indexBlock(&index, 0, &invalid));
}

fn concurrentWrite(pkg: Package, path: []const u8, root: Key, key: Key, published: *bool) void {
    var db = bodies.Store.open(path, 256 << 20);
    defer db.close();
    var state = std.heap.ArenaAllocator.init(t.allocator);
    defer state.deinit();
    const a = state.allocator();
    var other = pkg;
    other.db = &db;
    var w = if (other.open(a, root)) |s| s.patch() else other.begin(root, &root).?;
    w.add(.summary, key, &key);
    published.* = w.finish(a);
}

test "package blocks: concurrent patches and a new world survive the directory merge" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const pkg = f.package(.check);
    var w = pkg.begin(root_a, &root_a).?;
    w.add(.summary, root_a, "base");
    try t.expect(w.finish(a));
    const roots = [_]Key{ root_a, root_b };
    const keys = [_]Key{ first, second };
    var published: [roots.len][keys.len]bool = @splat(@splat(false));
    var group: std.Io.Group = .init;
    defer group.cancel(t.io);
    for (roots, &published) |root, *row| {
        for (keys, row) |key, *done| try group.concurrent(t.io, concurrentWrite, .{ pkg, f.path, root, key, done });
    }
    try group.await(t.io);
    // A publisher stalled past a bounded lock wait drops its own result (a
    // later miss). The merge must keep every result that was published.
    for (roots, published) |root, row| {
        const s = pkg.open(a, root) orelse {
            try t.expect(std.mem.allEqual(bool, &row, false));
            continue;
        };
        try t.expectEqualSlices(u8, &root, s.manifest);
        const index = s.load(a, .summary);
        for (keys, row) |key, done| if (done) try t.expectEqualSlices(u8, &key, index.get(key).?);
    }
}

test "package blocks: trim old patches without rewriting the base; keep two worlds" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const pkg = f.package(.image);
    var w = pkg.begin(root_a, "").?;
    w.add(.fragment, first, "base");
    try t.expect(w.finish(a));
    const base = pkg.open(a, root_a).?;
    for (0..max_blocks + 1) |i| {
        var patch = base.patch();
        patch.add(.fragment, @splat(@intCast(i + 10)), "edit");
        try t.expect(patch.finish(a));
    }
    const s = pkg.open(a, null).?;
    const index = s.load(a, .fragment);
    try t.expectEqual(max_blocks + 1, index.count());
    try t.expectEqualStrings("base", index.get(first).?);
    try t.expect(index.get(@splat(10)) == null);
    try t.expectEqualStrings("edit", index.get(@splat(11)).?);
    try t.expectEqual(max_blocks + 2, f.db.stats().written);
    for ([_]Key{ root_b, second }) |root| {
        var fresh = pkg.begin(root, "other").?;
        fresh.add(.fragment, first, &root);
        try t.expect(fresh.finish(a));
    }
    try t.expect(pkg.open(a, root_a) == null);
    try t.expect(pkg.open(a, root_b) != null);
    try t.expectEqualSlices(u8, &second, &pkg.open(a, null).?.root);
}

test "package blocks: loader borrows the exact fragment, pool and optional test digest" {
    const cache = @import("core/fragment_cache.zig");
    const image = @import("native/image.zig");
    const Pool = @import("core/constant.zig").Pool;
    var f = try Fixture.init();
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

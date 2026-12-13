//! Package results by world. An exact world replays summaries and fragments by
//! local key, with no fine key, probe or containment: the same root and bytes
//! give the same result. Without one the fine keys still probe, against the
//! package's previous world, and the build writes a new world: every clean
//! result under its local key, and for each body an alias from its fine key
//! to its local key. A carried lookup maps the current fine body keys through
//! the previous world's aliases and derives that world's key from its root.
//! References in summaries are table positions in the publishing world;
//! across worlds they translate through both dictionaries or miss.
const std = @import("std");
const A = std.mem.Allocator;
const fp = @import("checker/fingerprints.zig");
const world = @import("checker/world.zig");
const wire = @import("checker/world_manifest.zig");
const blocks = @import("package_store.zig");
const Key = @import("store.zig").Key;

pub const Layout = struct {
    types: u32,
    sigs: u32,
    vertices: u32,

    fn of(m: wire.Manifest) Layout {
        const types = m.prefix[0] + m.counts[0];
        const sigs = m.prefix[1] + m.counts[1];
        return .{ .types = types, .sigs = sigs, .vertices = types + sigs + m.prefix[2] + m.counts[2] };
    }

    fn split(l: Layout, v: u32) ?struct { wire.Kind, u32 } {
        if (v < l.types) return .{ .ty, v };
        if (v - l.types < l.sigs) return .{ .sig, v - l.types };
        if (v < l.vertices) return .{ .constant, v - l.types - l.sigs };
        return null;
    }

    fn join(l: Layout, kind: wire.Kind, i: u32) u32 {
        return switch (kind) {
            .ty => i,
            .sig => l.types + i,
            .constant => l.types + l.sigs + i,
        };
    }
};

pub const Cache = struct {
    a: A,
    /// The exact world was found: keys are local keys, nothing else probes.
    exact: bool,
    package: blocks.Package,
    root: Key,
    /// Exact: this world. Otherwise the package's previous world, if any.
    snapshot: ?blocks.Snapshot,
    current: Layout,
    /// A previous world's positions in this table. Null: nothing carries.
    old: ?struct { layout: Layout, manifest: wire.Manifest, translation: wire.Translation } = null,
    /// A new world's dictionary, written before its first result.
    manifest: []const u8 = &.{},
    indexes: std.EnumArray(blocks.Kind, ?blocks.Index) = .initFill(null),
    writer: ?blocks.Writer = null,
    failed: bool = false,
    /// The new world reads the previous world's summaries and fragments.
    inherited: ?[]const blocks.Inherited = null,
    /// Fine body key → local body key, for the next world change.
    aliases: std.AutoArrayHashMapUnmanaged(Key, Key) = .empty,
    /// Hits and records written by kind, for `KOVA_INTERNAL_CACHE_STATS`.
    hits: std.EnumArray(blocks.Kind, u32) = .initFill(0),
    puts: std.EnumArray(blocks.Kind, u32) = .initFill(0),
    /// Published, and noted in a result dump.
    closed: bool = false,

    pub fn describe(c: *const Cache) []const u8 {
        return if (c.exact) "exact" else if (c.old != null) "carried" else "new";
    }

    pub fn layout(g: *const fp.Graph) Layout {
        return .{ .types = g.n_types, .sigs = g.n_sigs, .vertices = @intCast(g.fp.len) };
    }

    /// A miss for a new world or a changed one. `current` is this world's
    /// dictionary, needed only to translate a previous world's positions.
    pub fn carry(c: *Cache, current: wire.Manifest) !void {
        c.manifest = try current.encode(c.a);
        const previous = c.snapshot orelse return;
        const old = wire.Manifest.decode(previous.root, previous.manifest) orelse return;
        const translation = try old.translation(c.a, current) orelse return;
        c.old = .{ .layout = .of(old), .manifest = old, .translation = translation };
        // Carried results stay where they are: the new world reads the previous
        // world's result blocks; past the bounds of one set it copies them.
        c.inherited = try previous.blocks(c.a, &.{ .summary, .fragment });
    }

    /// Recorded position → this table's vertex of the expected kind, or null.
    pub fn vertex(c: *const Cache, kind: wire.Kind, recorded: u32) ?u32 {
        if (c.exact) {
            const at = c.current.split(recorded) orelse return null;
            return if (at[0] == kind) recorded else null;
        }
        const old = c.old orelse return null;
        const at = old.layout.split(recorded) orelse return null;
        if (at[0] != kind) return null;
        const ref = old.manifest.reference(kind, at[1]) orelse return null;
        return c.current.join(kind, old.translation.index(kind, ref) orelse return null);
    }

    fn index(c: *Cache, kind: blocks.Kind) *const blocks.Index {
        const slot = c.indexes.getPtr(kind);
        if (slot.* == null) slot.* = if (c.snapshot) |s| s.load(c.a, kind) else .empty;
        return &slot.*.?;
    }

    /// By the probed world's own key: this one's, or for a carry the
    /// previous one's (`carried`).
    pub fn get(c: *Cache, kind: blocks.Kind, key: Key) ?[]const u8 {
        return (c.record(kind, key) orelse return null).bytes;
    }

    pub const Record = struct { bytes: []const u8, key: Key };

    /// A fragment a world change took over is stored under its first key;
    /// the world maps its own key there.
    pub fn record(c: *Cache, kind: blocks.Kind, key: Key) ?Record {
        if (!c.probes()) return null;
        const at = if (c.index(kind).get(key)) |bytes| Record{ .bytes = bytes, .key = key } else at: {
            if (kind == .metadata) return null;
            const stored = c.index(.metadata).get(key) orelse return null;
            if (stored.len != @sizeOf(Key)) return null;
            const first = stored[0..@sizeOf(Key)].*;
            break :at Record{ .bytes = c.index(kind).get(first) orelse return null, .key = first };
        };
        c.hits.getPtr(kind).* += 1;
        return at;
    }

    /// The previous world's local key of a body with this fine key.
    pub fn carried(c: *Cache, fine: Key) ?Key {
        if (c.exact or !c.probes()) return null;
        const local = c.index(.metadata).get(fine) orelse return null;
        return if (local.len == @sizeOf(Key)) local[0..@sizeOf(Key)].* else null;
    }

    /// The root keys of the world a lookup reads.
    pub fn probedRoot(c: *const Cache) Key {
        return c.snapshot.?.root;
    }

    /// Whether any lookup can hit.
    pub fn probes(c: *const Cache) bool {
        return c.snapshot != null and (c.exact or c.old != null);
    }

    fn start(c: *Cache) ?*blocks.Writer {
        if (c.writer == null) {
            if (c.failed) return null;
            c.writer = if (c.exact) c.snapshot.?.patch() else c.package.begin(c.root, c.manifest);
            if (c.writer == null) c.failed = true;
            if (c.writer) |*w| if (!c.exact) if (c.inherited) |from| w.inherit(from);
        }
        return if (c.writer) |*w| w else null;
    }

    /// Space for one record of unknown length: retry with `blocks.max_record`
    /// when an encoding didn't fit what the first answer left.
    pub fn reserve(c: *Cache, kind: blocks.Kind, minimum: usize) ?[]u8 {
        const w = c.start() orelse return null;
        return w.reserve(kind, minimum);
    }

    pub fn commit(c: *Cache, local: Key, len: usize) void {
        c.writer.?.commit(local, len);
        c.puts.getPtr(c.writer.?.kind).* += 1;
    }

    pub fn put(c: *Cache, kind: blocks.Kind, local: Key, bytes: []const u8) void {
        const dest = c.reserve(kind, bytes.len) orelse return;
        @memcpy(dest[0..bytes.len], bytes);
        c.commit(local, bytes.len);
    }

    /// A carried fragment: aliased where the new world inherits its block,
    /// else copied.
    pub fn carryFragment(c: *Cache, local: Key, found: Record) !void {
        if (c.start() == null) return;
        if (c.inherited != null) return c.alias(local, found.key);
        c.put(.fragment, local, found.bytes);
    }

    /// A body a published result keys by: written with the new world.
    pub fn alias(c: *Cache, fine: Key, local: Key) !void {
        if (c.exact) return;
        try c.aliases.put(c.a, fine, local);
    }

    /// After every late veto. Aliases go last, in blocks of their own.
    pub fn finish(c: *Cache) void {
        if (c.writer == null) return;
        const w = &c.writer.?;
        for (c.aliases.keys(), c.aliases.values()) |fine, *local| w.add(.metadata, fine, local);
        w.finish(c.a);
        c.writer = null;
        c.aliases.clearRetainingCapacity();
        c.failed = true;
    }
};

//! Immutable package declaration metadata. Body variants (including locations)
//! live with results, never in this record: many edits share one root.
const std = @import("std");
const A = std.mem.Allocator;
const store = @import("../store.zig");
const Key = store.Key;
const Fp = @import("fingerprints.zig").Fp;

pub const Row = extern struct { logical: Fp, closure: Fp };
pub const File = extern struct { origin: Fp, scope: Fp };
pub const Bucket = extern struct { ordered: Fp, end: u32 };
pub const Kind = enum { ty, sig, constant };
pub const Ref = enum(u32) { _ };

/// In this dictionary, all prefix leaves come first, then the three local
/// runs. A Ref belongs to its publishing manifest, not to a compiler table.
pub const Manifest = struct {
    root: Key,
    fence: Key,
    prefix: [3]u32,
    counts: [3]u32,
    rows: []const Row,
    files: []const File,
    top: u32,
    buckets: []align(1) const Bucket,
    names: []const u8,

    pub fn spelling(m: Manifest, i: usize) []const u8 {
        return m.names[if (i == 0) 0 else m.buckets[i - 1].end..m.buckets[i].end];
    }

    pub fn prefixLen(m: Manifest) u32 {
        return m.prefix[0] + m.prefix[1] + m.prefix[2];
    }

    /// Map a current table index to a local reference. Never pass an old
    /// index to this function; translate the recorded reference instead.
    pub fn reference(m: Manifest, kind: Kind, index: u32) ?Ref {
        const k = @backingInt(kind);
        const first = m.prefix[k];
        if (index < first) return @fromBackingInt(before(m.prefix, kind) + index);
        if (index - first >= m.counts[k]) return null;
        return @fromBackingInt(m.prefixLen() + before(m.counts, kind) + (index - first));
    }

    /// The local row of table vertex `v` in this world's layout (all types,
    /// then all signatures, then all constants); null for a prefix vertex.
    pub fn rowOf(m: Manifest, v: u32) ?u32 {
        var start: u32 = 0;
        var rows: u32 = 0;
        for (m.prefix, m.counts) |p, n| {
            if (v < start + p + n) return if (v < start + p) null else rows + (v - start - p);
            start += p + n;
            rows += n;
        }
        return null;
    }

    /// The table vertex of local row `r`: the inverse of `rowOf`.
    pub fn vertexOf(m: Manifest, r: u32) u32 {
        var start: u32 = 0;
        var rows: u32 = 0;
        for (m.prefix, m.counts) |p, n| {
            if (r < rows + n) return start + p + (r - rows);
            start += p + n;
            rows += n;
        }
        unreachable;
    }

    fn before(counts: [3]u32, kind: Kind) u32 {
        return switch (kind) {
            .ty => 0,
            .sig => counts[0],
            .constant => counts[0] + counts[1],
        };
    }

    /// Index both sides, even on an exact hit. Two identical names on either
    /// side are ambiguous, not a reason to pick the first or the last one.
    pub fn translation(old: Manifest, a: A, current: Manifest) !?Translation {
        if (!std.mem.eql(u8, &old.fence, &current.fence) or !std.meta.eql(old.prefix, current.prefix)) return null;
        const result = try a.alloc(?u32, old.rows.len);
        @memset(result, null);
        var map: std.AutoHashMapUnmanaged(Fp, ?u32) = .empty;
        defer map.deinit(a);
        try map.ensureTotalCapacity(a, @intCast(current.rows.len));
        for (current.rows, 0..) |row, i| {
            const slot = map.getOrPutAssumeCapacity(row.logical);
            slot.value_ptr.* = if (slot.found_existing) null else @intCast(i);
        }
        const claimed = try a.alloc(?u32, current.rows.len);
        defer a.free(claimed);
        @memset(claimed, null);
        for (old.rows, 0..) |row, i| {
            const j = (map.get(row.logical) orelse continue) orelse continue;
            if (claimed[j]) |other| {
                result[other] = null;
                continue;
            }
            claimed[j] = @intCast(i);
            if (std.mem.eql(u8, &row.closure, &current.rows[j].closure)) result[i] = j;
        }
        return .{ .prefix = old.prefix, .old = old.counts, .current = current.counts, .slots = result };
    }

    // Native-endian, padding-free arrays under the compiler and target fence.
    // No pointers or table ordinals. The store checksums the opaque bytes.
    const Header = extern struct {
        magic: [4]u8 = "KPW1".*,
        root: Key,
        fence: Key,
        prefix: [3]u32,
        counts: [3]u32,
        files: u32,
        top: u32,
        buckets: u32,
    };

    pub fn encode(m: Manifest, a: A) ![]const u8 {
        const h: Header = .{ .root = m.root, .fence = m.fence, .prefix = m.prefix, .counts = m.counts, .files = @intCast(m.files.len), .top = m.top, .buckets = @intCast(m.buckets.len) };
        return std.mem.concat(a, u8, &.{ std.mem.asBytes(&h), std.mem.sliceAsBytes(m.rows), std.mem.sliceAsBytes(m.files), std.mem.sliceAsBytes(m.buckets), m.names });
    }

    /// Borrow the block for the lifetime of the manifest. Unaligned records
    /// also work when a store block has its own leading directory.
    pub fn decode(expected: Key, bytes: []const u8) ?Manifest {
        if (bytes.len < @sizeOf(Header)) return null;
        const h = std.mem.bytesToValue(Header, bytes[0..@sizeOf(Header)]);
        if (!std.mem.eql(u8, &h.magic, "KPW1") or !std.mem.eql(u8, &expected, &h.root) or h.top > h.buckets) return null;
        const n = @as(u64, h.counts[0]) + h.counts[1] + h.counts[2];
        if (n + h.prefix[0] + h.prefix[1] + h.prefix[2] > std.math.maxInt(u32)) return null;
        var rest = bytes[@sizeOf(Header)..];
        const rows = take(Row, &rest, @intCast(n)) orelse return null;
        const files = take(File, &rest, h.files) orelse return null;
        const buckets = take(Bucket, &rest, h.buckets) orelse return null;
        var end: u32 = 0;
        for (buckets) |b| {
            if (b.end <= end) return null;
            end = b.end;
        }
        if (end != rest.len) return null;
        return .{ .root = h.root, .fence = h.fence, .prefix = h.prefix, .counts = h.counts, .rows = rows, .files = files, .top = h.top, .buckets = buckets, .names = rest };
    }

    fn take(comptime T: type, bytes: *[]const u8, n: u32) ?[]align(1) const T {
        if (n > bytes.len / @sizeOf(T)) return null;
        const len = @as(usize, n) * @sizeOf(T);
        const items = std.mem.bytesAsSlice(T, bytes.*[0..len]);
        bytes.* = bytes.*[len..];
        return items;
    }
};

pub const Translation = struct {
    prefix: [3]u32,
    old: [3]u32,
    current: [3]u32,
    slots: []const ?u32,

    /// Check the expected kind in both dictionaries before producing a
    /// current table index. Unknown, changed and ambiguous rows all miss.
    pub fn index(t: Translation, kind: Kind, ref: Ref) ?u32 {
        const k = @backingInt(kind);
        const n = t.prefix[0] + t.prefix[1] + t.prefix[2];
        const id = @backingInt(ref);
        if (id < n) {
            const i = id -% Manifest.before(t.prefix, kind);
            return if (i < t.prefix[k]) i else null;
        }
        const old = id - n;
        if (old -% Manifest.before(t.old, kind) >= t.old[k]) return null;
        const now = t.slots[old] orelse return null;
        const i = now -% Manifest.before(t.current, kind);
        return if (i < t.current[k]) t.prefix[k] + i else null;
    }
};

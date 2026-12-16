//! A package file's declaration-only parse. Cache spans and the observations of a
//! successful parse, never a tree. The current source still supplies every byte and
//! line number to the body keys. Only the content key can authorize skipping a body.
const std = @import("std");
const A = std.mem.Allocator;
const Io = std.Io;
const index = @import("../std_index.zig");
const lexer = @import("../lexer.zig");
const diag = @import("../diag.zig");
const ast = @import("../ast.zig");
const store = @import("../body_store.zig");
const Key = store.Key;
const KeyBuilder = @import("../store.zig").KeyBuilder;
const compiler = @import("cache_options").compiler;

const File = struct {
    /// The text's digest (`textDigest`), which the formatter's record of
    /// formatted texts names it by too.
    text: Key,
    key: Key,
    stamp: ?Key,
    entry: ?index.Entry = null,
};

/// A source text's digest, by its bytes and whether it is `std`'s. Both the
/// span index and the formatter's set of formatted texts key by it, so a
/// build hashes each file's bytes once.
pub fn textDigest(src: *const diag.Source) Key {
    // One call over the whole text takes BLAKE3's wide path, about four
    // times fewer instructions than feeding it to a key builder.
    var whole: Key = undefined;
    std.crypto.hash.Blake3.hash(src.text, &whole, .{});
    var k: KeyBuilder = .{};
    k.add(if (src.in_std) "std" else "package");
    k.add(&whole);
    return k.finish();
}

pub const Cache = struct {
    db: *store.Store,
    files: std.AutoHashMapUnmanaged(*const diag.Source, File) = .empty,
    buffer: []u8,
    stat_hits: usize = 0,
    content_hits: usize = 0,

    pub fn init(a: A) !?Cache {
        const state = @import("../result_hashes.zig").active orelse return null;
        const db = state.store_handle orelse return null;
        return .{ .db = db, .buffer = try a.alloc(u8, store.max_value) };
    }

    fn stampKey(io: Io, dir: Io.Dir, path: []const u8) ?Key {
        const stat = dir.statFile(io, path, .{}) catch return null;
        var k = KeyBuilder.init(compiler, "span hint", "1");
        k.add(std.mem.asBytes(&stat.inode));
        k.add(std.mem.asBytes(&stat.size));
        // Io timestamps are i96; do not hash their padding.
        k.add(std.mem.asBytes(&@as(i128, stat.mtime.nanoseconds)));
        k.add(std.mem.asBytes(&@as(i128, stat.ctime.nanoseconds)));
        return k.finish();
    }

    // A stat hit lets kstash write straight into the exact allocation the
    // decoded names will borrow. An absent, racing or stale hint just costs a
    // copy. Never decode bytes fetched by stat alone, even on a coarse clock.
    const Hint = extern struct { key: Key, len: u32 };

    fn get(c: *Cache, key: Key, out: []u8, fresh: []const u8) !?[]const u8 {
        const Verify = struct {
            bytes: []const u8,
            pub fn recompute(v: @This(), _: usize) ![]const u8 {
                return v.bytes;
            }
        };
        var lens: [1]u32 = undefined;
        const n = try c.db.getMany(&.{key}, out, &lens, Verify{ .bytes = fresh });
        if (n == 0 or lens[0] == store.miss) return null;
        return out[0..lens[0]];
    }

    pub fn lex(c: *Cache, a: A, io: Io, dir: Io.Dir, path: []const u8, src: *const diag.Source) !lexer.Lexed {
        const text = textDigest(src);
        var k = KeyBuilder.init(compiler, "package spans", "2");
        k.add(&text);
        const f = try c.files.getOrPut(a, src);
        const file = f.value_ptr;
        file.* = .{ .text = text, .key = k.finish(), .stamp = stampKey(io, dir, path) };
        if (c.db.verify) return lexer.tokenize(a, src.text);
        var hint: Hint = undefined;
        const hinted = if (file.stamp) |stamp| (try c.get(stamp, std.mem.asBytes(&hint), "")) != null and
            std.mem.eql(u8, &hint.key, &file.key) else false;
        const out = if (hinted) try a.alloc(u8, hint.len) else c.buffer;
        const bytes = try c.get(file.key, out, "") orelse return lexer.tokenize(a, src.text);
        // A full audit needs the identifier tape; ordinary lookups can use
        // either entry, including when results are being dumped.
        file.entry = try index.decode(a, if (hinted) bytes else try a.dupe(u8, bytes), 0) orelse return lexer.tokenize(a, src.text);
        if (hinted) {
            c.stat_hits += 1;
        } else {
            c.content_hits += 1;
            if (file.stamp) |stamp| {
                hint = .{ .key = file.key, .len = @intCast(bytes.len) };
                c.db.stage(stamp, std.mem.asBytes(&hint));
            }
        }
        return lexer.tokenizeSkipping(a, src.text, file.entry.?.skips);
    }

    /// `textDigest(src)`, if this cache read the file.
    pub fn digest(c: *const Cache, src: *const diag.Source) ?Key {
        return (c.files.getPtr(src) orelse return null).text;
    }

    pub fn lookup(c: *Cache, src: *const diag.Source) ?index.Entry {
        return (c.files.getPtr(src) orelse return null).entry;
    }

    /// Only whole parses with no diagnostics, parser repairs or declared habits.
    /// Verification deliberately took the full lexer and parser path above.
    /// `keep` outlives checking: the tree's world digests.
    pub fn record(c: *Cache, arena: A, keep: A, src: *const diag.Source, tree: *ast.File) !void {
        const file = c.files.getPtr(src) orelse return;
        if (file.entry != null or std.mem.sliceAsBytes(tree.identifiers).len > store.max_value or !index.plain(tree.*)) return;
        var entry = try index.indexFile(arena, tree.*, null);
        entry.unlisted = !@import("../parser.zig").collect_identifiers;
        // Hashed here once, then read from the index while the file is unchanged.
        const digests = try keep.create(ast.Digests);
        digests.* = try @import("../checker/world.zig").fileDigests(keep, src.text, tree.decls);
        tree.digests = digests;
        entry.digests = digests.*;
        // Reach can use this same walk even if the entry doesn't fit the store.
        tree.name_uses = entry.uses;
        if (entry.skips.len == 0) return;
        // A failed staging allocation drops writes, not verification.
        const slot = c.db.reserve();
        const space = slot orelse if (c.db.verify) try arena.alloc(u8, store.max_value) else return;
        defer if (slot == null) arena.free(space);
        const bytes = index.encodeOne(space, entry) orelse return;
        if (c.db.verify) {
            var lens: [1]u32 = undefined;
            if (c.db.read(&.{file.key}, c.buffer, &lens) == 1 and lens[0] != store.miss) {
                // An ordinary build's entry leaves the identifier list out.
                const stored = c.buffer[0..lens[0]];
                var plain = entry;
                plain.identifiers = &.{};
                plain.unlisted = true;
                const want = if (index.unlisted(stored)) index.encodeOne(try arena.alloc(u8, store.max_value), plain) orelse return else bytes;
                if (!std.mem.eql(u8, want, stored)) return error.BodyCacheMismatch;
                return;
            }
        }
        if (slot == null) return;
        c.db.commit(file.key, bytes.len);
        if (file.stamp) |stamp| {
            const hint: Hint = .{ .key = file.key, .len = @intCast(bytes.len) };
            c.db.stage(stamp, std.mem.asBytes(&hint));
        }
    }
};

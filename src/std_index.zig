//! An index of `std`'s files that lets a build read only the function bodies it checks
//! (src/design/build.md, Implementation). Per file: where each body is, so the lexer and
//! the parser pass over it (`parser.parseStdSkipping`), and what the bodies hold that a build
//! asks before it checks one: the names written before `::`, whether `c::` and a vector type
//! are named, and the calls and function values of the names the reach of `std` asks after
//! (`std_reach.zig`).
//! `zig build` makes it of the same text it embeds, with this compiler's lexer and parser
//! (`doc_index_gen.zig`), so it can't be of another; a text other than the one carried, as
//! `--std=<dir>` reads, is parsed whole.
//!
//! A file whose parse has an error, or anything a body reports to the file (a `debug_print`,
//! a fix the checker writes anew), has none: it is parsed whole, as is a body of an
//! `export fn`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const diag = @import("diag.zig");
const lexer = @import("lexer.zig");
const parser = @import("parser.zig");
const std_reach = @import("std_reach.zig");
const std_units = @import("driver/std_units.zig");

/// One file's index.
pub const Entry = struct {
    /// The offsets of the `{` and the `}` of each body skipped, in order.
    skips: []const [2]u32,
    /// The whole file's `ast.File` fields of the same names.
    qualified: []const ast.Qualified,
    identifiers: []const [2]u32,
    uses_c: bool,
    names_lanes: bool,
    /// Each call and function value whose name is a function's the reach may wait for
    /// (`std_reach.Part`), by its declaration's index in the file.
    uses: []const ast.NameUse,
};

/// The index of each of `std_units.std_files` whose text is `texts`' (null where it has none).
pub fn make(arena: Allocator, texts: *const std_units.StdTexts) ![std_units.std_files.len]?Entry {
    const previous = parser.collect_identifiers;
    parser.collect_identifiers = true;
    defer parser.collect_identifiers = previous;
    const n = std_units.std_files.len;
    var files: [n]?ast.File = undefined;
    var tokens: [n][]const lexer.Token = undefined;
    for (std_units.std_files, texts, &files, &tokens) |f, text, *file, *toks| {
        var diags: diag.List = .{ .arena = arena };
        const src = try arena.create(diag.Source);
        src.* = try .init(arena, f.name, text);
        toks.* = (try lexer.tokenize(arena, text)).tokens;
        file.* = try parser.parseStdTokens(arena, src, toks.*, &diags);
        if (diags.items.items.len > 0 or !plain(file.*.?)) file.* = null;
    }
    // The names of the functions that may wait, in every file: only a use of one of them
    // can wake a part.
    var waiting: std.StringHashMapUnmanaged(void) = .empty;
    for (files, std_units.std_files) |file, f| if (file) |tree| {
        const own: u32 = @intCast(std_units.StdUnits.stdModule(f.module).?);
        for ((try std_reach.partsOf(arena, tree, std_units.std_modules, own)).parts) |p| if (p.entry == null) try waiting.put(arena, p.name, {});
    } else {
        // Its parts aren't known: index no file.
        return @splat(null);
    };
    var out: [n]?Entry = @splat(null);
    for (files, tokens, &out) |file, toks, *entry| if (file) |tree| {
        var skips: std.ArrayList([2]u32) = .empty;
        for (tree.decls) |d| if (d == .func) {
            const f = d.func;
            if (f.bodyless or f.exported != null or f.local != null or f.body.len == 0) continue;
            try skips.append(arena, .{ openOf(toks, f.end), f.end });
        };
        var collect: Collect = .{ .arena = arena, .waiting = &waiting };
        for (tree.decls, 0..) |d, k| {
            collect.decl = @intCast(k);
            try ast.walk(d, &collect);
        }
        entry.* = .{ .skips = skips.items, .qualified = tree.qualified, .identifiers = tree.identifiers, .uses_c = tree.uses_c, .names_lanes = tree.names_lanes, .uses = collect.out.items };
    };
    return out;
}

/// Whether a body of `file` reports nothing to the whole file but `qualified` and `uses_c`.
fn plain(file: ast.File) bool {
    if (file.debug_prints.len + file.constant_shaped_types.len + file.cast_targets.len + file.range_draws.len + file.anon_errors.len + file.drain_ranges.len + file.powers.len + file.counters.len + file.if_lets.len > 0) return false;
    for (file.qualified) |q| if (q.repair != .none) return false;
    for (file.decls) |d| if (d == .func and d.func.local != null) return false;
    return true;
}

/// The offset of the `{` the `}` at `close` closes.
fn openOf(tokens: []const lexer.Token, close: u32) u32 {
    var k = for (tokens, 0..) |t, k| {
        if (t.start == close) break k;
    } else unreachable;
    var depth: u32 = 0;
    while (true) : (k -= 1) switch (tokens[k].tag) {
        .r_brace => depth += 1,
        .l_brace => {
            depth -= 1;
            if (depth == 0) return tokens[k].start;
        },
        else => {},
    };
}

const Collect = struct {
    arena: Allocator,
    waiting: *const std.StringHashMapUnmanaged(void),
    decl: u32 = 0,
    out: std.ArrayList(ast.NameUse) = .empty,

    pub fn expr(c: *Collect, e: *const ast.Expr) error{OutOfMemory}!void {
        if (ast.NameUse.of(e, c.decl)) |x| if (c.waiting.contains(x.name)) try c.out.append(c.arena, x);
        try e.children(c);
    }
};

// The encoding `zig build` writes and `kova` reads: the count of files, then each file's
// offset in the data, `none` for one with no index; each file its flags, its skips, its
// names before `::`, identifiers and uses, each list its count first. Little-endian; a text is its
// length, a `u16`, then its bytes.
const none = std.math.maxInt(u32);

pub fn encode(arena: Allocator, entries: []const ?Entry) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try int(arena, &out, u32, @intCast(entries.len));
    const table = out.items.len;
    try out.appendNTimes(arena, 0, 4 * entries.len);
    for (entries, 0..) |entry, k| {
        const at: u32 = if (entry == null) none else @intCast(out.items.len);
        std.mem.writeInt(u32, out.items[table + 4 * k ..][0..4], at, .little);
        const e = entry orelse continue;
        try out.append(arena, @as(u8, @intFromBool(e.uses_c)) | @as(u8, @intFromBool(e.names_lanes)) << 1);
        try int(arena, &out, u32, @intCast(e.skips.len));
        for (e.skips) |s| for (s) |x| try int(arena, &out, u32, x);
        try int(arena, &out, u32, @intCast(e.qualified.len));
        for (e.qualified) |q| {
            try int(arena, &out, u32, q.at);
            try putText(arena, &out, q.module);
        }
        try int(arena, &out, u32, @intCast(e.identifiers.len));
        for (e.identifiers) |span| for (span) |x| try int(arena, &out, u32, x);
        try int(arena, &out, u32, @intCast(e.uses.len));
        for (e.uses) |u| {
            try int(arena, &out, u32, u.decl);
            try out.append(arena, @backingInt(u.kind));
            try putText(arena, &out, u.name);
            try putText(arena, &out, u.prefix);
        }
    }
    return out.items;
}

fn int(arena: Allocator, out: *std.ArrayList(u8), comptime T: type, x: T) !void {
    try out.appendSlice(arena, &std.mem.toBytes(std.mem.nativeToLittle(T, x)));
}

fn putText(arena: Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try int(arena, out, u16, @intCast(s.len));
    try out.appendSlice(arena, s);
}

/// The index of file `k` in `data` (`encode`), its texts in `data`.
pub fn decode(arena: Allocator, data: []const u8, k: usize) !?Entry {
    var r: Reader = .{ .data = data, .at = 4 + 4 * k };
    r.at = r.int(u32);
    if (r.at == none) return null;
    const flags = r.data[r.at];
    r.at += 1;
    const skips = try arena.alloc([2]u32, r.int(u32));
    for (skips) |*s| s.* = .{ r.int(u32), r.int(u32) };
    const qualified = try arena.alloc(ast.Qualified, r.int(u32));
    for (qualified) |*q| q.* = .{ .at = r.int(u32), .module = r.text() };
    const count = r.int(u32);
    const ids = try arena.alloc([2]u32, if (parser.collect_identifiers) count else 0);
    if (parser.collect_identifiers) {
        for (ids) |*span| span.* = .{ r.int(u32), r.int(u32) };
    } else r.at += 8 * count;
    const uses = try arena.alloc(ast.NameUse, r.int(u32));
    for (uses) |*u| u.* = .{ .decl = r.int(u32), .kind = @fromBackingInt(@intCast(r.byte())), .name = r.text(), .prefix = r.text() };
    return .{ .skips = skips, .qualified = qualified, .identifiers = ids, .uses_c = flags & 1 != 0, .names_lanes = flags & 2 != 0, .uses = uses };
}

const Reader = struct {
    data: []const u8,
    at: usize,

    fn int(r: *Reader, comptime T: type) T {
        defer r.at += @sizeOf(T);
        return std.mem.readInt(T, r.data[r.at..][0..@sizeOf(T)], .little);
    }

    fn byte(r: *Reader) u8 {
        defer r.at += 1;
        return r.data[r.at];
    }

    fn text(r: *Reader) []const u8 {
        const len = r.int(u16);
        defer r.at += len;
        return r.data[r.at..][0..len];
    }
};

/// The index `zig build` made of the text `kova` carries.
pub fn carried(arena: Allocator, k: usize) !?Entry {
    return decode(arena, @embedFile("std_index"), k);
}

test "the index kova carries is the one the lexer and parser make of its std" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const made = try make(arena, &std_units.carried_texts);
    // Decode the whole index, including the spans skipped by an ordinary build.
    const previous = parser.collect_identifiers;
    parser.collect_identifiers = true;
    defer parser.collect_identifiers = previous;
    var skipped: usize = 0;
    for (made, 0..) |entry, k| {
        errdefer std.debug.print("std index: {s}\n", .{std_units.std_files[k].name});
        try std.testing.expectEqualDeep(entry, try carried(arena, k));
        // `std` has no error, and nothing a body reports to its file.
        const e = entry orelse return error.TestUnexpectedResult;
        skipped += e.skips.len;
    }
    try std.testing.expect(skipped > 1000);
}

test "a file of std read without its bodies, each read later, is the file read whole" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (std_units.std_files, 0..) |f, k| {
        errdefer std.debug.print("std index: {s}\n", .{f.name});
        const entry = (try carried(arena, k)).?;
        var diags: diag.List = .{ .arena = arena };
        const src = try arena.create(diag.Source);
        src.* = try .init(arena, f.name, f.text);
        const whole = try parser.parseStd(arena, src, &diags);
        var lazy = try parser.parseStdSkipping(arena, src, entry, &diags);
        try std.testing.expectEqual(0, diags.items.items.len);
        var read: usize = 0;
        for (lazy.decls) |*d| if (d.* == .func) if (d.func.pending) |p| {
            const b = try parser.pendingBody(arena, src, d.func, &diags);
            try std.testing.expectEqual(p.open, b.start);
            d.func.body = b.stmts;
            d.func.body_incomplete = b.incomplete;
            d.func.pending = null;
            read += 1;
        };
        try std.testing.expectEqual(entry.skips.len, read);
        try std.testing.expectEqual(0, diags.items.items.len);
        // The tokens of each body, as the whole file's lexing gives them.
        const tokens = (try lexer.tokenize(arena, f.text)).tokens;
        for (entry.skips) |s| {
            const first = for (tokens, 0..) |t, i| {
                if (t.start == s[0]) break i;
            } else return error.TestUnexpectedResult;
            const span = (try lexer.tokenizeSpan(arena, f.text, s)).tokens;
            try std.testing.expectEqualSlices(lexer.Token, tokens[first..][0 .. span.len - 1], span[0 .. span.len - 1]);
        }
        try std.testing.expectEqualDeep(whole.imports, lazy.imports);
        try std.testing.expectEqualDeep(whole.decls, lazy.decls);
        lazy.name_uses = null;
        try std.testing.expectEqualDeep(whole, lazy);
    }
}

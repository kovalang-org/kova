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
//! Package files reuse the same index (`driver/spans.zig`), including test blocks.
//! A file whose parse has an error or needs a body to supply a repair is parsed whole.
//! In embedded `std` the bodies of `export fn` are always read too.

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
    /// A package file's world digests; `text` is not stored.
    digests: ?ast.Digests = null,
    /// Made without the parser's identifier list, which a build deriving
    /// fine keys needs: such a build reads the file again.
    unlisted: bool = false,
};

/// The index of each of `std_units.std_files` whose text is `texts`' (null where it has none).
pub fn make(arena: Allocator, texts: *const std_units.StdTexts) ![std_units.std_files.len]?Entry {
    const previous = parser.collect_identifiers;
    parser.collect_identifiers = true;
    defer parser.collect_identifiers = previous;
    const n = std_units.std_files.len;
    var files: [n]?ast.File = undefined;
    for (std_units.std_files, texts, &files) |f, text, *file| {
        var diags: diag.List = .{ .arena = arena };
        const src = try arena.create(diag.Source);
        src.* = try .init(arena, f.name, text);
        const tokens = (try lexer.tokenize(arena, text)).tokens;
        file.* = try parser.parseStdTokens(arena, src, tokens, &diags);
        // Only a package's own `debug_print`s are reported, by a release build.
        var reported = file.*.?;
        reported.debug_prints = &.{};
        if (diags.items.items.len > 0 or !plain(reported)) file.* = null;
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
    for (files, &out) |file, *entry| if (file) |tree| {
        entry.* = try indexFile(arena, tree, &waiting);
    };
    return out;
}

/// A package may be built against a different std, so keep all the uses its reach
/// could ask about. Embedded std knows the exact set of names at index time.
pub fn indexFile(arena: Allocator, tree: ast.File, waiting: ?*const std.StringHashMapUnmanaged(void)) !Entry {
    var skips: std.ArrayList([2]u32) = .empty;
    var collect: Collect = .{ .arena = arena, .waiting = waiting };
    // A package records even bare names. Size the reach list from the
    // parser's identifiers rather than copying it as it grows.
    if (waiting == null) try collect.out.ensureTotalCapacityPrecise(arena, tree.identifiers.len);
    decls: for (tree.decls, 0..) |d, k| {
        collect.decl = @intCast(k);
        try ast.walk(d, &collect);
        const span: [2]u32 = switch (d) {
            .func => |f| if (f.bodyless or f.local != null or f.body.len == 0 or (waiting != null and f.exported != null)) continue else .{ f.open, f.end },
            .@"test" => |t| if (waiting == null and t.body.len != 0) .{ t.open, t.end } else continue,
            else => continue,
        };
        // Before check lookup, c_names.literals registers constants for the C
        // compiler's assertions. A summary hit won't visit them again. Include
        // paths in patterns and interpolations, not just ordinary expressions.
        if (waiting == null and tree.uses_c) for (tree.qualified) |q| {
            if (q.at > span[0] and q.at < span[1] and std.mem.eql(u8, q.module, "c")) continue :decls;
        };
        try skips.append(arena, span);
    }
    return .{ .skips = skips.items, .qualified = tree.qualified, .identifiers = tree.identifiers, .uses_c = tree.uses_c, .names_lanes = tree.names_lanes, .uses = collect.out.items };
}

/// Whether the index can represent everything bodies report to the whole file.
pub fn plain(file: ast.File) bool {
    if (file.debug_prints.len + file.constant_shaped_types.len + file.cast_targets.len + file.range_draws.len + file.anon_errors.len + file.drain_ranges.len + file.powers.len + file.counters.len + file.if_lets.len > 0) return false;
    for (file.qualified) |q| if (q.repair != .none) return false;
    for (file.decls) |d| if (d == .func and d.func.local != null) return false;
    return true;
}

const Collect = struct {
    arena: Allocator,
    waiting: ?*const std.StringHashMapUnmanaged(void),
    decl: u32 = 0,
    out: std.ArrayList(ast.NameUse) = .empty,

    pub fn expr(c: *Collect, e: *const ast.Expr) error{OutOfMemory}!void {
        if (ast.NameUse.of(e, c.decl)) |x| if (c.waiting == null or c.waiting.?.contains(x.name)) try c.out.append(c.arena, x);
        try e.children(c);
    }
};

// The encoding `zig build` writes and `kova` reads: the count of files, then each file's
// offset in the data, `none` for one with no index; each file its flags, its skips, its
// names before `::`, identifiers and uses, each list its count first. Little-endian; a text is its
// length, a `u32`, then its bytes.
const none = std.math.maxInt(u32);

pub fn encode(arena: Allocator, entries: []const ?Entry) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    write(&out.writer, entries) catch return error.OutOfMemory;
    return out.written();
}

/// Write one package file straight into the store's reservation. An index
/// that doesn't fit simply leaves the file on the full parse path.
pub fn encodeOne(space: []u8, entry: Entry) ?[]const u8 {
    var out: std.Io.Writer = .fixed(space);
    write(&out, &.{entry}) catch return null;
    return out.buffered();
}

// Both writers retain the whole buffer, including the offset table.
fn write(w: *std.Io.Writer, entries: []const ?Entry) !void {
    try w.writeInt(u32, @intCast(entries.len), .little);
    const table = w.end;
    try w.splatByteAll(0, 4 * entries.len);
    for (entries, 0..) |entry, k| {
        const at: u32 = if (entry == null) none else @intCast(w.end);
        std.mem.writeInt(u32, w.buffered()[table + 4 * k ..][0..4], at, .little);
        const e = entry orelse continue;
        try w.writeByte(@as(u8, @intFromBool(e.uses_c)) | @as(u8, @intFromBool(e.names_lanes)) << 1 | @as(u8, @intFromBool(e.digests != null)) << 2 | @as(u8, @intFromBool(e.unlisted)) << 3);
        try putSpans(w, e.skips);
        try w.writeInt(u32, @intCast(e.qualified.len), .little);
        for (e.qualified) |q| {
            try w.writeInt(u32, q.at, .little);
            try putText(w, q.module);
        }
        try putSpans(w, e.identifiers);
        try w.writeInt(u32, @intCast(e.uses.len), .little);
        for (e.uses) |u| {
            // Reserve once for the declaration, kind and both counted strings.
            const row = try w.writableSlice(13 + u.name.len + u.prefix.len);
            std.mem.writeInt(u32, row[0..4], u.decl, .little);
            row[4] = @backingInt(u.kind);
            std.mem.writeInt(u32, row[5..9], @intCast(u.name.len), .little);
            @memcpy(row[9..][0..u.name.len], u.name);
            const prefix = row[9 + u.name.len ..];
            std.mem.writeInt(u32, prefix[0..4], @intCast(u.prefix.len), .little);
            if (u.prefix.len != 0) @memcpy(prefix[4..], u.prefix);
        }
        if (e.digests) |d| {
            try w.writeAll(&d.exterior);
            try w.writeInt(u32, @intCast(d.bodies.len), .little);
            try w.writeAll(std.mem.sliceAsBytes(d.bodies));
        }
    }
}

fn putSpans(w: *std.Io.Writer, spans: []const [2]u32) !void {
    try w.writeInt(u32, @intCast(spans.len), .little);
    try w.writeSliceEndian(u32, @ptrCast(spans), .little);
}

fn putText(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeInt(u32, @intCast(s.len), .little);
    try w.writeAll(s);
}

/// Whether one file's entry (`encodeOne`) was made without the identifier list.
pub fn unlisted(data: []const u8) bool {
    if (data.len < 9) return false;
    const at = std.mem.readInt(u32, data[4..8], .little);
    return at < data.len and data[at] & 8 != 0;
}

/// The index of file `k` in `data` (`encode`), its texts in `data`.
pub fn decode(arena: Allocator, data: []const u8, k: usize) !?Entry {
    var r: Reader = .{ .data = data, .at = 4 + 4 * k };
    r.at = r.int(u32);
    if (r.at == none) return null;
    const flags = r.data[r.at];
    if (flags & 8 != 0 and parser.collect_identifiers) return null;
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
    const digests: ?ast.Digests = if (flags & 4 == 0) null else digests: {
        const exterior = r.data[r.at..][0..16].*;
        r.at += 16;
        const bodies = try arena.alloc([16]u8, r.int(u32));
        @memcpy(std.mem.sliceAsBytes(bodies), r.data[r.at..][0 .. 16 * bodies.len]);
        r.at += 16 * bodies.len;
        break :digests .{ .exterior = exterior, .bodies = bodies, .text = "" };
    };
    return .{ .skips = skips, .qualified = qualified, .identifiers = ids, .uses_c = flags & 1 != 0, .names_lanes = flags & 2 != 0, .uses = uses, .digests = digests };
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
        const len = r.int(u32);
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

test "package spans preserve tests, identifiers inside interpolation and the whole file's reach" {
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const previous = parser.collect_identifiers;
    parser.collect_identifiers = true;
    defer parser.collect_identifiers = previous;
    const src: diag.Source = try .init(a, "example.test.kova",
        \\import std::testing
        \\fn show(n: u32) String {
        \\    return "${value(n)} }"
        \\}
        \\test "braces" {
        \\    // }
        \\    testing::expect(show(1) == "1 }")
        \\}
        \\
    );
    var diags: diag.List = .{ .arena = a };
    const tokens = (try lexer.tokenize(a, src.text)).tokens;
    const whole = try parser.parseIn(a, &src, tokens, &diags, .empty);
    const made = try indexFile(a, whole, null);
    try std.testing.expectEqual(2, made.skips.len);
    try std.testing.expect(made.uses.len > 0);
    const names = [_][]const u8{ "std", "testing", "show", "n", "u32", "String", "value", "n", "testing", "expect", "show" };
    try std.testing.expectEqual(names.len, made.identifiers.len);
    for (names, made.identifiers) |name, span| try std.testing.expectEqualStrings(name, src.text[span[0]..span[1]]);
    const bytes = try encode(a, &.{made});
    const space = try a.alloc(u8, bytes.len);
    try std.testing.expect(encodeOne(space[0 .. space.len - 1], made) == null);
    try std.testing.expectEqualSlices(u8, bytes, encodeOne(space, made).?);
    const entry = (try decode(a, space, 0)).?;
    try std.testing.expectEqualDeep(made, entry);
    const heads = try lexer.tokenizeSkipping(a, src.text, entry.skips);
    var lazy = try parser.parseSkipping(a, &src, heads.tokens, entry, &diags, false);
    for (lazy.decls) |*d| switch (d.*) {
        inline .func, .@"test" => |*f| {
            try std.testing.expectEqual(0, f.body.len);
            const body = try parser.pendingBody(a, &src, f.pending.?, f.start, f.end, &diags);
            f.body = body.stmts;
            f.pending = null;
        },
        else => unreachable,
    };
    lazy.name_uses = null;
    try std.testing.expectEqual(0, diags.items.items.len);
    try std.testing.expectEqualDeep(whole, lazy);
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
        src.in_std = true;
        const whole = try parser.parseStd(arena, src, &diags);
        var lazy = try parser.parseStdSkipping(arena, src, entry, &diags);
        try std.testing.expectEqual(0, diags.items.items.len);
        var read: usize = 0;
        for (lazy.decls) |*d| if (d.* == .func) if (d.func.pending) |p| {
            const b = try parser.pendingBody(arena, src, p, d.func.start, d.func.end, &diags);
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

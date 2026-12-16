//! Package keys at the boundary between declaration resolution and body checking.
//! Scan only the checker inputs for an exact lookup. Build the declaration
//! dictionary and ordered spelling fingerprints separately, on a new world.
const std = @import("std");
const A = std.mem.Allocator;
const checker = @import("../checker.zig");
const tables = @import("tables.zig");
const Table = tables.Table;
const fp = @import("fingerprints.zig");
const Fp = fp.Fp;
const store = @import("../store.zig");
const Key = store.Key;
const Builder = store.BodyKeyBuilder;
const Hash = store.BodyHash;
const wire = @import("world_manifest.zig");
pub const Manifest = wire.Manifest;
const compiler = @import("cache_options").compiler;

pub const Scan = struct {
    hint: Key,
    environment: Key,
    root: Key,
    files: []const wire.File,
    // In this invocation's written-signature and test order. Keep this
    // component separate for comparison across a declaration edit.
    written: []const Fp,
    tests: []const Fp,

    pub fn key(s: Scan, local: Fp) Key {
        return bodyKey(s.root, local);
    }
};

fn bodyKey(root: Key, local: Fp) Key {
    var h: Hash = .init(.{});
    h.update("package body");
    h.update(&root);
    h.update(&local);
    return h.finalResult();
}

fn strings(b: *Builder, list: []const []const u8) void {
    b.add(std.mem.asBytes(&list.len));
    for (list) |s| b.add(s);
}

fn package(b: *Builder, p: *const @import("../package.zig").Package) void {
    b.add(p.name);
    b.add(p.version);
    b.add(&.{@intFromBool(p.dep)});
    strings(b, p.public);
    strings(b, p.deps);
    // The selected dependency, not its machine cache directory or checkout.
    b.add(p.line);
    b.add(p.local orelse "");
    for ([_][]const @import("../package.zig").CItem{ p.c.libs, p.c.sources }) |items| {
        b.add(std.mem.asBytes(&items.len));
        for (items) |item| b.add(item.value);
    }
}

fn bodyStart(d: anytype) u32 {
    return if (d.marks.len == 0) d.start else @min(d.start, d.marks[0].start);
}

/// The bytes between body interiors, framed, and each function's and test's
/// own bytes from its marks to its `}`. A span that isn't a parser-proven
/// body gets no digest of its own: `scan` bypasses such a file.
pub fn fileDigests(a: A, text: []const u8, decls: []const @import("../ast.zig").Decl) !@import("../ast.zig").Digests {
    var exterior: Builder = .{};
    var bodies: std.ArrayList(Fp) = .empty;
    var pos: usize = 0;
    for (decls) |decl| switch (decl) {
        inline .func, .@"test" => |d, tag| {
            // A writable twin shares its original's bytes.
            if (tag == .func and d.synthetic_twin) continue;
            const start = bodyStart(d);
            if (start < pos or start > d.open or d.open >= d.end or d.end >= text.len) {
                try bodies.append(a, @splat(0));
                continue;
            }
            exterior.add(&store.bytesDigest(text[pos .. d.open + 1]));
            exterior.add(if (tag == .func) "function gap" else "test gap");
            pos = d.end;
            try bodies.append(a, store.bytesDigest(text[start .. d.end + 1]));
        },
        else => {},
    };
    exterior.add(&store.bytesDigest(text[pos..]));
    exterior.add("end file");
    return .{ .exterior = exterior.hash.digest(), .bodies = bodies.items, .text = text };
}

/// Only clean, closed-prefix checks. A diagnostic retry, a hoist out of a
/// body or an uncertain gap cannot certify the declaration environment.
/// The prefix is closed: link demand is recomputed, not a declaration input.
/// A test control (`KOVA_INTERNAL_STALE_WORLD=1`): leave the files' bytes
/// outside bodies out of the root, so a declaration edit keeps the world and
/// its hits go stale. Verification and the differentials must catch them.
pub var stale_exterior = false;

pub fn scan(a: A, table: *const Table, options: checker.CheckOptions, std_key: ?Key) !?Scan {
    if (options.purpose != .fast or options.facts_census != null) return null;
    const prefix = table.prefix orelse return null;
    const lib = prefix.leaves orelse return null;
    var fence = Builder.init(compiler, "package compatibility", "2");
    fence.add(options.target.name());
    fence.add(&.{ @backingInt(options.main_roots), @intFromBool(options.emit), @intFromBool(options.every), @intFromBool(options.require_std), @intFromBool(options.export_facts) });
    fence.add(if (std_key) |*k| k else "");
    for (lib.headers) |digest| fence.add(if (digest) |*d| d else "");
    var hint = Builder.init(compiler, "package lookup", "1");
    hint.add(options.target.name());
    hint.add(&.{ @backingInt(options.main_roots), @intFromBool(options.emit) });
    var exterior = Builder.init(compiler, "package exterior", "1");
    const files = table.list.files[0..table.units.len];
    const scopes = try a.alloc(wire.File, files.len);
    const written = try a.alloc(Fp, table.written.end - table.written.start);
    const tests = try a.alloc(Fp, table.test_io.len);
    var nf: usize = 0;
    var nt: usize = 0;
    var headers: std.AutoHashMapUnmanaged(*const @import("../c_header_table.zig").Table, Fp) = .empty;
    var qualified = try std.DynamicBitSetUnmanaged.initEmpty(a, if (files.len == 0) 0 else files[0].modules.paths.len);
    for (table.units, files, scopes) |unit, file, *out| {
        const src = unit.src;
        if (src.in_std or src.cast_probe != null or file.bad_imports.len != 0) return null;
        var origin: Builder = .{};
        origin.add(src.module);
        origin.add(src.name);
        origin.add(&.{ @intFromBool(src.root), @intFromBool(file.is_test_file), @intFromBool(src.own_lines) });
        out.origin = origin.hash.digest();
        var scope = origin;
        scope.add(&.{ @intFromBool(src.partial_module), @intFromBool(src.partial_package), @intFromBool(unit.typed != null), @intFromBool(src.package != null) });
        if (table.list.packages.get(src.package)) |p| package(&scope, p);
        strings(&scope, src.internals);
        // Use the same resolved modules as the fine key, including recovery
        // through a qualifier with no binder. Repetition is not new reach.
        qualified.unsetAll();
        for (file.qualified) |q| if (file.modules.find(q.module)) |m| {
            qualified.set(m);
        };
        for (file.modules.paths, file.binds, file.imports, 0..) |path, binder, imp, i| {
            if (imp == null and binder == null and !qualified.isSet(i)) continue;
            scope.add(path);
            scope.add(binder orelse "");
            scope.add(&.{@intFromBool(imp != null)});
        }
        if (file.c) |header| {
            const ct = if (header.table) |*ct| ct else return null;
            if (ct.errors.len != 0) return null;
            const cached = try headers.getOrPut(a, ct);
            if (!cached.found_existing) cached.value_ptr.* = try fp.headerFingerprint(ct);
            fence.add(header.prefix);
            fence.add(&cached.value_ptr.*);
            scope.add("C");
            scope.add(header.prefix);
            scope.add(&cached.value_ptr.*);
        }
        out.scope = scope.hash.digest();
        exterior.add(&out.scope);
        // A span index hit has them already; a file rewritten since doesn't.
        const digests = if (unit.file.digests) |d| (if (d.text.ptr == src.text.ptr and d.text.len == src.text.len) d.* else null) else null;
        const file_digests = digests orelse try fileDigests(a, src.text, unit.file.decls);
        if (!stale_exterior) exterior.add(&file_digests.exterior);
        var pos: usize = 0;
        var at: usize = 0;
        var body: Fp = undefined;
        for (unit.file.decls) |decl| switch (decl) {
            inline .func, .@"test" => |d, tag| {
                const is_fn = tag == .func;
                if (d.body_incomplete) return null;
                if (is_fn and (d.bodyless or d.local != null)) return null;
                const twin = is_fn and d.synthetic_twin;
                const start = bodyStart(d);
                if (start > d.open or d.open >= d.end or d.end >= src.text.len or src.text[d.open] != '{' or src.text[d.end] != '}') return null;
                if (twin) {
                    if (pos != d.end or nf == 0) return null;
                } else {
                    if (start < pos or at == file_digests.bodies.len) return null;
                    pos = d.end;
                    body = file_digests.bodies[at];
                    at += 1;
                }
                const loc = src.lineCol(start);
                var h: Hash = .init(.{});
                h.update(&out.origin);
                h.update(&.{ @intFromBool(is_fn), @intFromBool(twin) });
                h.update(std.mem.asBytes(&loc.line));
                h.update(std.mem.asBytes(&loc.col));
                h.update(&body);
                if (is_fn) {
                    written[nf] = h.digest();
                    nf += 1;
                } else {
                    tests[nt] = h.digest();
                    nt += 1;
                }
            },
            else => {},
        };
        if (at != file_digests.bodies.len) return null;
    }
    if (nf != written.len or nt != tests.len) return null;
    // The hint can select the wrong history. Only the fence and exact root
    // certify inputs; neither depends on the history found there.
    if (files.len != 0) {
        const modules = files[0].modules;
        if (modules.user == modules.paths.len) hint.add(files[0].src.name);
        for (modules.paths[modules.user..], modules.packages[modules.user..]) |path, p| {
            hint.add(path);
            if (p) |pkg| hint.add(pkg.version);
        }
    }
    const compatibility = fence.finish();
    exterior.add(&compatibility);
    return .{ .hint = hint.finish(), .environment = compatibility, .root = exterior.finish(), .files = scopes, .written = written, .tests = tests };
}

pub const Resolved = struct {
    manifest: Manifest,
    keys: fp.Keys,
};

/// The same implicit type hooks, paired methods, operator dependencies and
/// SCCs as fine keys. The prefix index is immutable under the fence, so the
/// only postings that can differ are the package overlay. Preserve order
/// (including duplicates) and distinguish an absent bucket from a digest.
pub fn resolve(a: A, table: *const Table, s: Scan) !Resolved {
    const g = try fp.fingerprints(a, table, true);
    return .{ .manifest = try manifest(a, g, table, s, null), .keys = try keys(g, table, s) };
}

/// K1 for every package body of the world. Any graph whose digests the root
/// binds will do: the fingerprint graph, or positions on an exact hit.
pub fn keys(g: *fp.Graph, table: *const Table, s: Scan) !fp.Keys {
    var out = try fp.Keys.init(g, s.root);
    for (s.written, out.bodies.items[0..s.written.len]) |local, *body| body.* = .{ .key = s.key(local), .roots = &.{} };
    for (s.tests, out.tests) |local, *body| body.* = .{ .key = s.key(local), .roots = &.{} };
    // A generated declaration has no parser span. Its source, once generated,
    // is added by Body.includeWrittenSource before specializing the template.
    for (table.written.end..g.n_sigs) |i| {
        var b = Builder.init(s.root, "package generated", "1");
        b.add(&g.digest(g.n_types + @as(u32, @intCast(i))));
        b.add(std.mem.asBytes(&table.sigAt(i).line));
        out.body(i).* = .{ .key = b.finish(), .roots = &.{} };
    }
    return out;
}

/// What a world change carried, for `KOVA_INTERNAL_CACHE_STATS`.
pub const Carry = struct {
    bodies: u32 = 0,
    carried: u32 = 0,
    spellings: u32 = 0,
};

/// The keys the previous world `old` published each body's result under,
/// for every body whose result there equals its result here: that world's
/// key function over its root, its positions and the same local digests.
/// The candidates of every name a body mentions decide what it resolves,
/// so a body keeps its result when its file's scope and its own signature's
/// closure are unchanged and it mentions no spelling whose ordered candidates
/// changed (`changedSpellings`). Anything else gets no key (`Body.unused`)
/// and recompiles: a position that moved but kept its closure translates;
/// a changed or ambiguous declaration poisons every key that hashes it.
pub fn carried(a: A, table: *const Table, s: Scan, old: Manifest, current: Manifest, t: wire.Translation, stats: *Carry) !fp.Keys {
    const back = try a.alloc(?u32, current.rows.len);
    @memset(back, null);
    for (t.slots, 0..) |slot, i| if (slot) |j| {
        back[j] = @intCast(i);
    };
    const g = try fp.positional(a, table);
    for (g.runs()) |run| for (g.fp[run.start..run.end], run.start..) |*d, v| {
        const j = current.rowOf(@intCast(v)) orelse continue;
        d.* = if (back[j]) |i| fp.position(old.vertexOf(i)) else fp.changed(@intCast(v));
    };
    var at_old = s;
    at_old.root = old.root;
    var out = try keys(g, table, at_old);
    for (table.written.end..g.n_sigs) |i| {
        if (fp.unposition(g.fp[g.n_types + i]) == null) out.body(i).* = .unused;
    }
    var scopes: std.AutoHashMapUnmanaged(Fp, ?Fp) = .empty;
    for (old.files) |f| {
        const slot = try scopes.getOrPut(a, f.origin);
        slot.value_ptr.* = if (slot.found_existing) null else f.scope;
    }
    const changes = try changedSpellings(a, old, current);
    stats.spellings = @intCast(changes.count());
    // A top-level change matters to a file that sees its module.
    const modules = if (table.units.len == 0) null else table.list.files[0].modules;
    var visible = try std.DynamicBitSetUnmanaged.initEmpty(a, if (modules) |m| m.paths.len else 0);
    var spellings: Spellings = .empty;
    var ranges: std.ArrayList([2]u32) = .empty;
    var nf: usize = 0;
    var nt: usize = 0;
    for (table.units, s.files, 0..) |unit, file, k_file| {
        const before = (scopes.get(file.origin) orelse null) orelse null;
        const same = if (before) |scope| std.mem.eql(u8, &scope, &file.scope) else false;
        ranges.clearRetainingCapacity();
        for (unit.file.decls) |decl| switch (decl) {
            inline .func, .@"test" => |d| try ranges.append(a, .{ bodyStart(d), d.end }),
            else => {},
        };
        const dirty = if (!same) null else dirty: {
            spellings.clearRetainingCapacity();
            var names = changes.global.keyIterator();
            while (names.next()) |name| try spellings.put(a, name.*, {});
            if (changes.scoped.items.len != 0) {
                _ = fp.visibleFrom(&visible, table.list.files[0..table.units.len], &table.list.files[k_file], unit.src);
                for (changes.scoped.items) |c| {
                    const m = modules.?.by_path.get(c.module) orelse continue;
                    if (visible.isSet(m)) try spellings.put(a, c.spelling, {});
                }
            }
            break :dirty try mentions(a, unit.src.text, ranges.items, &spellings);
        };
        var k: usize = 0;
        for (unit.file.decls) |decl| {
            if (decl != .func and decl != .@"test") continue;
            const clean = if (dirty) |list| !list[k] else false;
            k += 1;
            switch (decl) {
                .func => {
                    const i = table.written.start + nf;
                    nf += 1;
                    if (!clean or fp.unposition(g.fp[g.n_types + i]) == null) out.body(i).* = .unused;
                    stats.carried += @intFromBool(out.body(i).publishable);
                },
                .@"test" => {
                    nt += 1;
                    if (!clean) out.tests[nt - 1] = .unused;
                    stats.carried += @intFromBool(clean);
                },
                else => {},
            }
        }
    }
    stats.bodies = @intCast(nf + nt);
    return out;
}

const Spellings = std.StringHashMapUnmanaged(void);

/// Spellings whose candidates differ between two worlds, a bucket present
/// on one side only included: `global` for attached functions, which every
/// file sees, and `scoped` for top-level declarations, by the modules whose
/// declarations of that spelling changed. Only a spelling the lexer reads
/// as one word can be an identifier a body mentions.
const Changes = struct {
    global: Spellings = .empty,
    scoped: std.ArrayList(struct { spelling: []const u8, module: []const u8 }) = .empty,

    fn count(c: *const Changes) usize {
        return c.global.count() + c.scoped.items.len;
    }

    fn note(c: *Changes, a: A, name: []const u8, attached: bool) !void {
        const cut = if (attached) null else std.mem.indexOfScalar(u8, name, 0);
        if (cut == null) {
            if (word(name)) try c.global.put(a, name, {});
            return;
        }
        if (word(name[0..cut.?])) try c.scoped.append(a, .{ .spelling = name[0..cut.?], .module = name[cut.? + 1 ..] });
    }
};

fn changedSpellings(a: A, old: Manifest, current: Manifest) !Changes {
    var out: Changes = .{};
    for ([_]bool{ false, true }) |attached| {
        var before: std.StringHashMapUnmanaged(Fp) = .empty;
        defer before.deinit(a);
        for (old.buckets, 0..) |b, i| if ((i >= old.top) == attached) {
            try before.put(a, old.spelling(i), b.ordered);
        };
        for (current.buckets, 0..) |b, i| if ((i >= current.top) == attached) {
            const name = current.spelling(i);
            const same = if (before.fetchRemove(name)) |e| std.mem.eql(u8, &e.value, &b.ordered) else false;
            if (!same) try out.note(a, name, attached);
        };
        var rest = before.keyIterator();
        while (rest.next()) |name| try out.note(a, name.*, attached);
    }
    return out;
}

fn identChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn word(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |c| if (!identChar(c)) return false;
    return true;
}

/// Up to this many changed spellings, search for each one; past it, read
/// each body's words once.
const sparse = 8;

/// Which `ranges` (sorted inclusive offsets; a twin repeats its original's)
/// contain a whole word spelled as one of `spellings`. Every identifier the
/// parser records, inside `${…}` too, is such a word in the source bytes;
/// so is a word in a comment or a string, which costs only a miss.
fn mentions(a: A, text: []const u8, ranges: []const [2]u32, spellings: *const Spellings) ![]bool {
    const out = try a.alloc(bool, ranges.len);
    @memset(out, false);
    if (spellings.count() == 0 or ranges.len == 0) return out;
    if (spellings.count() <= sparse) {
        const end = ranges[ranges.len - 1][1] + 1;
        var it = spellings.keyIterator();
        while (it.next()) |name| {
            var search: Search = .init(name.*);
            var at: usize = ranges[0][0];
            while (search.next(text[0..end], at)) |p| {
                at = p + 1;
                if (p > 0 and identChar(text[p - 1])) continue;
                if (p + name.len < text.len and identChar(text[p + name.len])) continue;
                // The last range starting at or before p, and any twin before it.
                var lo: usize = 0;
                var hi = ranges.len;
                while (lo < hi) {
                    const mid = (lo + hi) / 2;
                    if (ranges[mid][0] <= p) lo = mid + 1 else hi = mid;
                }
                if (lo == 0 or p > ranges[lo - 1][1]) continue;
                var k = lo - 1;
                while (true) {
                    out[k] = true;
                    if (k == 0 or ranges[k - 1][0] != ranges[k][0]) break;
                    k -= 1;
                }
            }
        }
        return out;
    }
    // Most words aren't changed spellings: test a word's length and end
    // bytes against a bit filter before hashing it.
    var filter: [1024]u64 = @splat(0);
    var it = spellings.keyIterator();
    while (it.next()) |name| {
        const b = sketch(name.len, name.*[0], name.*[name.len - 1]);
        filter[b >> 6] |= @as(u64, 1) << @intCast(b & 63);
    }
    for (ranges, out) |r, *hit| {
        var i: usize = r[0];
        while (i <= r[1]) {
            if (!ident[text[i]]) {
                i += 1;
                continue;
            }
            const from = i;
            while (i < text.len and ident[text[i]]) i += 1;
            const b = sketch(i - from, text[from], text[i - 1]);
            if (filter[b >> 6] & (@as(u64, 1) << @intCast(b & 63)) == 0) continue;
            if (spellings.contains(text[from..i])) {
                hit.* = true;
                break;
            }
        }
    }
    return out;
}

fn sketch(len: usize, first: u8, last: u8) u16 {
    return @truncate(len *% 0x9e5 +% @as(usize, first) *% 0x2f +% @as(usize, last) *% 0x1f3);
}

const ident: [256]bool = blk: {
    var table: [256]bool = undefined;
    for (&table, 0..) |*t, c| t.* = identChar(c);
    break :blk table;
};

/// Boyer-Moore-Horspool with one table per spelling: most spellings are rare.
const Search = struct {
    needle: []const u8,
    skip: [256]u8,

    fn init(needle: []const u8) Search {
        var s: Search = .{ .needle = needle, .skip = @splat(@intCast(@min(needle.len, 255))) };
        for (needle[0 .. needle.len - 1], 0..) |c, i| s.skip[c] = @intCast(@min(needle.len - 1 - i, 255));
        return s;
    }

    fn next(s: *const Search, text: []const u8, from: usize) ?usize {
        const n = s.needle.len;
        var i = from;
        while (i + n <= text.len) {
            const last = text[i + n - 1];
            if (last == s.needle[n - 1] and std.mem.eql(u8, text[i..][0 .. n - 1], s.needle[0 .. n - 1])) return i;
            i += s.skip[last];
        }
        return null;
    }
};

/// The dictionary and ordered candidates of a world: needs the fingerprint graph.
/// `index`: the fine keys' candidate index over the same files, if built.
pub fn manifest(a: A, g: *fp.Graph, table: *const Table, s: Scan, index: ?fp.Index) !Manifest {
    const runs = g.runs();
    var prefix: [3]u32 = undefined;
    var counts: [3]u32 = undefined;
    var total: u32 = 0;
    var last: u32 = 0;
    for (runs, 0..) |r, i| {
        prefix[i] = r.start - last;
        counts[i] = r.end - r.start;
        total += counts[i];
        last = r.end;
    }
    const rows = try a.alloc(wire.Row, total);
    var at: usize = 0;
    for (runs) |r| for (r.start..r.end) |v| {
        rows[at] = .{ .logical = g.logical(@intCast(v)), .closure = g.fp[v] };
        at += 1;
    };
    const files = table.list.files[0..s.files.len];
    const idx = if (index) |shared| shared else try fp.buildIndex(a, table, files);
    // A top-level bucket per spelling and module (`spelling\x00module`): a
    // file sees only some modules' declarations. Attached functions are
    // seen everywhere: one bucket per spelling.
    var buckets: std.ArrayList(wire.Bucket) = .empty;
    var names: std.ArrayList(u8) = .empty;
    var modules: std.ArrayList(u32) = .empty;
    var top: u32 = 0;
    var it = idx.top.own.iterator();
    while (it.next()) |entry| {
        modules.clearRetainingCapacity();
        for (entry.value_ptr.items) |candidate| {
            if (std.mem.indexOfScalar(u32, modules.items, candidate.module) == null) try modules.append(a, candidate.module);
        }
        for (modules.items) |m| {
            try names.appendSlice(a, entry.key_ptr.*);
            try names.append(a, 0);
            try names.appendSlice(a, files[0].modules.paths[m]);
            var b: Builder = .{};
            for (entry.value_ptr.items) |candidate| if (candidate.module == m) {
                b.add(&.{ @intFromBool(candidate.public), @intFromBool(candidate.test_file), @intFromBool(candidate.in_std) });
                b.add(&g.fp[candidate.vertex]);
            };
            try buckets.append(a, .{ .ordered = b.hash.digest(), .end = @intCast(names.items.len) });
            top += 1;
        }
    }
    var attached = idx.attached.own.iterator();
    while (attached.next()) |entry| {
        try names.appendSlice(a, entry.key_ptr.*);
        var b: Builder = .{};
        for (entry.value_ptr.items) |v| b.add(&g.fp[v]);
        try buckets.append(a, .{ .ordered = b.hash.digest(), .end = @intCast(names.items.len) });
    }
    // A test's implicit Io and header-visible exports have no spelling in
    // the body. A change to either vetoes even a spelling-independent carry.
    var fence = Builder.init(s.environment, "implicit inputs", "1");
    for (table.io_exports) |ex| fence.add(&g.digest(g.n_types + ex.sig));
    for (table.test_io) |io| {
        const i = if (io) |t| t.namedIndex() else null;
        fence.add(if (i) |v| &g.digest(v) else "");
    }
    return .{ .root = s.root, .fence = fence.finish(), .prefix = prefix, .counts = counts, .rows = rows, .files = s.files, .top = top, .buckets = buckets.items, .names = names.items };
}

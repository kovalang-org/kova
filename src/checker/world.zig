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
        var h: Hash = .init(.{});
        h.update("package body");
        h.update(&s.root);
        h.update(&local);
        return h.finalResult();
    }
};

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
            exterior.add(text[pos .. d.open + 1]);
            exterior.add(if (tag == .func) "function gap" else "test gap");
            pos = d.end;
            var h: Hash = .init(.{});
            h.update(text[start .. d.end + 1]);
            try bodies.append(a, h.digest());
        },
        else => {},
    };
    exterior.add(text[pos..]);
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
    var fence = Builder.init(compiler, "package compatibility", "1");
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
    var headers: std.AutoHashMapUnmanaged(*const @import("../c_header.zig").Table, Fp) = .empty;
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
        if (src.package) |p| package(&scope, p);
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
    const buckets = try a.alloc(wire.Bucket, idx.top.own.count() + idx.attached.own.count());
    var names: std.ArrayList(u8) = .empty;
    at = 0;
    inline for (.{ idx.top.own, idx.attached.own }, 0..) |map, side| {
        var it = map.iterator();
        while (it.next()) |entry| {
            try names.appendSlice(a, entry.key_ptr.*);
            var b: Builder = .{};
            for (entry.value_ptr.items) |candidate| {
                if (side == 0) {
                    b.add(files[0].modules.paths[candidate.module]);
                    b.add(&.{ @intFromBool(candidate.public), @intFromBool(candidate.test_file), @intFromBool(candidate.in_std) });
                }
                const v = if (side == 0) candidate.vertex else candidate;
                b.add(&g.fp[v]);
            }
            buckets[at] = .{ .ordered = b.hash.digest(), .end = @intCast(names.items.len) };
            at += 1;
        }
    }
    // A test's implicit Io and header-visible exports have no spelling in
    // the body. A change to either vetoes even a spelling-independent carry.
    var fence = Builder.init(s.environment, "implicit inputs", "1");
    for (table.io_exports) |ex| fence.add(&g.digest(g.n_types + ex.sig));
    for (table.test_io) |io| {
        const i = if (io) |t| t.namedIndex() else null;
        fence.add(if (i) |v| &g.digest(v) else "");
    }
    return .{ .root = s.root, .fence = fence.finish(), .prefix = prefix, .counts = counts, .rows = rows, .files = s.files, .top = idx.top.own.count(), .buckets = buckets, .names = names.items };
}

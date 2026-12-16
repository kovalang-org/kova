//! Controlled edits against one read-only standard library prefix.
const std = @import("std");
const t = std.testing;
const A = std.mem.Allocator;
const checker = @import("../checker.zig");
const diag = @import("../diag.zig");
const parser = @import("../parser.zig");
const fp = @import("fingerprints.zig");
const world = @import("world.zig");
const wire = @import("world_manifest.zig");
const Key = @import("../store.zig").Key;

const Input = struct {
    text: []const u8,
    path: []const u8 = "src/app.kova",
    dir: []const u8 = "checkout",
    dep: []const u8 = "data",
    header: ?[]const u8 = null,
    version: []const u8 = "",
    public: []const []const u8 = &.{},
    internals: []const []const u8 = &.{},
    options: bool = false,
    /// The world this one follows: what the change carries from it.
    previous: ?*const Snapshot = null,
};
const Snapshot = struct {
    scan: world.Scan,
    manifest: world.Manifest,
    keys: []const fp.Body,
    fine: []const fp.Body,
    recipe: ?Key,
    carried: ?[]const fp.Body = null,
};

fn snapshot(a: A, prefix: checker.StdPrefix, std_modules: []const []const u8, in: Input) !Snapshot {
    const pkg = try a.create(@import("../package.zig").Package);
    pkg.* = .{ .name = "app", .version = in.version, .dep = false, .dir = in.dir, .deps = try a.dupe([]const u8, &.{in.dep}), .public = in.public };
    var src = try diag.Source.init(a, in.path, in.text);
    src.module = "app";
    src.package = .root;
    src.internals = in.internals;
    var diags: diag.List = .{ .arena = a };
    var unit: checker.Unit = .{ .src = &src, .file = try parser.parse(a, &src, &diags) };
    const options: checker.CheckOptions = .{ .purpose = .fast, .std_prefix = prefix, .require_std = true, .packages = .{ .root = pkg } };
    if (in.header) |name| {
        const h = try a.create(@import("../checked.zig").Header);
        h.* = .{ .prefix = "app", .path = in.dir, .shown = "c.h", .table = .{ .target = options.target, .symbols = try a.dupe([]const u8, &.{name}) } };
        unit.c = h;
    }
    const pass = try checker.passOne(a, &.{unit}, std_modules, &diags, options, prefix.table);
    for (diags.items.items) |d| std.debug.print("{s}: {s}\n", .{ d.name, d.message });
    try t.expectEqual(0, diags.items.items.len);
    const p = pass.?;
    defer p.deinit();
    const table = &p.table;
    const s = (try world.scan(a, table, options, null)).?;
    if (in.options) {
        // Each option and the library identity is part of the exact world.
        var other = options;
        other.emit = true;
        try different(s.root, (try world.scan(a, table, other, null)).?.root);
        other = options;
        other.every = true;
        try different(s.root, (try world.scan(a, table, other, null)).?.root);
        other = options;
        other.main_roots = .commands;
        try different(s.root, (try world.scan(a, table, other, null)).?.root);
        try different(s.root, (try world.scan(a, table, options, @splat(7))).?.root);
        for (@import("../target.zig").Target.all) |target| if (!std.mem.eql(u8, target.name(), options.target.name())) {
            other = options;
            other.target = target;
            try different(s.root, (try world.scan(a, table, other, null)).?.root);
        };
    }
    var resolved = try world.resolve(a, table, s);
    const m = resolved.manifest;
    const bytes = try m.encode(a);
    try t.expect(world.Manifest.decode(s.root, bytes[0 .. bytes.len - 1]) == null);
    try t.expect(world.Manifest.decode(s.hint, bytes) == null);
    const decoded = world.Manifest.decode(s.root, bytes).?;
    try t.expectEqualSlices(u8, bytes, try decoded.encode(a));
    const fine = try fp.build(a, table, table.units, table.list.files[0..1], options.target, null, false, null, null);
    if (s.written.len != 0 and table.sigAt(table.written.start).type_params.len != 0) {
        try resolved.keys.instance(table.written.start, &.{.u32});
        try resolved.keys.instance(table.written.start, &.{.u64});
    }
    const recipe = if (table.nominal.start != table.nominal.end)
        (try @import("../result_hashes.zig").recipeKey(&resolved.keys, &.{.ofNamed(table.nominal.start)})).key
    else
        null;
    var carried: ?[]const fp.Body = null;
    if (in.previous) |before| if (try before.manifest.translation(a, decoded)) |translation| {
        var stats: world.Carry = .{};
        carried = (try world.carried(a, table, s, before.manifest, decoded, translation, &stats)).bodies.items;
    };
    return .{ .recipe = recipe, .scan = s, .manifest = decoded, .keys = resolved.keys.bodies.items, .fine = fine.bodies.items, .carried = carried };
}

/// The oracle: a body a change carries must keep its fine key, and it is
/// looked up under the key the previous world gave the same body. Returns
/// which written bodies carried.
fn carries(a: A, prefix: checker.StdPrefix, std_modules: []const []const u8, before: *const Snapshot, in: Input) ![]bool {
    var next = in;
    next.previous = before;
    const after = try snapshot(a, prefix, std_modules, next);
    const carried = after.carried orelse return &.{};
    const out = try a.alloc(bool, after.scan.written.len);
    for (out, carried[0..out.len], after.fine[0..out.len]) |*kept, old, fine| {
        kept.* = old.publishable;
        if (!old.publishable) continue;
        const j = for (before.keys[0..before.scan.written.len], 0..) |k, j| {
            if (std.mem.eql(u8, &k.key, &old.key)) break j;
        } else continue;
        try t.expectEqual(before.fine[j].key, fine.key);
    }
    return out;
}

fn different(x: anytype, y: @TypeOf(x)) !void {
    try t.expect(!std.meta.eql(x, y));
}

fn changed(a: A, old: world.Manifest, new: world.Manifest, expected: []const []const u8) !void {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    for ([_]world.Manifest{ old, new }, [_]world.Manifest{ new, old }) |left, right| {
        outer: for (left.buckets, 0..) |b, i| {
            const name = left.spelling(i);
            for (right.buckets, 0..) |other, j| {
                if ((i < left.top) != (j < right.top)) continue;
                if (std.mem.eql(u8, name, right.spelling(j)) and std.meta.eql(b.ordered, other.ordered)) continue :outer;
            }
            // A top-level bucket is per module: `spelling\x00module`.
            try names.put(a, name[0 .. std.mem.indexOfScalar(u8, name, 0) orelse name.len], {});
        }
    }
    try t.expectEqual(expected.len, names.count());
    for (expected) |name| try t.expect(names.contains(name));
}

pub fn edits(a: A, prefix: checker.StdPrefix, std_modules: []const []const u8) !void {
    const before = parser.collect_identifiers;
    parser.collect_identifiers = true; // the independent fine-key oracle only
    defer parser.collect_identifiers = before;
    const header = "pub fn read() u32 { return ";
    const rest = " }\npub fn use() u32 { return read() }\n";
    const source = header ++ "1" ++ rest;
    const base = try snapshot(a, prefix, std_modules, .{ .text = source, .options = true });
    const fresh = try snapshot(a, prefix, std_modules, .{ .text = source, .dir = "other" });
    try t.expectEqual(base.scan.root, fresh.scan.root);
    try t.expectEqual(base.keys[0].key, fresh.keys[0].key);
    const edit = try snapshot(a, prefix, std_modules, .{ .text = header ++ "1 + 1" ++ rest });
    try t.expectEqual(base.scan.root, edit.scan.root);
    try different(base.keys[0].key, edit.keys[0].key);
    try t.expectEqual(base.keys[1].key, edit.keys[1].key);
    try changed(a, base.manifest, edit.manifest, &.{});
    const moved = try snapshot(a, prefix, std_modules, .{ .text = header ++ "1\n" ++ rest });
    try t.expectEqual(base.scan.root, moved.scan.root);
    try t.expectEqualSlices(u8, try base.manifest.encode(a), try moved.manifest.encode(a));
    try different(base.keys[1].key, moved.keys[1].key);
    for ([_]Input{
        .{ .text = source, .path = "src/other.kova" },
        .{ .text = source, .dep = "other" },
        .{ .text = "import std::math\n" ++ source },
        .{ .text = header ++ "std::math::max(1, 2)" ++ rest },
        .{ .text = source ++ "// exterior\n" },
        .{ .text = source, .version = "1.0.1" },
        .{ .text = source, .public = &.{"app"} },
        .{ .text = source, .internals = &.{"std::tls"} },
    }) |in| try different(base.scan.root, (try snapshot(a, prefix, std_modules, in)).scan.root);
    const decl = try snapshot(a, prefix, std_modules, .{ .text = "pub fn read() u64 { return 1" ++ rest });
    try t.expectEqual(base.scan.hint, decl.scan.hint);
    try t.expectEqual(base.manifest.fence, decl.manifest.fence);
    try different(base.scan.root, decl.scan.root);
    try changed(a, base.manifest, decl.manifest, &.{"read"});
    try different(base.fine[1].key, decl.fine[1].key);
    const more = try snapshot(a, prefix, std_modules, .{ .text = source ++ "pub fn other() {}\n" });
    try changed(a, base.manifest, more.manifest, &.{"other"});
    try t.expectEqual(base.fine[1].key, more.fine[1].key);
    const c1 = try snapshot(a, prefix, std_modules, .{ .text = "import c\n" ++ source, .header = "first" });
    const c2 = try snapshot(a, prefix, std_modules, .{ .text = "import c\n" ++ source, .header = "second" });
    try different(c1.scan.root, c2.scan.root);
    try t.expect(try c1.manifest.translation(a, c2.manifest) == null);

    const earlier = try snapshot(a, prefix, std_modules, .{ .text = "pub fn other() {}\n" ++ source });
    const first = base.manifest.prefix[1];
    const ref = base.manifest.reference(.sig, first).?;
    const translated = (try base.manifest.translation(a, earlier.manifest)).?;
    try t.expectEqual(first + 1, translated.index(.sig, ref).?);
    try t.expectEqual(0, translated.index(.sig, base.manifest.reference(.sig, 0).?).?);
    try t.expect(translated.index(.ty, ref) == null);
    try t.expect((try base.manifest.translation(a, decl.manifest)).?.index(.sig, ref) == null);
    var duplicate = base.manifest;
    const rows = try a.dupe(wire.Row, duplicate.rows);
    rows[1] = rows[0];
    duplicate.rows = rows;
    try t.expect((try base.manifest.translation(a, duplicate)).?.index(.sig, ref) == null);
    try t.expect((try duplicate.translation(a, base.manifest)).?.index(.sig, ref) == null);

    // Adding a second candidate for a spelling that used to resolve only
    // through the prefix (or had no result) is a change even without a read.
    const calls = "pub fn probe() u32 { return missing() }\n";
    const absent = try snapshot(a, prefix, std_modules, .{ .text = calls });
    const added = try snapshot(a, prefix, std_modules, .{ .text = calls ++ "fn missing() u32 { return 5 }\n" });
    try changed(a, absent.manifest, added.manifest, &.{"missing"});
    try different(absent.fine[0].key, added.fine[0].key);
    const receivers =
        \\pub struct A { n: u32 }
        \\pub struct B { n: u32 }
        \\pub fn probe(id: u32, a: A) u32 { return a.value() }
        \\#also_mut
        \\fn (a: A).value() u32 in a { return a.n }
        \\
    ;
    const pair = try snapshot(a, prefix, std_modules, .{ .text = receivers });
    const overloaded = try snapshot(a, prefix, std_modules, .{ .text = receivers ++ "fn (b: B).value() u32 { return b.n }\n" });
    try different(pair.keys[1].key, pair.keys[2].key);
    try changed(a, pair.manifest, overloaded.manifest, &.{"value"});
    try different(pair.fine[0].key, overloaded.fine[0].key);
    const one = try snapshot(a, prefix, std_modules, .{ .path = "src/app.test.kova", .text = "test \"case\" { }\n" });
    const two = try snapshot(a, prefix, std_modules, .{ .path = "src/app.test.kova", .text = "test \"case\" { panic(\"bad\") }\n" });
    try t.expectEqual(one.scan.root, two.scan.root);
    try different(one.scan.key(one.scan.tests[0]), two.scan.key(two.scan.tests[0]));
    const with_io = try snapshot(a, prefix, std_modules, .{ .path = "src/app.test.kova", .text = "import std\ntest \"case\"(io: std::Io) {}\n" });
    try different(one.manifest.fence, with_io.manifest.fence);

    const generic = "pub fn id<T>(v: T) T { return v }\n";
    const original = try snapshot(a, prefix, std_modules, .{ .text = generic });
    const variant = try snapshot(a, prefix, std_modules, .{ .text = "pub fn id<T>(v: T) T {  return v }\n" });
    try t.expectEqual(original.scan.root, variant.scan.root);
    try different(original.keys[1].key, variant.keys[1].key);
    try different(original.keys[1].key, original.keys[2].key);
    const hooks =
        \\pub struct Number { n: u32 }
        \\pub fn probe(id: u32, n: Number) Number { return n + n }
        \\
    ;
    const plain = try snapshot(a, prefix, std_modules, .{ .text = hooks });
    const op = try snapshot(a, prefix, std_modules, .{ .text = hooks ++ "fn (a: Number) + (b: Number) Number { return a }\n" });
    try different(plain.fine[0].key, op.fine[0].key);
    try different(plain.manifest.rows[0].closure, op.manifest.rows[0].closure);
    try different(plain.recipe.?, op.recipe.?);
    const generated = try snapshot(a, prefix, std_modules, .{ .text = "import std::serde\nstruct User implements serde::Serialize { id: u32 = 7 #key(\"id\") }\n" });
    try t.expect(generated.keys.len > 0);
    var written = generated.keys[0];
    written.includeWrittenSource("first");
    try different(written.key, generated.keys[0].key);
    // Fine keys sort candidate digests; the manifest is deliberately more
    // conservative for lookups whose first candidate matters.
    const types = "pub struct A { n: u32 }\npub struct B { n: u32 }\npub fn probe(id: u32, a: A) u32 { return a.value() }\n";
    const left = "fn (a: A).value() u32 { return a.n }\n";
    const right = "fn (b: B).value() u32 { return b.n }\n";
    const ab = try snapshot(a, prefix, std_modules, .{ .text = types ++ left ++ right });
    const ba = try snapshot(a, prefix, std_modules, .{ .text = types ++ right ++ left });
    try changed(a, ab.manifest, ba.manifest, &.{"value"});
    try t.expectEqual(ab.fine[0].key, ba.fine[0].key);

    // What a declaration change carries, against the fine keys.
    try t.expectEqualSlices(bool, &.{ false, false }, try carries(a, prefix, std_modules, &base, .{ .text = "pub fn read() u64 { return 1" ++ rest }));
    try t.expectEqualSlices(bool, &.{ true, true, false }, try carries(a, prefix, std_modules, &base, .{ .text = source ++ "pub fn other() {}\n" }));
    try t.expectEqualSlices(bool, &.{ false, true, true }, try carries(a, prefix, std_modules, &base, .{ .text = "pub fn other() {}\n" ++ source }));
    // A declaration after the last body.
    try t.expectEqualSlices(bool, &.{ true, true }, try carries(a, prefix, std_modules, &base, .{ .text = source ++ "pub struct Tail { n: u32 }\n" }));
    try t.expectEqualSlices(bool, &.{ false, false }, try carries(a, prefix, std_modules, &absent, .{ .text = calls ++ "fn missing() u32 { return 5 }\n" }));
    _ = try carries(a, prefix, std_modules, &pair, .{ .text = receivers ++ "fn (b: B).value() u32 { return b.n }\n" });
    _ = try carries(a, prefix, std_modules, &plain, .{ .text = hooks ++ "fn (a: Number) + (b: Number) Number { return a }\n" });
    _ = try carries(a, prefix, std_modules, &ab, .{ .text = types ++ right ++ left });
    const interpolated = "pub const WIDTH: u32 = 1\npub fn show() String { return \"${WIDTH}\" }\npub fn other() u32 { return 2 }\n";
    const shown = try snapshot(a, prefix, std_modules, .{ .text = interpolated });
    try t.expectEqualSlices(bool, &.{ false, true }, try carries(a, prefix, std_modules, &shown, .{ .text = "pub const WIDTH: u32 = 2\npub fn show() String { return \"${WIDTH}\" }\npub fn other() u32 { return 2 }\n" }));
    // Past a few changed spellings each body's words are read instead.
    const many = "pub fn p0() {}\npub fn p1() {}\npub fn p2() {}\npub fn p3() {}\npub fn p4() {}\npub fn p5() {}\npub fn p6() {}\npub fn p7() {}\npub fn p8() {}\n";
    const broad = try carries(a, prefix, std_modules, &shown, .{ .text = "pub const WIDTH: u32 = 2\npub fn show() String { return \"${WIDTH}\" }\npub fn other() u32 { return 2 }\n" ++ many });
    try t.expectEqualSlices(bool, &.{ false, true }, broad[0..2]);

    parser.collect_identifiers = false;
    const no_tape = try snapshot(a, prefix, std_modules, .{ .text = source });
    try t.expectEqualSlices(u8, try base.manifest.encode(a), try no_tape.manifest.encode(a));
    try t.expectEqual(base.keys[1].key, no_tape.keys[1].key);
}

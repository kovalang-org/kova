//! What a build reaches of `std`, part by part (src/design/build.md, Implementation): a
//! module of `std` is reached where a file of the build names it, and a file of `std`'s names
//! count only from the parts of it the build can use. A part that waits for a module the
//! build doesn't reach is left out of the build's tree (`filtered`), and what it names isn't
//! reached through it:
//! - an `implements` entry that names another module's interface, as `serde::Serialize` on
//!   `List`'s line, until that module is reached: nothing names the interface before;
//! - a function whose header names another module, as `fn (v: String).serialize(s: mut
//!   serde::Serializer)` or `fn expect_wire<T: serde::Serialize …>(…)`, until that module is
//!   reached or the build writes its name: only a call or a value names a function. And one
//!   with a parameter of that module's type waits for the module even so, unless a type of a
//!   module reached implements that type, an interface, whose value would be one: nothing
//!   else gives the value.
//! So `List`'s serde stays out of a build that names no serde, and `std::serde` with it, and a
//! build that names it, directly, in full (`std::serde::…`) or through a module of `std` or a
//! dependency, has all of it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const Unit = @import("checker.zig").Unit;

/// A type of a module of `std`, by its index in the list `partsOf` is given, and its name.
pub const Need = struct {
    module: u32,
    name: []const u8,
};

/// A part of a file that may wait for a module: entry `entry` of declaration `decl`'s line,
/// or function `decl` where `entry` is null.
pub const Part = struct {
    decl: u32,
    entry: ?u32,
    /// An entry's interface; a function's parameter types of other modules.
    needs: []const Need,
    /// The other modules a function's header names, beside the root.
    header: []const u32 = &.{},
    /// A function's name, which a build that writes it can call.
    name: []const u8 = "",
    attached: bool = false,
    /// The modules it names, reached once it is live.
    names: []const u32 = &.{},
    live: bool = false,
    /// In a closed library, where this function can be named. A null
    /// part denotes an unconditional use in a reached file.
    writers: ?[]const Writer = null,
    const Writer = struct { file: u32, part: ?u32 };
};

/// A file of `std`'s, as the reach reads it.
pub const Parts = struct {
    /// The modules the file names outside a part, and those it imports and never names
    /// before `::` (as a vector type names `std::vectors`): reached with the file.
    always: []const u32,
    parts: []Part,
    /// The declarations by where they start, and the parts of `order[k]`,
    /// `parts[first[k]..first[k + 1]]`.
    order: []const u32,
    first: []const u32,

    /// The index in `order` of the last declaration that starts at or before `at`.
    fn declAt(p: Parts, file: ast.File, at: u32) ?usize {
        if (p.order.len == 0 or at < start(file.decls[p.order[0]])) return null;
        // The last declaration that starts at or before `at`.
        var lo: usize = 0;
        var hi: usize = p.order.len;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (start(file.decls[p.order[mid]]) <= at) lo = mid else hi = mid;
        }
        return lo;
    }

    /// The part of `file` that what is written at `at` belongs to, by its index in `parts`:
    /// a function's whole declaration, or an entry's interface and condition. Null outside one.
    fn partAt(p: Parts, file: ast.File, at: u32) ?usize {
        return p.partOf(file, at, p.declAt(file, at) orelse return null);
    }

    fn partOf(p: Parts, file: ast.File, at: u32, decl: usize) ?usize {
        for (p.first[decl]..p.first[decl + 1]) |k| {
            const part = p.parts[k];
            const e = part.entry orelse return k;
            const span = entrySpan(file.decls[part.decl], e);
            if (at >= span[0] and at < span[1]) return k;
        }
        return null;
    }
};

/// The index in `modules` of the module whose path is `path`; null where `std` has none.
fn indexIn(modules: []const []const u8, path: []const u8) ?u32 {
    for (modules, 0..) |m, k| if (std.mem.eql(u8, m, path)) return @intCast(k);
    return null;
}

/// A file of `std`'s module `modules[own]`, with the module each of its imports names.
const Scope = struct {
    file: ast.File,
    modules: []const []const u8,
    own: u32,
    /// The module of each of `file.imports`, by its index in `modules`; null for one not of
    /// `std`'s, as `c`.
    imported: []const ?u32,

    fn init(arena: Allocator, file: ast.File, modules: []const []const u8, own: u32) !Scope {
        const imported = try arena.alloc(?u32, file.imports.len);
        for (file.imports, imported) |imp, *m| m.* = indexIn(modules, imp.path);
        return .{ .file = file, .modules = modules, .own = own, .imported = imported };
    }

    /// The module of `head`, a name before `::` (`ast.Qualified.module`); null where it
    /// isn't one of `std`'s.
    fn module(s: Scope, head: []const u8) ?u32 {
        if (std.mem.startsWith(u8, head, "std::")) return indexIn(s.modules, head);
        for (s.file.imports, s.imported) |imp, m| if (std.mem.eql(u8, imp.binds(), head)) return m;
        return null;
    }

    /// Whether module `m` is another than the file's own and the root, which a build always
    /// reaches.
    fn other(s: Scope, m: u32) bool {
        return m != s.own and !std.mem.eql(u8, s.modules[m], "std");
    }

    /// The module and name of `text`, a type or an interface as written, where it is a type
    /// of another module (`other`), with or without type arguments: not `?serde::Key` or
    /// `[]serde::Key` (a `null` or an empty list needs no module), nor a type parameter's
    /// constraint.
    fn needOf(s: Scope, text: []const u8) ?Need {
        const bare = if (std.mem.indexOfScalar(u8, text, '<')) |lt| if (text[text.len - 1] == '>') text[0..lt] else return null else text;
        for (bare) |c| if (!isNameByte(c) and c != ':') return null;
        const sep = std.mem.lastIndexOf(u8, bare, "::") orelse return null;
        const m = s.module(bare[0..sep]) orelse return null;
        if (!s.other(m)) return null;
        return .{ .module = m, .name = bare[sep + 2 ..] };
    }

    /// Adds to `out` each other module (`other`) that `text`, a type or a constraint as
    /// written, names before `::`.
    fn headsIn(s: Scope, arena: Allocator, text: []const u8, out: *std.ArrayList(u32)) !void {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, text, from, "::")) |sep| : (from = sep + 2) {
            var b = sep;
            while (b > 0 and isNameByte(text[b - 1])) b -= 1;
            if (b == sep or (b > 0 and text[b - 1] == ':')) continue;
            var e = sep;
            // `std::serde::Key` names `std::serde`.
            if (std.mem.eql(u8, text[b..sep], "std")) {
                e = sep + 2;
                while (e < text.len and isNameByte(text[e])) e += 1;
                if (!std.mem.startsWith(u8, text[e..], "::")) continue;
            }
            const m = s.module(text[b..e]) orelse continue;
            if (s.other(m) and std.mem.indexOfScalar(u32, out.items, m) == null) try out.append(arena, m);
        }
    }
};

fn isNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The parts of `file`, of module `modules[own]`, and what it names outside them.
pub fn partsOf(arena: Allocator, file: ast.File, modules: []const []const u8, own: u32) !Parts {
    const scope: Scope = try .init(arena, file, modules, own);
    // The declarations by where they start: a name belongs to the last one before it.
    const order = try arena.alloc(u32, file.decls.len);
    for (order, 0..) |*o, k| o.* = @intCast(k);
    const ByStart = struct {
        fn lt(decls: []const ast.Decl, a: u32, b: u32) bool {
            return start(decls[a]) < start(decls[b]);
        }
    };
    std.mem.sort(u32, order, file.decls, ByStart.lt);
    var parts: std.ArrayList(Part) = .empty;
    const first = try arena.alloc(u32, order.len + 1);
    for (order, 0..) |d, k| {
        first[k] = @intCast(parts.items.len);
        switch (file.decls[d]) {
            .func => |f| {
                // An operator can be found from an operand alone. Keep its signature's
                // dependencies with its module, instead of looking for a written call.
                if (f.isCompiler() or f.operator != null) continue;
                var header: std.ArrayList(u32) = .empty;
                if (f.owner) |o| try scope.headsIn(arena, o.text, &header);
                for (f.type_params) |t| for (t.constraints) |c| try scope.headsIn(arena, c.text, &header);
                for (f.params) |p| try scope.headsIn(arena, p.type_name.text, &header);
                if (f.ret) |r| try scope.headsIn(arena, r.text, &header);
                if (header.items.len == 0) continue;
                var needs: std.ArrayList(Need) = .empty;
                for (f.params) |p| if (scope.needOf(p.type_name.text)) |n| try needs.append(arena, n);
                try parts.append(arena, .{ .decl = d, .entry = null, .needs = needs.items, .header = header.items, .name = f.name.text, .attached = f.owner != null });
            },
            inline .@"struct", .@"enum", .builtin => |t| for (t.implements, 0..) |p, e| if (scope.needOf(p.text)) |n| {
                try parts.append(arena, .{ .decl = d, .entry = @intCast(e), .needs = try arena.dupe(Need, &.{n}) });
            },
            else => {},
        }
    }
    first[order.len] = @intCast(parts.items.len);
    var out: Parts = .{ .always = &.{}, .parts = parts.items, .order = order, .first = first };
    var always: std.ArrayList(u32) = .empty;
    var names: std.ArrayList(std.ArrayList(u32)) = .empty;
    try names.appendNTimes(arena, .empty, parts.items.len);
    const named = try arena.alloc(bool, file.imports.len);
    @memset(named, false);
    for (file.qualified) |q| {
        const m = scope.module(q.module) orelse continue;
        const part = if (out.declAt(file, q.at)) |decl| blk: {
            const d = file.decls[out.order[decl]];
            if (d == .func and d.func.isCompiler()) continue;
            break :blk out.partOf(file, q.at, decl);
        } else null;
        for (scope.imported, named) |i, *n| n.* = n.* or i == m;
        const into = if (part) |k| &names.items[k] else &always;
        if (std.mem.indexOfScalar(u32, into.items, m) == null) try into.append(arena, m);
    }
    for (scope.imported, named) |i, n| if (i) |m| if (!n and std.mem.indexOfScalar(u32, always.items, m) == null) try always.append(arena, m);
    for (parts.items, names.items) |*p, n| p.names = n.items;
    out.always = always.items;
    return out;
}

fn start(d: ast.Decl) u32 {
    return switch (d) {
        inline else => |x| x.start,
    };
}

/// Where entry `e` of `decl`'s line is written: its interface, as `std` is formatted (no
/// space inside a path), and its condition's parts.
fn entrySpan(decl: ast.Decl, e: u32) [2]u32 {
    return switch (decl) {
        inline .@"struct", .@"enum", .builtin => |t| span: {
            const p = t.implements[e];
            var end: u32 = p.start + @as(u32, @intCast(p.text.len));
            for (t.conditions) |c| if (c.on == e) {
                end = @max(end, c.end);
            };
            break :span .{ p.start, end };
        },
        else => unreachable,
    };
}

/// What a build has, for whether a part is live: the modules of `std` it reaches, by index,
/// `std`'s files, by index (each one's `parts` where its module is reached), and its own.
pub const Build = struct {
    reach: []const bool,
    units: []const ?Unit,
    parts: []const ?Parts,
    modules_of: []const u32,
    own: []const Unit,

    /// Whether `part` is used by the build: an entry once its interface's module is
    /// reached; a function once each module its header names is, or the build writes its
    /// name, and each parameter's type is of a module reached or an interface a type of
    /// another module reached implements (`inhabited`).
    pub fn live(b: Build, part: Part, module: []const u8) bool {
        if (part.entry != null) return b.reach[part.needs[0].module];
        for (part.needs) |n| if (!b.reach[n.module] and !b.inhabited(n)) return false;
        for (part.header) |m| if (!b.reach[m]) return b.writes(part, module);
        return true;
    }

    /// Whether a line of a file the build reaches, of another module than `n`'s, names `n`, an
    /// interface: a value of that type is had without the module, as a type's line says, live
    /// or not.
    fn inhabited(b: Build, n: Need) bool {
        for (b.parts, b.modules_of) |r, m| if (r) |parts| if (m != n.module) for (parts.parts) |p| {
            if (p.entry != null and p.needs[0].module == n.module and std.mem.eql(u8, p.needs[0].name, n.name)) return true;
        };
        return false;
    }

    /// Whether a file of the build's own, or a live part of `std`, has a call or function
    /// value that could name `part`.
    fn writes(b: Build, part: Part, module: []const u8) bool {
        for (b.own) |u| if (written(u, null, part, module)) return true;
        if (part.writers) |writers| {
            for (writers) |w| {
                const parts = b.parts[w.file] orelse continue;
                if (w.part == null or parts.parts[w.part.?].live) return true;
            }
            return false;
        }
        for (b.units, b.parts) |u, p| if (p) |parts| if (written(u.?, parts, part, module)) return true;
        return false;
    }
};

/// Compile the library side of `written` once. A build needs only the
/// dependency edges of selected modules, not their source or syntax trees.
pub fn index(a: Allocator, units: []const Unit, modules: []const []const u8) ![]const Parts {
    const files = try a.alloc(Parts, units.len);
    // Group uses once by spelling. The embedded index already omits names
    // no waiting declaration has. Even a negative query must not scan the
    // text of every file again for each declaration.
    const Use = struct { file: u32, name: ast.NameUse };
    var names: std.StringHashMapUnmanaged(std.ArrayList(Use)) = .empty;
    for (units, files, 0..) |u, *file, i| {
        file.* = try partsOf(a, u.file, modules, indexIn(modules, u.src.module).?);
        const listed = u.file.name_uses orelse (try @import("std_index.zig").indexFile(a, u.file, null)).uses;
        for (listed) |x| {
            const slot = try names.getOrPut(a, x.name);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            try slot.value_ptr.append(a, .{ .file = @intCast(i), .name = x });
        }
    }
    for (files, units) |file, target| for (file.parts) |*part| {
        if (part.entry != null or part.header.len == 0) continue;
        var writers: std.ArrayList(Part.Writer) = .empty;
        if (names.get(part.name)) |listed| for (listed.items) |x| {
            const u = units[x.file];
            const uses: Uses = .{ .unit = u, .part = part.*, .module = target.src.module };
            if (!uses.names(x.name)) continue;
            const k = files[x.file].partAt(u.file, start(u.file.decls[x.name.decl]));
            try writers.append(a, .{ .file = x.file, .part = if (k) |j| @intCast(j) else null });
        };
        part.writers = writers.items;
    };
    // Only the producer maps declaration offsets to parts.
    for (files) |*file| {
        file.order = &.{};
        file.first = &.{};
    }
    return files;
}

fn written(u: Unit, parts: ?Parts, part: Part, module: []const u8) bool {
    // Most files don't mention this name at all; don't walk their trees.
    if (!mentions(u.src.text, part.name)) return false;
    var uses: Uses = .{ .unit = u, .part = part, .module = module };
    // Indexed files already list these uses, even when read without bodies.
    if (u.file.name_uses) |listed| {
        for (listed) |x| {
            if (parts) |p| if (p.partAt(u.file, start(u.file.decls[x.decl]))) |k| if (!p.parts[k].live) continue;
            if (uses.names(x)) return true;
        }
        return false;
    }
    for (u.file.decls) |d| {
        if (parts) |p| if (p.partAt(u.file, start(d))) |k| if (!p.parts[k].live) continue;
        ast.walk(d, &uses);
        if (uses.found) return true;
    }
    return false;
}

/// Whether `name` occurs as a byte substring of `text`; the tree walk checks actual uses.
/// Each round asks this of every file for every part still waiting. Comparing the name's
/// first and last bytes in vectors leaves only the candidates to compare whole.
fn mentions(text: []const u8, name: []const u8) bool {
    if (name.len > text.len) return false;
    if (name.len < 2) return std.mem.indexOf(u8, text, name) != null;
    const n = 32;
    const V = @Vector(n, u8);
    const first: V = @splat(name[0]);
    const last: V = @splat(name[name.len - 1]);
    // `starts` places a match can start at; each block tests `n` of them.
    const starts = text.len - name.len + 1;
    var i: usize = 0;
    while (i + n <= starts) : (i += n) {
        const heads: V = text[i..][0..n].*;
        const tails: V = text[i + name.len - 1 ..][0..n].*;
        var hits = @as(u32, @bitCast(heads == first)) & @as(u32, @bitCast(tails == last));
        while (hits != 0) : (hits &= hits - 1) {
            if (std.mem.eql(u8, text[i + @ctz(hits) ..][0..name.len], name)) return true;
        }
    }
    return std.mem.indexOf(u8, text[i..], name) != null;
}

test mentions {
    const pad = "________________________________________";
    const text = "fn get(x: u8) { return x.get_or(0) }" ++ pad ++ "serialize";
    for ([_][]const u8{ "get", "get_or", "serialize", "x", "fn", "ze" }) |name| try std.testing.expect(mentions(text, name));
    for ([_][]const u8{ "gets", "serialized", "y", "or_get", "__s" ++ pad }) |name| try std.testing.expect(!mentions(text, name));
    try std.testing.expect(!mentions("ab", "abc"));
    try std.testing.expect(mentions("", ""));
}

test "mentions at every position across vector boundaries" {
    var buf: [160]u8 = undefined;
    for ([_][]const u8{ "ab", "a\xffa", "a_name_longer_than_one_vector_block_a" }) |name| {
        for (0..65) |offset| {
            @memset(&buf, 'a');
            @memcpy(buf[offset..][0..name.len], name);
            // A match ending exactly at EOF, and the same match in a full vector block.
            const end = offset + name.len;
            try std.testing.expect(mentions(buf[0..end], name));
            try std.testing.expect(mentions(buf[0 .. end + 32], name));
            // The repeated endpoints can match every lane without a full match.
            buf[offset + name.len / 2] = 'a';
            try std.testing.expect(!mentions(&buf, name));
        }
    }
}

const Uses = struct {
    unit: Unit,
    part: Part,
    module: []const u8,
    found: bool = false,

    pub fn expr(v: *Uses, e: *const ast.Expr) void {
        if (v.found) return;
        if (ast.NameUse.of(e, 0)) |x| v.found = v.names(x);
        if (!v.found) e.children(v);
    }

    /// Whether `x` could name the part: an attached function by a selector, as
    /// `List<T>.serialize` as a function value; another by its name where the file sees it
    /// bare, or after its module's path.
    pub fn names(v: Uses, x: ast.NameUse) bool {
        return if (v.part.attached) x.kind == .member and v.named(x.name) else switch (x.kind) {
            .member => false,
            .bare => v.bare(x.name),
            .path => v.named(x.name) and v.prefixed(x.prefix),
        };
    }

    fn named(v: Uses, name: []const u8) bool {
        return std.mem.eql(u8, name, v.part.name);
    }

    fn bare(v: Uses, name: []const u8) bool {
        return v.named(name) and (std.mem.eql(u8, v.module, "std") or
            (v.unit.src.in_std and std.mem.eql(u8, v.unit.src.module, v.module)));
    }

    fn prefixed(v: Uses, prefix: []const u8) bool {
        if (std.mem.eql(u8, prefix, v.module)) return true;
        for (v.unit.file.imports) |imp| if (std.mem.eql(u8, imp.binds(), prefix)) return std.mem.eql(u8, imp.path, v.module);
        return false;
    }
};

/// `file` without the parts that aren't live and the imports of modules of `std` that
/// `reach` doesn't mark: the tree the build checks.
pub fn filtered(arena: Allocator, file: ast.File, parts: Parts, reach: []const bool, modules: []const []const u8) !ast.File {
    var out = file;
    var imports: std.ArrayList(ast.Import) = .empty;
    for (file.imports) |imp| if (indexIn(modules, imp.path)) |m| {
        if (reach[m]) try imports.append(arena, imp);
    } else try imports.append(arena, imp);
    out.imports = imports.items;
    var waiting = false;
    for (parts.parts) |p| waiting = waiting or !p.live;
    if (!waiting) return out;
    var decls: std.ArrayList(ast.Decl) = .empty;
    for (file.decls, 0..) |decl, d| {
        var kept = decl;
        var dropped = false;
        switch (kept) {
            inline .@"struct", .@"enum", .builtin => |*t| {
                var implements: std.ArrayList(ast.Path) = .empty;
                var conditions: std.ArrayList(ast.Condition) = .empty;
                for (t.implements, 0..) |p, e| {
                    const out_of = for (parts.parts) |part| {
                        if (part.decl == d and part.entry != null and part.entry.? == e and !part.live) break true;
                    } else false;
                    if (out_of) continue;
                    for (t.conditions) |c| if (c.on == e) {
                        var moved = c;
                        moved.on = @intCast(implements.items.len);
                        try conditions.append(arena, moved);
                    };
                    try implements.append(arena, p);
                }
                t.implements = implements.items;
                t.conditions = conditions.items;
            },
            .func => dropped = for (parts.parts) |part| {
                if (part.decl == d and part.entry == null and !part.live) break true;
            } else false,
            else => {},
        }
        if (!dropped) try decls.append(arena, kept);
    }
    out.decls = decls.items;
    return out;
}

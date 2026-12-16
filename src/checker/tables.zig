//! Tables: what pass 1 fills and every body reads: modules, file scopes, signatures, interfaces,
//! constants; C names.

const std = @import("std");
const kernel = @import("kernel_trace.zig");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const c_header = @import("../c_header.zig");
const diag = @import("../diag.zig");
const lexer = @import("../lexer.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Package = @import("../package.zig").Package;
const Unit = @import("../checker.zig").Unit;
const Exported = @import("exports.zig").Exported;
const report = @import("../checker.zig").report;
const Nearest = @import("helpers.zig").Nearest;
const TypeInfo = @import("types.zig").TypeInfo;
const Types = @import("types.zig").Types;
const stdOnlyOf = @import("types.zig").stdOnlyOf;
const typeIndex = @import("types.zig").typeIndex;
const typeNameIn = @import("types.zig").typeNameIn;
const isBuiltinName = @import("written_types.zig").isBuiltinName;

/// The modules a file may import, each named by its index here: `std`, whose source
/// declares types only; `std::ptr`, which the compiler gives, whose lowest layer only `std`'s
/// own source calls; then each other module of `std`'s source, as
/// `std::testing` (see `diag.Source.module`), whose functions a call names after the
/// module's last name, as `testing::expect`; then the modules of the package being built,
/// from `user` on, as `wordfreq` and `wordfreq::text`.
pub const Modules = struct {
    paths: []const []const u8,
    /// What each module's names are known by in the table, before `::`: its path, but
    /// empty for the package's root module (see `diag.Source.prefix`).
    prefixes: []const []const u8,
    /// The package of each module: null in `std`, and with no `kova.toml`.
    packages: []const ?*const Package,
    /// The first module of the package being built; its dependencies' follow.
    user: u32,
    /// Each module by its path, and by each run of its path's last names, the first
    /// module's (`find`).
    by_path: std.StringHashMapUnmanaged(u32),
    by_names: std.StringHashMapUnmanaged(u32),
    /// The names of the declarations that failed to parse (`ast.File.erred`), each as the
    /// table knows it, after its module's prefix (`keyOf`).
    erred: std.StringHashMapUnmanaged(void) = .empty,

    pub const root: u32 = 0;
    pub const ptr: u32 = 1;

    /// The modules of `std_modules`, each module of `std`'s source whether `units` holds its
    /// files or not, then those of `units`.
    pub fn of(arena: Allocator, std_modules: []const []const u8, units: []const Unit) !Modules {
        var paths: std.ArrayList([]const u8) = .empty;
        var prefixes: std.ArrayList([]const u8) = .empty;
        var packages: std.ArrayList(?*const Package) = .empty;
        try paths.appendSlice(arena, &.{ "std", "std::ptr" });
        try prefixes.appendSlice(arena, &.{ "std", "std::ptr" });
        try packages.appendSlice(arena, &.{ null, null });
        for (std_modules) |p| if (!std.mem.eql(u8, p, "std") and !std.mem.eql(u8, p, "std::ptr")) {
            try paths.append(arena, p);
            try prefixes.append(arena, p);
            try packages.append(arena, null);
        };
        var user: u32 = 0;
        for ([_]bool{ true, false }) |in_std| {
            if (!in_std) user = @intCast(paths.items.len);
            for (units) |u| if (u.src.in_std == in_std and u.src.module.len > 0) {
                const known = for (paths.items) |p| {
                    if (std.mem.eql(u8, p, u.src.module)) break true;
                } else false;
                if (known) continue;
                try paths.append(arena, u.src.module);
                try prefixes.append(arena, u.src.prefix());
                try packages.append(arena, u.src.package);
            };
        }
        var by_path: std.StringHashMapUnmanaged(u32) = .empty;
        var by_names: std.StringHashMapUnmanaged(u32) = .empty;
        for (paths.items, 0..) |p, i| {
            try by_path.put(arena, p, @intCast(i));
            var names = p;
            while (true) {
                const seen = try by_names.getOrPut(arena, names);
                if (!seen.found_existing) seen.value_ptr.* = @intCast(i);
                names = names[(std.mem.indexOf(u8, names, "::") orelse break) + 2 ..];
            }
        }
        var erred: std.StringHashMapUnmanaged(void) = .empty;
        for (units) |u| for (u.file.erred) |name| try erred.put(arena, try keyOf(arena, u.src.prefix(), name.text), {});
        return .{ .paths = paths.items, .prefixes = prefixes.items, .packages = packages.items, .user = user, .by_path = by_path, .by_names = by_names, .erred = erred };
    }

    /// Whether module `m`'s declaration `name` failed to parse (`erred`).
    pub fn erredIn(modules: Modules, m: u32, name: []const u8) bool {
        return modules.erredKey(modules.prefixes[m], name);
    }

    fn erredKey(modules: Modules, prefix: []const u8, name: []const u8) bool {
        if (modules.erred.count() == 0) return false;
        if (prefix.len == 0) return modules.erred.contains(name);
        var buf: [256]u8 = undefined;
        return modules.erred.contains(std.fmt.bufPrint(&buf, "{s}::{s}", .{ prefix, name }) catch return false);
    }

    /// Whether module `i` is one only `std`'s own source imports: `std::os`, `std::der`
    /// (`types.std_only`). (`std::ptr` a package imports too, for its public operations: see
    /// `checker/pointers.zig`.)
    pub fn stdOnly(m: Modules, i: u32) bool {
        return stdOnlyOf(m.paths[i]) != null;
    }

    /// The path an `import` writes, as `std::testing`.
    pub fn path(m: Modules, i: u32) []const u8 {
        return m.paths[i];
    }

    /// The name a call writes before `::`, as `testing`.
    pub fn last(m: Modules, i: u32) []const u8 {
        return lastName(m.paths[i]);
    }

    /// The module whose path is `p`, else the first whose path ends in `p`'s names, as
    /// `testing` is `std::testing`'s and `old::http` is `shop::old::http`'s: a package named
    /// `testing` is its root module's path.
    pub fn find(m: Modules, p: []const u8) ?u32 {
        return m.by_path.get(p) orelse m.by_names.get(p);
    }

    /// The fix of an import of `p`, which names no module: the modules a file may import whose
    /// paths end in the most of `p`'s names, its last at least, each as an import with the
    /// `alias` written. Of `old::http`, `shop::old::http` alone, not `shop::net::http`; of
    /// `http`, both and `std::http`. Null where no module's last name is `p`'s.
    pub fn importFix(m: Modules, arena: Allocator, p: []const u8, alias: ?[]const u8) !?[]const u8 {
        var best: usize = 1;
        var found: std.ArrayList([]const u8) = .empty;
        for (m.paths, 0..) |x, i| if (m.importable(@intCast(i))) {
            const n = sharedNames(x, p);
            if (n < best) continue;
            if (n > best) found.clearRetainingCapacity();
            best = n;
            try found.append(arena, x);
        };
        if (found.items.len == 0) return null;
        std.mem.sort([]const u8, found.items, {}, struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.lt);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "write ");
        for (found.items, 0..) |x, i| {
            try out.print(arena, "{s}`import {s}", .{ if (i == 0) "" else if (i + 1 == found.items.len) " or " else ", ", x });
            if (alias) |a| try out.print(arena, " as {s}", .{a});
            try out.append(arena, '`');
        }
        return out.items;
    }

    /// Whether another module a file may import has module `i`'s last name.
    pub fn sharesLast(m: Modules, i: u32) bool {
        for (m.paths, 0..) |p, j| {
            if (j != i and m.importable(@intCast(j)) and std.mem.eql(u8, lastName(p), m.last(i))) return true;
        }
        return false;
    }

    /// Whether a file outside `std` may import module `i`: not `std::os` or `std::der`, nor a dependency's
    /// module that it doesn't make public, which is its own.
    fn importable(m: Modules, i: u32) bool {
        const pkg = m.packages[i];
        return !std.mem.startsWith(u8, m.paths[i], "cmd/") and
            (pkg == null or !pkg.?.dep or pkg.?.exports(m.paths[i])) and !m.stdOnly(i);
    }

    /// The module of the file `src`, null for the one module of a directory with no
    /// `kova.toml`.
    pub fn ofFile(m: Modules, src: *const diag.Source) ?u32 {
        const base: u32 = if (src.in_std) 0 else m.user;
        const range = if (src.in_std) m.paths[0..m.user] else m.paths[m.user..];
        for (range, 0..) |x, k| if (std.mem.eql(u8, x, src.module)) return base + @as(u32, @intCast(k));
        return null;
    }

    /// The modules a file may import nearest `name` by spelling, by their last names, for a
    /// fix (see `Nearest`), among those that start with its first letter: a module's name is
    /// a short word, which one changed letter makes another (`math` and `path`), and a
    /// reader who misspells it keeps its start.
    pub fn near(m: Modules, arena: Allocator, name: []const u8) !?[]const u8 {
        var found: Nearest = .{ .name = lastName(name) };
        if (found.name.len == 0) return null;
        for (m.paths, 0..) |p, i| {
            const n = lastName(p);
            if (n.len > 0 and std.ascii.toLower(n[0]) == std.ascii.toLower(found.name[0]) and m.importable(@intCast(i))) found.add(n, p);
        }
        return found.fix(arena);
    }
};

/// Whether `name` is written in `text` as a name: not a field or a function after a
/// value or a module, as `p.y`, `p->y()`, `m::y` and the `y:` of `Point{ x: 1, y: 2 }`
/// are, nor a part of another name, nor an escape, as `\\n`, nor in a comment, nor in a
/// string's text: only its `${…}` counts, as `${y}` reads `y`, and `"skip"` names nothing.
pub fn writtenIn(text: []const u8, name: []const u8) bool {
    var k: usize = 0;
    while (k < text.len) {
        const ch = text[k];
        if (std.mem.startsWith(u8, text[k..], "//")) {
            k = std.mem.indexOfScalarPos(u8, text, k, '\n') orelse text.len;
        } else if (ch == '"') {
            // Where the string literal ends (the lexer's `stringEnd`): a `//` inside it
            // starts no comment.
            const end = lexer.stringEnd(text, k) orelse std.mem.indexOfScalarPos(u8, text, k, '\n') orelse text.len;
            if (inHoles(text[k + 1 .. end], name)) return true;
            k = end;
        } else if (ch == '\'') {
            // A character, as `'"'`, which starts no string, read as the lexer reads it.
            k += 1;
            while (k < text.len and text[k] != '\'' and text[k] != '\n') k += if (text[k] == '\\' and k + 1 < text.len and text[k + 1] != '\n') 2 else 1;
            if (k < text.len and text[k] == '\'') k += 1;
        } else if (isNameByte(ch)) {
            const start = k;
            while (k < text.len and isNameByte(text[k])) k += 1;
            if (std.mem.eql(u8, text[start..k], name) and namedAt(text, start, k)) return true;
        } else k += 1;
    }
    return false;
}

/// Whether `name` is written in a `${…}` of `s`, a string literal's text (see `writtenIn`).
/// A raw string's `${…}` is text, counted all the same, and its `\` escapes nothing,
/// skipped all the same: a name too many is never a wrong one.
fn inHoles(s: []const u8, name: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\') {
            i += 2;
        } else if (std.mem.startsWith(u8, s[i..], "${")) {
            const end = lexer.valueEnd(s, i + 2, null) orelse s.len;
            if (writtenIn(s[i + 2 .. end], name)) return true;
            i = end + 1;
        } else i += 1;
    }
    return false;
}

/// Whether the whole name at `at..end` of `text` is one a local could have (see `writtenIn`).
fn namedAt(text: []const u8, at: usize, end: usize) bool {
    const before: u8 = if (at > 0) text[at - 1] else ' ';
    if (before == '.' or before == '\\') return false;
    if (std.mem.endsWith(u8, text[0..at], "::") or std.mem.endsWith(u8, text[0..at], "->")) return false;
    return !fieldLabel(text, at, end);
}

/// Whether the name at `start..end` of `text` is a field's label in a literal or a
/// pattern, `y` of `{ x: 1, y: 2 }`: after `{` or `,`, before one `:`, directly inside
/// braces. A parameter, `y` of `fn(x: u32, y: u32)`, is inside parentheses.
fn fieldLabel(text: []const u8, start: usize, end: usize) bool {
    const rest = std.mem.trimStart(u8, text[end..], " \t");
    if (rest.len == 0 or rest[0] != ':' or (rest.len > 1 and rest[1] == ':')) return false;
    const lead = std.mem.trimEnd(u8, text[0..start], " \t\r\n");
    if (lead.len == 0 or (lead[lead.len - 1] != '{' and lead[lead.len - 1] != ',')) return false;
    // The innermost bracket open before it.
    var depth: usize = 0;
    var k = lead.len;
    while (k > 0) {
        k -= 1;
        switch (lead[k]) {
            ')', ']', '}' => depth += 1,
            '(', '[', '{' => if (depth == 0) return lead[k] == '{' else {
                depth -= 1;
            },
            else => {},
        }
    }
    return false;
}

fn isNameByte(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or ch == '_';
}

test writtenIn {
    const text = "fn f(p: P) {\n    let d = p.y + yy\n    io.print(\"skip ${z:>w$} ${\"${t}\"}\\n\")\n    let q = Q{ a: 1, b: g(fn(c: u32) { h(c) }) }\n    match q {\n        Q{ a: e, b: _ } => {}\n    }\n}\n";
    try std.testing.expect(writtenIn(text, "d"));
    try std.testing.expect(writtenIn(text, "z"));
    try std.testing.expect(writtenIn(text, "w"));
    try std.testing.expect(writtenIn(text, "t"));
    try std.testing.expect(!writtenIn(text, "skip"));
    try std.testing.expect(!writtenIn("\"\\${y}\"", "y"));
    try std.testing.expect(writtenIn("\"\"\"\n  a ${y}\n\"\"\"", "y"));
    try std.testing.expect(writtenIn(text, "p"));
    try std.testing.expect(writtenIn(text, "c"));
    try std.testing.expect(writtenIn(text, "e"));
    try std.testing.expect(!writtenIn(text, "y"));
    try std.testing.expect(!writtenIn(text, "n"));
    try std.testing.expect(!writtenIn(text, "a"));
    try std.testing.expect(!writtenIn(text, "b"));
    try std.testing.expect(!writtenIn("m::walk(p->at(0))", "walk"));
    try std.testing.expect(!writtenIn("m::walk(p->at(0))", "at"));
    // A comment names nothing; a `//` in a string or a character starts none.
    const commented = "// y and a\nlet u = \"http://${w}\" // x\nlet v = '\"' // t\nlet s = \"\\\"//\" + r\n";
    try std.testing.expect(!writtenIn(commented, "y"));
    try std.testing.expect(!writtenIn(commented, "a"));
    try std.testing.expect(!writtenIn(commented, "x"));
    try std.testing.expect(!writtenIn(commented, "t"));
    try std.testing.expect(writtenIn(commented, "w"));
    try std.testing.expect(writtenIn(commented, "v"));
    try std.testing.expect(writtenIn(commented, "r"));
}

/// The key of `name` declared with `prefix` (see `diag.Source.prefix`): `name` itself in the
/// root module, else `prefix::name`, as `std::testing::expect`.
pub fn keyOf(arena: Allocator, prefix: []const u8, name: []const u8) ![]const u8 {
    if (prefix.len == 0) return name;
    return std.fmt.allocPrint(arena, "{s}::{s}", .{ prefix, name });
}

/// The last name of module path `p`: `testing` of `std::testing`.
pub fn lastName(p: []const u8) []const u8 {
    return if (std.mem.lastIndexOf(u8, p, "::")) |k| p[k + 2 ..] else p;
}

/// How many of their last names paths `a` and `b` share: 2 of `shop::old::http` and
/// `old::http`, 1 of `shop::net::http` and `old::http`.
fn sharedNames(a: []const u8, b: []const u8) usize {
    var x = std.mem.splitBackwardsSequence(u8, a, "::");
    var y = std.mem.splitBackwardsSequence(u8, b, "::");
    var n: usize = 0;
    while (x.next()) |p| {
        const q = y.next() orelse break;
        if (!std.mem.eql(u8, p, q)) break;
        n += 1;
    }
    return n;
}

/// Whether a repair may suggest changing a declaration in this source.
pub fn editableSource(src: *const diag.Source) bool {
    return !src.in_std and !ofDep(src);
}

/// Whether `src` is a file of a dependency, which its users don't change.
pub fn ofDep(src: *const diag.Source) bool {
    return if (src.package) |p| p.dep else false;
}

/// Whether the files `a` and `b` are in one module, which sees all that either declares.
pub fn sameModule(a: *const diag.Source, b: *const diag.Source) bool {
    return a.in_std == b.in_std and std.mem.eql(u8, a.module, b.module);
}

/// Whether a body of `src` sees what `of` declares without `pub`: `of` is of its module, or
/// of a module of `std` whose internals `src` is a test of (`diag.Source.internals`).
pub fn seesOwn(src: *const diag.Source, of: *const diag.Source) bool {
    if (sameModule(src, of)) return true;
    if (!of.in_std) return false;
    for (src.internals) |m| if (std.mem.eql(u8, m, of.module)) return true;
    return false;
}

/// A set of modules, by index in `Modules`.
pub const ModuleSet = std.DynamicBitSetUnmanaged;

/// The binding a fix writes before `::`, and the import it needs if not already present.
pub const FixModule = struct {
    name: []const u8,
    path: []const u8,
    import_as: ?[]const u8 = null,
    imported: bool = false,

    pub fn importLine(b: FixModule, arena: Allocator) !?[]const u8 {
        if (b.imported) return null;
        return if (b.import_as) |a|
            try std.fmt.allocPrint(arena, "import {s} as {s}", .{ b.path, a })
        else
            try std.fmt.allocPrint(arena, "import {s}", .{b.path});
    }

    pub fn hint(b: FixModule, arena: Allocator) ![]const u8 {
        const line = try b.importLine(arena) orelse return "";
        return std.fmt.allocPrint(arena, ", with `{s}` at the top of the file", .{line});
    }
};

/// The alias suggested when two imports share a last name, as `std_fs` for `std::fs`.
pub fn importAlias(arena: Allocator, path: []const u8) ![]const u8 {
    const last = lastName(path);
    // A package's root module, as `testing` beside `std::testing`, has no parent.
    const parent = if (path.len == last.len) "root" else lastName(path[0 .. path.len - last.len - 2]);
    return std.fmt.allocPrint(arena, "{s}_{s}", .{ parent, last });
}

/// What a body check knows of its file. It doesn't change once the imports are checked.
pub const FileScope = struct {
    src: *const diag.Source,
    is_test_file: bool,
    /// Names bound by imports that were rejected. Their calls are not reported again.
    bad_imports: []const RejectedImport,
    /// Imports with an alias that no other import's last name calls for, reported once
    /// the file's uses are known: an unused one gets the error an unused import has.
    lone_aliases: []const ast.Import = &.{},
    modules: *const Modules,
    /// Where each module is first imported, if it is, by index in `modules`.
    imports: []const ?u32,
    /// The name each module imported goes by in the file: its last name, or its alias.
    binds: []const ?[]const u8,
    /// Names before `::`, including those recovered by a dotted type's import edit.
    qualified: []const ast.Qualified = &.{},
    /// The ranges the parser read as arguments (see `ast.File.range_draws`).
    range_draws: []ast.RangeDraw = &.{},
    /// The ranges the parser read as the argument of `drain` (see `ast.File.drain_ranges`).
    drain_ranges: []ast.DrainRange = &.{},
    /// Each `x ** y` the parser read (see `ast.File.powers`).
    powers: []ast.Power = &.{},
    /// The counters the parser's loop fixes declare (see `ast.File.counters`).
    counters: []ast.Counter = &.{},
    /// The package's `c.h`, which `import c` binds: null without the import, or when it was
    /// rejected (see `checker/c_names.zig`).
    c: ?*c_header.Header = null,
    /// Where `import c` is, when it binds `c`.
    c_import: ?u32 = null,
    /// Where the file's last import is, any import (`import c`, a rejected one): a fix's
    /// import goes on the line after it (see `importPiece`).
    last_import: ?u32 = null,
    /// Its unit's (`Unit.typed`).
    typed: ?*@import("typed_locals.zig").Typed = null,
    /// Where the file uses each module it imports, read once each, when a fix first asks
    /// (`leftUnused`): read per fix, every error of a long file would read it all again.
    uses: ?*Uses = null,

    pub const Uses = struct {
        arena: Allocator,
        /// The text read: a copy of the scope over other text, as the code the compiler
        /// writes for a type (`wire.fileOf`), reads its own.
        src: *const diag.Source,
        /// By index in `modules`: the offsets `usesOf` gives, in order.
        of: []?[]const u32,

        pub fn init(arena: Allocator, src: *const diag.Source, modules: usize) !*Uses {
            const u = try arena.create(Uses);
            u.* = .{ .arena = arena, .src = src, .of = try arena.alloc(?[]const u32, modules) };
            @memset(u.of, null);
            return u;
        }
    };

    pub const RejectedImport = struct {
        name: []const u8,
        /// The import diagnostic explains how to repair its qualified uses.
        handles_uses: bool = false,
    };

    pub fn imported(f: FileScope, m: u32) bool {
        return f.imports[m] != null;
    }

    /// The parser's tentative edit for the dotted type at `at`, if there is one.
    pub fn dottedRepair(f: FileScope, at: u32) ?ast.Qualified {
        for (f.qualified) |q| {
            if (q.repair != .none and q.at == at) return q;
        }
        return null;
    }

    /// Whether an import of this file binds `name`, `import c` included.
    pub fn bindsName(f: FileScope, name: []const u8) bool {
        if (f.c_import != null and std.mem.eql(u8, name, "c")) return true;
        const b = f.binds[f.lookup(name) orelse return false] orelse return false;
        return std.mem.eql(u8, b, name);
    }

    pub fn fixModule(f: FileScope, arena: Allocator, m: u32) !FixModule {
        const path = f.modules.path(m);
        if (f.binds[m]) |bind| return .{ .name = bind, .path = path, .imported = true };
        const last = f.modules.last(m);
        if (!f.bindsName(last)) return .{ .name = last, .path = path };
        // Only other imports compete for the name before `::`.
        const alias = try f.freshName(arena, null, "", &.{}, try importAlias(arena, path));
        return .{ .name = alias, .path = path, .import_as = alias };
    }

    /// `base`, else `base2`, `base3`, …: the first name `isFree` (see there for `text` and
    /// `taken`). Every name the compiler invents, for a fix to bind or in code it writes,
    /// comes from here, so none clashes with a name of its code. A `base` that ends in a
    /// digit takes `_` before the number, `slot_1_2`, which no `slot_12` is read as.
    pub fn freshName(f: FileScope, arena: Allocator, table: ?*const Table, text: []const u8, taken: []const []const u8, base: []const u8) ![]const u8 {
        const sep = if (base.len > 0 and std.ascii.isDigit(base[base.len - 1])) "_" else "";
        var k: u32 = 1;
        while (true) : (k += 1) {
            const name = if (k == 1) base else try std.fmt.allocPrint(arena, "{s}{s}{d}", .{ base, sep, k });
            if (f.isFree(table, text, taken, name)) return name;
        }
    }

    /// Whether a local of `name` the compiler invents in `text`, code of this file (the
    /// whole body a fix goes in, its header included; empty for code the compiler writes
    /// whole), meets no other name: it is no reserved word or built-in type, no function,
    /// constant or import of the file's module, none of `taken` (the other names one fix
    /// or one written function invents), and isn't written in `text` as a name, so no
    /// local of any block, before it or after, shadows it or is shadowed by it.
    pub fn isFree(f: FileScope, table: ?*const Table, text: []const u8, taken: []const []const u8, name: []const u8) bool {
        if (Type.fromName(name) != null or lexer.wordTag(name) != .ident or f.bindsName(name)) return false;
        for (taken) |t| if (std.mem.eql(u8, t, name)) return false;
        if (table) |t| {
            var buf: [256]u8 = undefined;
            const key = if (f.src.prefix().len == 0) name else std.fmt.bufPrint(&buf, "{s}::{s}", .{ f.src.prefix(), name }) catch return false;
            if (t.find(key) != null or t.consts.by_name.get(key) != null) return false;
        }
        return !writtenIn(text, name);
    }

    pub fn rejectedImport(f: FileScope, name: []const u8) ?RejectedImport {
        for (f.bad_imports) |bad| if (std.mem.eql(u8, bad.name, name)) return bad;
        return null;
    }

    /// Whether `text`, a name as `f` writes it, bare or after a module (`keys::Kind`), names
    /// a declaration that failed to parse: a use of it has that declaration's error, and
    /// none of its own, whose fix would be a guess at another name.
    pub fn erred(f: FileScope, text: []const u8) bool {
        if (f.modules.erred.count() == 0) return false;
        const name = text[0 .. std.mem.indexOfScalar(u8, text, '<') orelse text.len];
        const sep = std.mem.lastIndexOf(u8, name, "::") orelse return f.modules.erredKey(f.src.prefix(), name);
        const m = f.lookup(name[0..sep]) orelse return false;
        return f.modules.erredIn(m, name[sep + 2 ..]);
    }

    /// The module a name before `::` names in this file: one it imports under that name,
    /// else the first whose path or last name it is, which the file may not import.
    pub fn lookup(f: FileScope, name: []const u8) ?u32 {
        // Of two imports that share a name, which is an error, the first written.
        var found: ?u32 = null;
        for (f.binds, 0..) |b, m| if (b) |x| if (std.mem.eql(u8, x, name)) {
            if (found == null or f.imports[m].? < f.imports[found.?].?) found = @intCast(m);
        };
        if (kernel.enabled) if (kernel.active) |trace| {
            const result = found orelse f.modules.find(name);
            trace.noteScope(f, name, result);
            return result;
        };
        return found orelse f.modules.find(name);
    }

    /// The built-in container `text` names through `std`, which is written bare: `List` of
    /// `std::List<u32>`, or of `s::List` where `s` names `std` here. Null for another name.
    pub fn stdBuiltin(f: FileScope, text: []const u8) ?[]const u8 {
        const k = std.mem.indexOf(u8, text, "::") orelse return null;
        var end = k + 2;
        while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_')) end += 1;
        const bare = text[k + 2 .. end];
        if (!isBuiltinName(bare) or f.lookup(text[0..k]) != Modules.root) return null;
        return bare;
    }

    /// ", with `import std::mem` at the top of the file" when the file doesn't import
    /// module `m`, for a fix.
    pub fn importIt(f: FileScope, arena: Allocator, m: u32) ![]const u8 {
        if (f.imported(m)) return "";
        return std.fmt.allocPrint(arena, ", with `import {s}` at the top of the file", .{f.modules.path(m)});
    }

    /// The import of a module other than `std` itself, as `import std::math`, that the edit
    /// `pieces` of this file leaves unused: it removes every use of the module, `math::`
    /// or a mistaken `math.`, and writes none. Null where none is left so. `std`'s own is `unusedStdFix`'s.
    pub fn leftUnused(f: FileScope, arena: Allocator, pieces: []const diag.Piece) !?struct { piece: diag.Piece, line: []const u8, bind: []const u8 } {
        for (f.imports, 0..) |where, m| {
            const at = where orelse continue;
            if (m == Modules.root) continue;
            const bind = f.binds[m] orelse continue;
            const uses = try f.usesOfModule(arena, m, bind);
            if (uses.len == 0) continue;
            // The uses the pieces replace, which don't overlap; a piece of another file
            // (`diag.Piece.file`) removes no use of this one's.
            var gone: usize = 0;
            for (pieces) |p| if (p.file == null) {
                gone += std.sort.lowerBound(u32, uses, p.end, order) - std.sort.lowerBound(u32, uses, p.start, order);
            };
            if (gone < uses.len) continue;
            var written: std.ArrayList(u32) = .empty;
            for (pieces) |p| if (p.file == null) try usesOf(arena, p.text, bind, &written);
            if (written.items.len > 0) continue;
            const r = f.removeImport(at, pieces);
            return .{ .piece = r.piece, .line = r.line, .bind = bind };
        }
        return null;
    }

    /// The piece that removes the import at `at`, its whole line, and the line as written.
    /// Its blank separator goes too only if nothing above it is left and no piece of
    /// `pieces` (the rest of an edit) starts there: importPiece inserts new imports at that
    /// boundary. The last line of a block below another takes the newline above it instead
    /// of its own, so that the removal of the line above overlaps it and lands in a later
    /// pass of `--apply`, where this line stands alone: two removals in one pass would
    /// leave the block's blank separator with nothing above it.
    pub fn removeImport(f: FileScope, at: u32, pieces: []const diag.Piece) struct { piece: diag.Piece, line: []const u8 } {
        const file = f.src.text;
        var start = if (std.mem.lastIndexOfScalar(u8, file[0..at], '\n')) |k| k + 1 else 0;
        var end = if (std.mem.indexOfScalarPos(u8, file, at, '\n')) |k| k + 1 else file.len;
        const line = std.mem.trimEnd(u8, file[start..end], "\n");
        const alone = start == 0 or (start >= 2 and file[start - 2] == '\n');
        if (end < file.len and file[end] == '\n') {
            if (!alone) {
                start -= 1;
                end -= 1;
            } else for (pieces) |p| {
                if (p.file == null and p.start == end) break;
            } else end += 1;
        }
        return .{ .piece = .{ .start = @intCast(start), .end = @intCast(end), .text = "" }, .line = line };
    }

    /// Warns `unused-import` of the import at `at`, with the edit that removes its line.
    pub fn unusedImport(f: FileScope, diags: *diag.List, at: u32, message: []const u8) !void {
        const piece = f.removeImport(at, &.{}).piece;
        try diags.addEdit(f.src, at, "unused-import", message, "remove this line", try diags.arena.dupe(diag.Piece, &.{piece}));
        diags.items.items[diags.items.items.len - 1].warning = true;
    }

    /// Reports `missing-import` at `offset` of `src`, a use of module `m` (of `c`, the
    /// package's `c.h`, for null) this file doesn't import. The fix adds the import where
    /// `importPiece` puts one: an edit, unless another module the file may import has `m`'s
    /// last name, as `std::testing` and a package's own `testing`, where the writer picks,
    /// or `m` is the file's own module, which it can't import.
    pub fn missingImport(f: FileScope, diags: *diag.List, src: *const diag.Source, offset: u32, message: []const u8, m: ?u32) !void {
        const path = if (m) |i| f.modules.path(i) else "c";
        const fix = try diags.print("add `import {s}` at the top of the file", .{path});
        const words = if (m) |i| f.modules.sharesLast(i) or f.modules.ofFile(src) == i else false;
        if (words or src != f.src) return diags.add(src, offset, "missing-import", message, fix);
        const piece = try f.importPiece(diags.arena, try diags.print("import {s}", .{path}));
        try diags.addEdit(src, offset, "missing-import", message, fix, try diags.arena.dupe(diag.Piece, &.{piece}));
    }

    /// Where the file uses module `m`, bound to `bind`, in order (see `uses`).
    fn usesOfModule(f: FileScope, arena: Allocator, m: usize, bind: []const u8) ![]const u32 {
        const cache = if (f.uses) |u| (if (u.src == f.src) u else null) else null;
        if (cache) |u| if (u.of[m]) |known| return known;
        var list: std.ArrayList(u32) = .empty;
        try usesOf(if (cache) |u| u.arena else arena, f.src.text, bind, &list);
        std.mem.sort(u32, list.items, {}, std.sort.asc(u32));
        if (cache) |u| u.of[m] = list.items;
        return list.items;
    }

    fn order(a: u32, b: u32) std.math.Order {
        return std.math.order(a, b);
    }

    /// Exchange the import left unused by `replacement` for `line`. Insert at the
    /// usual boundary even for an exchange, so two fixes adding imports there run
    /// in separate passes and the second can see what the first already imported.
    pub fn replaceUnusedImport(f: FileScope, arena: Allocator, replacement: diag.Piece, line: []const u8) !?struct { edit: []const diag.Piece, old_line: []const u8 } {
        const add = try f.importPiece(arena, line);
        const gone = try f.leftUnused(arena, &.{ replacement, add }) orelse return null;
        return .{ .edit = try arena.dupe(diag.Piece, &.{ replacement, add, gone.piece }), .old_line = gone.line };
    }

    pub fn importPiece(f: FileScope, arena: Allocator, line: []const u8) !diag.Piece {
        return f.src.importPiece(arena, f.last_import, line);
    }
};

/// Where code `text` writes `name::`, not after `::`, as `std::name::` is, and not in a
/// comment or a string's own text, `"ascii::"`, which a rename would change; in a string's
/// `${…}` it does.
pub fn qualifiedBy(arena: Allocator, text: []const u8, name: []const u8) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    const tokens = try lexer.codeTokens(arena, text);
    for (tokens, 0..) |t, k| {
        if (t.tag == .ident and std.mem.eql(u8, text[t.start..t.end], name) and tokens[k + 1].tag == .colon_colon and (k == 0 or tokens[k - 1].tag != .colon_colon))
            try out.append(arena, t.start);
    }
    return out.items;
}

/// Appends to `out` where `text` names a module bound to `bind`, as `math::` or `math.` for
/// `math`, outside comments and import lines; inside a string too, which may hold `${math::PI}`.
fn usesOf(arena: Allocator, text: []const u8, bind: []const u8, out: *std.ArrayList(u32)) !void {
    var k: usize = 0;
    // Where the string literal now open ends: its `${…}` holds strings of its own, so it is the
    // lexer that says (`stringEnd`), and no comment or character literal starts inside it.
    var string_end: usize = 0;
    var line_start = true;
    while (k < text.len) {
        const ch = text[k];
        if (ch == '\n') {
            string_end = 0;
            line_start = true;
            k += 1;
            continue;
        }
        if (line_start and (ch == ' ' or ch == '\t')) {
            k += 1;
            continue;
        }
        if (line_start and std.mem.startsWith(u8, text[k..], "import ")) {
            k = std.mem.indexOfScalarPos(u8, text, k, '\n') orelse text.len;
            continue;
        }
        line_start = false;
        if (k >= string_end and std.mem.startsWith(u8, text[k..], "//")) {
            k = std.mem.indexOfScalarPos(u8, text, k, '\n') orelse text.len;
            continue;
        }
        if (k >= string_end and ch == '"') {
            string_end = lexer.stringEnd(text, k) orelse std.mem.indexOfScalarPos(u8, text, k, '\n') orelse text.len;
            k += 1;
            continue;
        }
        // A character, as `'"'`, which starts no string, read as the lexer reads it.
        if (k >= string_end and ch == '\'') {
            k += 1;
            while (k < text.len and text[k] != '\'' and text[k] != '\n') k += if (text[k] == '\\' and k + 1 < text.len and text[k + 1] != '\n') 2 else 1;
            if (k < text.len and text[k] == '\'') k += 1;
            continue;
        }
        if (std.mem.startsWith(u8, text[k..], bind) and (k == 0 or !(std.ascii.isAlphanumeric(text[k - 1]) or text[k - 1] == '_'))) {
            const after = text[k + bind.len ..];
            // `object.math.field` does not use the module `math`.
            if (std.mem.startsWith(u8, after, "::") or (std.mem.startsWith(u8, after, ".") and (k == 0 or text[k - 1] != '.'))) {
                try out.append(arena, @intCast(k));
                k += bind.len;
                continue;
            }
        }
        k += 1;
    }
}

pub const Signature = struct {
    /// The name as another module's file writes it: `total`, `text::split`, or `Point.new`
    /// for a function attached to a type. A message names it as its own file writes it
    /// (see `namedIn`).
    name: []const u8,
    /// Written `pub`: other modules can call it. A function of an interface or of a
    /// constraint is as visible as what it belongs to.
    public: bool = false,
    /// Written `export`: C calls it too (`pub export fn`).
    exported: bool = false,
    /// The name after the type's: `new` in `Point.new`.
    short: []const u8,
    is_main: bool = false,
    operator: ?ast.Operator = null,
    /// The struct or enum the function is attached to.
    owner: ?u32,
    /// The type written before the dot, even when it is not a struct of the module.
    owner_text: ?[]const u8,
    /// Declared on a value, as `fn (p: Point).len()` is, and so called on one. The value is
    /// the first parameter.
    on_value: bool,
    /// Its declaration has the `attach` error: it takes a struct of the module first, and
    /// is not declared on that value. A call of it in any shape gets no second error.
    misdeclared: bool = false,
    /// Its declaration on a value has the `arrow-declaration` error: `mut` with a dot, or
    /// the arrow without `mut`. A call of it with either gets no second error.
    shape_error: bool = false,
    src: *const diag.Source,
    name_start: u32,
    line: u32,
    in_test_file: bool,
    params: []const Param,
    /// Null when the function returns nothing. `err` when its return type is wrong, so
    /// its returns and calls give no more errors. Of an iterator, the type of its items.
    ret: ?Type,
    ret_at: ?u32 = null,
    /// Declared `iterator`: called only after `in` of a `for`, whose body its `yield`s run
    /// (`checker/iterators.zig`).
    iterator: bool = false,
    /// The parameter its result is a view into, by index, as `in s` names it. Of a `T!E`,
    /// only the value is a view.
    view: ?u32 = null,
    /// Its `in` has had an error, so its returns get none about where they lie.
    view_error: bool = false,
    /// `mut` on its result's type (see `C.Place`), with `view` the `mut` parameter it lies in.
    place: C.Place = .none,
    /// Marked `#must_use`, as a function of `std` may be: a call's value is bound,
    /// returned or passed, never dropped.
    must_use: bool = false,
    /// A C wrapper's source mark, if any. It does not change the function's type.
    c_call_mark: ?ast.CCallMark = null,
    /// `std::Reader.read`, or a function that implements it.
    reader_read: bool = false,
    /// The type parameters of a generic function: those of the type it is attached to,
    /// under the names its declaration gives them, then its own. A call gives each a type
    /// argument (see `C.Call`). Empty for a function that is not generic.
    type_params: []const Type = &.{},
    /// How many type parameters, at the start of `type_params`, the attached type gives.
    owner_type_params: usize = 0,
    /// Declaration diagnostics whose fixes can use a concrete type found at a callback use.
    single_type_params: []SingleTypeParam = &.{},
    /// The names of `type_params`, which its signature and its body may use.
    scope: []const Scoped = &.{},
    /// The type it is attached to, as its declaration writes it: of a generic one, the
    /// instance with its type parameters, as `Pair<A, B>` in `fn Pair<A, B>.new()`.
    owner_type: ?Type = null,
    /// What made it: a declaration, or a function of an interface, which has no body.
    /// Attached to the interface, `dispatch` is called through the table of the value it
    /// is called on. Attached to a type parameter the interface constrains, `constraint` is
    /// called on the type argument's function of the same name, once the instance is made.
    /// `required`: a function an interface requires of the type itself, `fn Self.new()`,
    /// attached to the interface and called by nothing: no table holds it, and a type
    /// parameter's `constraint` copy of it is what a body calls.
    kind: enum { declared, dispatch, constraint, required } = .declared,
    /// It gives its type the function of this interface, which fixes its signature: named as
    /// the function's own module writes it, where its errors are.
    fixed_by: ?[]const u8 = null,
    /// The writable signature that `#also_mut` adds.
    twin: bool = false,
    /// The compiler writes its body, from its type's marks, when a build first reaches it
    /// (`checker/wire.zig`): a `serialize` or `deserialize` its type doesn't declare.
    written: bool = false,
    /// Index of the other signature of the same declaration.
    pair: ?u32 = null,
    /// `mut` when the parameter borrows its value to change it, as `pos: mut usize` is; `own` when the
    /// function takes its value, as `item: own String` does. An `own` that has had an
    /// error, as on plain data, is not set: the parameter is taken read-only.
    pub const Param = struct {
        name: []const u8,
        type: Type,
        mut: bool = false,
        own: bool = false,
        /// The declaration's name offset, absent for a synthesized parameter.
        start: ?u32 = null,

        /// Only an explicitly function-typed, read-only parameter can receive a closure.
        pub fn borrowedCallback(p: Param, types: *const Types) bool {
            return !p.own and !p.mut and types.funcOf(p.type) != null;
        }
    };

    pub const SingleTypeParam = struct {
        diagnostic: usize,
        parameter: usize,
        argument: usize,
        has_callback: bool = false,
        /// Null before a use; `.err` if uses disagree.
        concrete: ?Type = null,
    };

    /// Whether it is the `cleanup` of a type that implements `std::Cleanup`.
    pub fn drops(sig: Signature) bool {
        return if (sig.fixed_by) |f| std.mem.eql(u8, f, "std::Cleanup") else false;
    }

    /// Whether a call writes `->` before its name: it is declared on a `mut` value.
    pub fn arrow(sig: Signature) bool {
        return sig.on_value and sig.params[0].mut;
    }

    /// Whether a call of it in either shape, with `.` or `->`, gets no error: its
    /// declaration has had one about its shape.
    pub fn anyShape(sig: Signature) bool {
        return sig.misdeclared or sig.shape_error;
    }

    /// The struct or enum it is called on or with, the one a function with the `attach`
    /// error takes first included.
    pub fn attachedTo(sig: Signature) ?u32 {
        if (sig.owner) |o| return o;
        if (sig.misdeclared) return sig.params[0].type.namedIndex();
        return null;
    }

    /// The built-in type `std` attached it to, which no module declares: `String` in
    /// `fn (s: String).trim()`, `u8` in `fn u8.parse(…)` (`std/string.kova`).
    pub fn builtin(sig: Signature) ?Type {
        return if (sig.owner == null) sig.owner_type else null;
    }
};

/// The mark `#used_up(…)` on a struct of `std` (design/effects.md, Cleanup):
/// a local of it is used up, by one of `ends` or a move, on every path that leaves its scope
/// but by an error, or it is `unfinished-writer`. The texts are what that error says, each
/// `{x}` the local's name and `{line}` a line's number.
pub const UsedUp = struct {
    /// The functions that end it, each taking it with `own`, in the order the error names
    /// them.
    ends: []const []const u8,
    /// What it is, as "a buffered writer".
    what: []const u8,
    /// What leaving it unfinished would do, as "the bytes it holds would be dropped with no
    /// line to say so".
    lost: []const u8,
    /// How to end it, in a function whose `try` can pass a `std::IoError` up.
    fix: []const u8,
    /// How to end it in one that can't; null where `fix` stands in both.
    fix_without_try: ?[]const u8 = null,
    /// What a use after the first of `ends` does instead, as a `flush` that keeps a writer.
    again: ?[]const u8 = null,
    /// A function that doesn't end it, though a reader may think so, as `flush`, and what
    /// the error adds when one is called before the exit.
    partial: ?[]const u8 = null,
    partial_note: ?[]const u8 = null,
    /// What a new value of a `var` that held one ended too early could be, as "a writer
    /// to another stream"; null where it has none.
    renew: ?[]const u8 = null,
    /// How to end it where `try` can pass the error up and the stream it holds, its first
    /// type argument, is marked too, as an `fs::Draft` under a buffered writer: `{y}` names
    /// the stream its end gives back, and `{stream}` is the stream's own `fix` for `{y}`.
    /// Null where `fix` stands.
    fix_stream: ?[]const u8 = null,

    /// The mark `#used_up(…)` among `marks`, read; null where there is none. A text it
    /// lacks, or one it doesn't know, is a bug of `std`'s, reported at the mark.
    pub fn of(arena: Allocator, diags: *diag.List, src: *const diag.Source, marks: []const ast.Mark) !?*const UsedUp {
        const m = for (marks) |m| {
            if (std.mem.eql(u8, m.name.text, "used_up")) break m;
        } else return null;
        var ends: std.ArrayList([]const u8) = .empty;
        var u: UsedUp = .{ .ends = &.{}, .what = "", .lost = "", .fix = "" };
        for (m.args) |a| {
            const text = a.text orelse {
                try ends.append(arena, a.name.text);
                continue;
            };
            inline for (.{ "what", "lost", "fix", "fix_without_try", "again", "partial", "partial_note", "renew", "fix_stream" }) |field| {
                if (std.mem.eql(u8, a.name.text, field)) {
                    @field(u, field) = text;
                    break;
                }
            } else try report(diags, src, a.name.start, "syntax", try diags.print("`#used_up` has no text `{s}`", .{a.name.text}), "remove it");
        }
        if (ends.items.len == 0 or u.what.len == 0 or u.lost.len == 0 or u.fix.len == 0) {
            try report(diags, src, m.start, "syntax", "`#used_up` names the functions that end the value, and has the texts `what`, `lost` and `fix`", null);
            return null;
        }
        u.ends = ends.items;
        const out = try arena.create(UsedUp);
        out.* = u;
        return out;
    }

    /// `text` with each `{x}` written as `x` and each `{line}` as `line`.
    pub fn fill(arena: Allocator, text: []const u8, x: []const u8, line: u32) ![]const u8 {
        const with_x = try std.mem.replaceOwned(u8, arena, text, "{x}", x);
        return std.mem.replaceOwned(u8, arena, with_x, "{line}", try std.fmt.allocPrint(arena, "{d}", .{line}));
    }

    /// The functions that end it, as "`finish` or `discard`" for `joint` "or".
    pub fn named(u: UsedUp, arena: Allocator, joint: []const u8) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (u.ends, 0..) |e, k| {
            const sep = if (k == 0) "" else if (k + 1 == u.ends.len) try std.fmt.allocPrint(arena, " {s} ", .{joint}) else ", ";
            try out.print(arena, "{s}`{s}`", .{ sep, e });
        }
        return out.items;
    }
};

/// Whether `marks` hold the mark `#name`.
pub fn hasMark(marks: []const ast.Mark, name: []const u8) bool {
    for (marks) |m| if (std.mem.eql(u8, m.name.text, name)) return true;
    return false;
}

/// The shape of a function type: the mode of each parameter, and whether it returns a value
/// (see `TypeInfo.func`).
pub const FuncShape = struct {
    modes: []const C.Mode,
    ret: bool,

    pub fn eql(a: FuncShape, b: FuncShape) bool {
        return a.ret == b.ret and std.mem.eql(C.Mode, a.modes, b.modes);
    }
};

/// Whether places `a` and `b`, as written, as `b.order` and `b.items`, are parts of one
/// local that neither holds the other.
pub fn partsApart(a: []const u8, b: []const u8) bool {
    const short, const long = if (a.len <= b.len) .{ a, b } else .{ b, a };
    if (!std.mem.startsWith(u8, long, short)) return true;
    return long.len > short.len and long[short.len] != '.' and long[short.len] != '[';
}

/// How a parameter of mode `m` is taken, as a message says it.
pub fn modeSaid(m: C.Mode) []const u8 {
    return switch (m) {
        .borrow => "read-only, with no word",
        .mut => "with `mut`",
        .own => "with `own`",
    };
}

/// The word a parameter's mode is written with, and the space after it: none for a borrow.
pub fn modeWord(m: C.Mode) []const u8 {
    return switch (m) {
        .borrow => "",
        .mut => "mut ",
        .own => "own ",
    };
}

/// An interface of the module.
pub const Iface = struct {
    decl: ast.Interface,
    /// Before flattening. A descendant inherits these once per ancestor, not
    /// the ancestor's already remapped receivers or its implicit format slot.
    own: []const Slot = &.{},
    /// The interfaces it extends, written after `extends`, by index.
    extends: []const u32 = &.{},
    /// Every interface it extends, directly or through another, each once.
    ancestors: []const u32 = &.{},
    /// Its functions, those of the interfaces it extends included, each name once, then
    /// `std::Format`'s `format`, which every interface has: the order of its table.
    /// Each is declared on a value: a value of the interface has these and no other.
    slots: []const Slot = &.{},
    /// Its functions on the type itself, `fn Self.new() Self`, those of the interfaces it
    /// extends included: called on a type or a type parameter, never through a table, so
    /// none is in `slots`.
    statics: []const Slot = &.{},
    /// Every type implements it without naming it, as `std::Format`, which `std`
    /// declares: a value of any type is borrowed as it, an interface value included, and a
    /// type that doesn't write a function of it has the compiler's in its table.
    every: bool = false,
    /// Every error type implements it, as `std::Error`, which `std` declares with no
    /// functions of its own: a value of any error type is borrowed as it.
    errors: bool = false,
    /// Every type that has `std::AnyThread` implements it, as `std::AnyThread`, which
    /// `std` declares with no functions of its own: a value of any such type is borrowed as it.
    threads: bool = false,

    pub const Slot = struct {
        /// The function attached to the interface, called through the table, by index in
        /// the module's table.
        sig: u32,
        /// Its declaration, in the interface that declares it.
        decl: ast.Fn,
        /// It is `std::Format`'s `format`, which every type has: the table holds the
        /// type's own or the compiler's, and a type implementing the interface needn't
        /// write it. An interface that declares `format` itself has its own slot instead.
        format: bool = false,
    };

    /// Whether a value of it can be passed where interface `to` is taken: it is `to`, or
    /// extends it.
    pub fn reaches(it: Iface, self: u32, to: u32) bool {
        return self == to or std.mem.indexOfScalar(u32, it.ancestors, to) != null;
    }

    /// How many functions it has besides the `format` every interface has.
    pub fn functions(it: Iface) usize {
        var n: usize = 0;
        for (it.slots) |x| n += @intFromBool(!x.format);
        return n;
    }
};

/// Whether `name` is what a loop names its position, as in `for i, x in xs`: as the second
/// name it reads as Zig's and Odin's order, `|x, i|`. The position is an index, never a key,
/// so `key` names the item, as in `for i, key in keys`.
pub fn isPositionName(name: []const u8) bool {
    const names: []const []const u8 = &.{ "i", "j", "idx", "index" };
    for (names) |n| {
        if (std.mem.eql(u8, name, n)) return true;
    }
    return false;
}

/// Whether `for x, i in xs` names the item first and the index second: `i` reads as an
/// index, `x` doesn't. `loop-order`'s fix swaps them; for `for mut x, i in xs`, `loop-mut`'s
/// (`parser.zig`), which writes the loop's `mut` where it goes too.
pub fn indexSecond(first: []const u8, second: []const u8) bool {
    return isPositionName(second) and !isPositionName(first) and !std.mem.eql(u8, first, "_");
}

/// What a name a loop over a list or an iterator binds names (see `LocalDecl.loop.item`).
pub const ItemRole = enum { item, index, yielded };

/// A name, for `writeNames`.
pub const NameOnly = struct { name: []const u8 };

/// What a literal or a pattern names: a struct, or a variant of an enum, with its fields.
/// A literal of either follows the same rules, and so do the messages about it.
pub const Record = struct {
    /// The struct, or the enum of the variant `variant`. A message names the record as its
    /// file writes it before the `{` (see `nameIn`): `Point`, or `Shape.Circle`.
    of: TypeInfo,
    variant: ?u32 = null,
    fields: []const TypeInfo.Field,

    pub fn field(r: Record, name: []const u8) ?u32 {
        for (r.fields, 0..) |f, i| {
            if (std.mem.eql(u8, f.name, name)) return @intCast(i);
        }
        return null;
    }
};

/// One numbering, two buffers. Only the suffix grows or moves during a job.
/// Frozen rows have their memoized properties filled before publication.
pub const Infos = struct {
    frozen: C.Frozen(TypeInfo) = .{},
    local: []TypeInfo,
    len: usize,

    pub fn init(local: []TypeInfo) Infos {
        return .{ .local = local, .len = local.len };
    }
    pub fn until(rows: Infos, end: usize) Infos {
        if (end <= rows.frozen.len) return .{ .frozen = rows.frozen.until(end), .local = &.{}, .len = end };
        return .{ .frozen = rows.frozen, .local = rows.local[0 .. end - rows.frozen.len], .len = end };
    }
};

pub inline fn infoAt(infos: Infos, i: usize) *TypeInfo {
    C.Reads.note(.info, i);
    return if (i < infos.frozen.len) @constCast(infos.frozen.get(i)) else &infos.local[i - infos.frozen.len];
}

pub inline fn allInfos(infos: Infos) [2][]TypeInfo {
    C.Reads.note(.info, null);
    return .{ @constCast(infos.frozen.all()), infos.local };
}

pub inline fn typeSlice(ts: *const Types) Infos {
    return .{ .frozen = ts.frozen, .local = ts.list.items, .len = ts.frozen.len + ts.list.items.len };
}

pub inline fn storedTypeAt(ts: *const Types, i: usize) *TypeInfo {
    return infoAt(ts.typeSlice(), i);
}

pub inline fn storedTypes(ts: *const Types) Infos {
    C.Reads.note(.info, null);
    return ts.typeSlice();
}

/// Each side allocates its declarations first, then constructed rows. IDs are
/// global; searches follow source precedence (package before library).
pub const Runs = struct {
    prefix_end: u32 = 0,
    start: u32 = 0,
    end: u32 = 0,

    pub fn contains(r: Runs, id: usize) bool {
        return id < r.prefix_end or (r.start <= id and id < r.end);
    }

    pub fn count(r: Runs) u32 {
        return r.end - r.start + r.prefix_end;
    }

    pub fn idAt(r: Runs, ordinal: usize) u32 {
        const k: u32 = @intCast(ordinal);
        const n = r.end - r.start;
        return if (k < n) r.start + k else k - n;
    }
};

const Overlay = @import("type_job.zig").Overlay;
pub const Names = Overlay(std.StringHashMapUnmanaged(u32), []const u8, u32);

/// During collection only the new run can be extended or edited. Inherited
/// slots and constraints can refer back to a signature in either run.
pub const Signatures = struct {
    frozen: C.Frozen(Signature) = .{},
    local: std.ArrayList(Signature) = .empty,
    // Only the declaring module can supply an implementation. Keep the
    // first declaration (before its twin); include generated methods as
    // they are appended, but never inherited or constraint slots.
    declared: Table.AttachedIndex = .empty,

    pub fn method(s: *const Signatures, owner: u32, name: []const u8) ?u32 {
        return s.declared.get(.{ .owner = owner, .name = name });
    }
    pub fn writtenMethod(s: *const Signatures, run: Runs, owner: u32, name: []const u8) ?u32 {
        const i = s.method(owner, name) orelse return null;
        return if (i < run.end) i else null;
    }
    /// The unpublished signatures under construction in this pass.
    pub fn building(s: *const Signatures) []Signature {
        return s.local.items;
    }
    pub fn count(s: *const Signatures) usize {
        return s.frozen.len + s.local.items.len;
    }
    pub fn get(s: *const Signatures, i: usize) Signature {
        return if (i < s.frozen.len) s.frozen.get(i).* else s.local.items[i - s.frozen.len];
    }
    pub fn edit(s: *Signatures, i: usize) *Signature {
        return &s.local.items[i - s.frozen.len];
    }
    pub fn append(s: *Signatures, a: std.mem.Allocator, sig: Signature) !void {
        if (sig.kind == .declared) if (sig.owner) |owner| {
            _ = try s.declared.getOrPutValue(a, .{ .owner = owner, .name = sig.short }, @intCast(s.count()));
        };
        try s.local.append(a, sig);
    }
};

/// The structs and enums and the signatures of a module's functions, in the order they
/// are declared. A call names a function by its index in `sigs`, which is also its index
/// in `C.Module.functions`, and the struct or enum `i` is `Type.ofNamed(i)`.
pub const Table = struct {
    receipt: ?*@import("body_receipt.zig").Lane = null,
    export_facts: bool = false,
    facts_census: ?*@import("../facts_census.zig").Census = null,
    /// Only during pass 1, when an array length evaluates a constant before all aliases resolve.
    resolving: ?*@import("declarations.zig").Resolver = null,
    /// Type uses from constant expressions; bodies return their uses separately.
    type_used: []bool = &.{},
    function_values: []bool = &.{},
    sigs: C.Frozen(Signature) = .{},
    /// Written functions (including twins), before dispatch and generated slots.
    written: Runs = .{},
    nominal: Runs = .{},
    prefix: ?*const Table = null,
    layouts: C.Frozen(C.TypeDecl) = .{},
    leaves: ?*const @import("fingerprints.zig").Library = null,
    /// The first plain function of each name: of the module's own files by its name, and of
    /// `std`'s source by its module's path and its name, as `std::testing::expect`. A
    /// function attached to a type is found through its type.
    by_name: Names,
    attached: Overlay(AttachedIndex, AttachedKey, u32) = .empty,
    /// Generic method candidates before the receiver is known, in declaration order.
    context_methods: Overlay(std.StringHashMapUnmanaged(std.ArrayList(u32)), []const u8, std.ArrayList(u32)) = .empty,
    /// First paired signature of each short name, before resolving the receiver.
    first_paired: Names = .empty,
    operators: @import("declared_operators.zig").Index = .empty,
    /// Of each struct or enum, by its declaration, the first function on its value but its
    /// `cleanup`, by index in `sigs` (`held.zig`, `heldWhy`).
    value_fns: Overlay(std.AutoHashMapUnmanaged(u32, u32), u32, u32) = .empty,
    /// The structs and enums, then the type parameters and the instances of generic
    /// types. A body gets a private store over the package's published types.
    list: *Types,
    /// The first struct or enum of each name.
    type_by_name: Names,
    /// Functions declared attached to something that is not a struct or enum of the
    /// module, as `u32.double`. Their declaration has the error, so calls of them get none.
    rejected: []const Rejected,
    /// The functions of a type that give an interface it implements its functions, and
    /// each `cleanup` of `std::Cleanup`. A table, an instance or a drop calls them, which no body
    /// shows, so each counts as called.
    implementing: []const u32 = &.{},
    /// The functions `std` attaches to built-in types (see `Signature.builtin`), by index
    /// in `sigs`: a call on a `String` looks here, not through every function.
    builtins: []const u32 = &.{},
    /// `std`'s hashes (see `C.Hashing`), which native lowering calls when needed (see `instantiate`'s `hashes`).
    hashing: ?C.Hashing = null,
    /// The `export fn`s of the package being built, which C calls: roots, as `main` is.
    exports: []const Exported = &.{},
    io_exports: []const @import("exports.zig").IoExport = &.{},
    /// The type of each test's parameter, in the order of the tests: `std::Io`, `err`
    /// after an error, or null for a test with none.
    test_io: []const ?Type = &.{},
    /// The constants. Their values are worked out before any body is checked (see
    /// `checkConstant`), and a body only reads them.
    consts: *Consts,
    /// The files checked, whose trees a fix that edits each call of a function walks
    /// (`habits/io.zig`, `missingCapability`).
    units: []const Unit = &.{},
    /// The producer indexes source locations and only the scopes with C
    /// imports. Ordinary checks keep their units and scopes package-local.
    sources: std.StringHashMapUnmanaged(*const diag.Source) = .empty,
    c_files: []const FileScope = &.{},
    import_members: C.Frozen(@import("declarations.zig").ImportMember) = .{},

    pub fn source(t: *const Table, name: []const u8) ?*const diag.Source {
        for (t.units) |u| if (std.mem.eql(u8, name, u.src.name)) return u.src;
        return if (t.prefix) |base| base.sources.get(name) else null;
    }

    const AttachedIndex = std.HashMapUnmanaged(AttachedKey, u32, AttachedKey.Context, std.hash_map.default_max_load_percentage);
    const AttachedKey = struct {
        owner: u32,
        name: []const u8,

        const Context = struct {
            pub fn hash(_: @This(), key: AttachedKey) u64 {
                return std.hash.Wyhash.hash(key.owner, key.name);
            }

            pub fn eql(_: @This(), a: AttachedKey, b: AttachedKey) bool {
                return a.owner == b.owner and std.mem.eql(u8, a.name, b.name);
            }
        };
    };

    pub fn indexAttached(t: *Table, arena: Allocator) !void {
        if (t.prefix) |base| {
            t.first_paired.parent = &base.first_paired;
            t.value_fns.parent = &base.value_fns;
            t.attached.parent = &base.attached;
        }
        for (t.localSigs(), t.written.start..) |sig, i| {
            if (sig.pair != null) {
                const first = try t.first_paired.own.getOrPut(arena, sig.short);
                if (!first.found_existing) first.value_ptr.* = @intCast(i);
            }
            // mayScanCall considers twins and interface requirements too.
            if (sig.type_params.len != sig.owner_type_params and (sig.attachedTo() != null or sig.builtin() != null)) {
                const bucket = try t.context_methods.own.getOrPut(arena, sig.short);
                if (!bucket.found_existing) bucket.value_ptr.* = .empty;
                try bucket.value_ptr.append(arena, @intCast(i));
            }
            if (sig.owner) |o| if (sig.on_value and !sig.drops()) {
                const first = try t.value_fns.own.getOrPut(arena, o);
                if (!first.found_existing) first.value_ptr.* = @intCast(i);
            };
            // Start from the written declaration; a call with `->` selects its twin.
            if (sig.twin) continue;
            // Neither an interface nor its value has a function on the type itself.
            if (sig.kind == .required) continue;
            const of = sig.attachedTo() orelse continue;
            const key: AttachedKey = .{ .owner = t.typeAt(of).decl(of), .name = sig.short };
            const entry = try t.attached.own.getOrPut(arena, key);
            if (!entry.found_existing) entry.value_ptr.* = @intCast(i);
        }
    }

    pub const Rejected = struct { owner: []const u8, name: []const u8 };

    pub fn find(t: *const Table, name: []const u8) ?u32 {
        if (kernel.enabled) if (kernel.active) |trace| {
            const result = t.by_name.get(name);
            trace.noteSymbol(&t.by_name, name, result);
            return result;
        };
        return t.by_name.get(name);
    }

    pub inline fn sigAt(t: *const Table, i: usize) *const Signature {
        C.Reads.note(.sig, i);
        return if (i < t.written.start) t.prefix.?.sigs.get(i) else t.sigs.get(i - t.written.start);
    }

    pub inline fn sigCount(t: *const Table) usize {
        return t.sigs.len + t.written.start;
    }

    /// An indexed search over both runs depends on absent candidates too,
    /// even when every individual row visited is already in the key.
    pub fn sigScanEnd(t: *const Table) usize {
        C.Reads.note(.sig, null);
        return t.sigCount();
    }
    pub fn sigRuns(t: *const Table) [2][]const Signature {
        C.Reads.note(.sig, null);
        return .{ if (t.prefix) |p| p.sigs.all() else &.{}, t.sigs.all() };
    }
    pub fn signatureRows(t: *const Table) C.Frozen(Signature) {
        return t.sigs;
    }
    pub inline fn localSigs(t: *const Table) []const Signature {
        C.Reads.note(.sig, null);
        return t.sigs.all();
    }

    pub inline fn typeAt(t: *const Table, i: usize) *TypeInfo {
        return t.list.typeAt(i);
    }

    /// Pass a slice to helpers that use infoAt. A body may add an instance, which
    /// can move the list, so take it again after anything that resolves a type.
    pub inline fn types(t: *const Table) Infos {
        return t.list.typeSlice();
    }

    pub inline fn allTypes(t: *const Table) Infos {
        return t.list.allTypes();
    }

    /// The struct or enum `name` names, written in `src` (see `typeIndex`).
    pub fn findType(t: *const Table, file: *const FileScope, name: []const u8) ?u32 {
        return typeIndex(&t.type_by_name, file, name);
    }

    /// The type of `std` named `name`, as `std::Io`, by index.
    pub fn stdType(t: *const Table, name: []const u8) ?u32 {
        return t.list.std_decls.get(name);
    }

    /// Specialization diagnoses a nested optional passed as Serialize but admits no witness.
    pub fn invalidOptionalWitness(t: *const Table, impl: Type, iface: u32) bool {
        return impl.depth() > 1 and t.stdType("serde::Serialize") == iface;
    }

    /// The function named `name` that `std` attaches to the built-in type `ty`, as
    /// `String.trim` (see `Signature.builtin`).
    pub fn findBuiltin(t: *const Table, ty: Type, name: []const u8) ?u32 {
        for (t.builtins) |i| {
            if (t.sigAt(i).builtin() == ty and std.mem.eql(u8, t.sigAt(i).short, name)) return i;
        }
        return null;
    }

    /// The first function named `name` attached to the struct or enum `s`, or to the
    /// generic one `s` is an instance of.
    pub fn findAttached(t: *const Table, s: u32, name: []const u8) ?u32 {
        const d = t.typeAt(s).decl(s);
        return t.attached.get(.{ .owner = d, .name = name });
    }

    /// Whether the `format` struct or enum `s` writes gives its literal form too, so the
    /// compiler writes none for it: a type of `std` that is no error, as `Map`, `Set`,
    /// `std::HandleMap` and `std::Duration`, whose `format` writes a literal of its own
    /// (provisional; design/strings.md, Formatting values into a string). The `format` of any other
    /// type, an error of `std`
    /// included, gives its text only, and so does that of a struct of `std` whose every
    /// field is `pub`, as `time::DateTime`: a program writes its literal, the compiler's.
    pub fn formatIsLiteral(t: *const Table, s: u32) bool {
        const d = t.typeAt(t.typeAt(s).decl(s)).*;
        if (d.variants == null and d.fields.len > 0) {
            const open = for (d.fields) |f| {
                if (!f.public) break false;
            } else true;
            if (open) return false;
        }
        return d.src.in_std and !d.is_error;
    }

    /// The header of function `sig` for a fix to show, up to its name: `fn (p: Point).len`,
    /// `fn Point.new` or `fn total`.
    pub fn head(t: *const Table, arena: Allocator, sig: Signature) ![]const u8 {
        // A function with the `attach` error is shown declared on the value it takes first.
        const word = if (sig.iterator) "iterator" else "fn";
        if (sig.on_value) return std.fmt.allocPrint(arena, "{s} ({s}: {s}{s}){s}{s}", .{ word, sig.params[0].name, if (sig.params[0].mut) "mut " else if (sig.params[0].own) "own " else "", sig.owner_text orelse try t.typeName(arena, sig.params[0].type, sig.src), if (sig.params[0].mut) "->" else ".", sig.short });
        if (sig.owner_text) |o| return std.fmt.allocPrint(arena, "{s} {s}.{s}", .{ word, o, sig.short });
        return std.fmt.allocPrint(arena, "{s} {s}", .{ word, sig.short });
    }

    pub fn isRejected(t: *const Table, owner: []const u8, name: []const u8) bool {
        for (t.rejected) |r| {
            if (std.mem.eql(u8, r.owner, owner) and std.mem.eql(u8, r.name, name)) return true;
        }
        return false;
    }

    /// A type's name as the source of the file `reader` writes it (see `typeNameIn`).
    pub fn typeName(t: *const Table, arena: Allocator, ty: Type, reader: ?*const diag.Source) ![]const u8 {
        return typeNameIn(arena, t.types(), ty, reader);
    }
};

/// A name that stands for a type in a declaration or a body: a type parameter, as `T` in
/// `fn max<T>(…)`.
pub const Scoped = struct { name: []const u8, type: Type };

/// The module's constants. A constant's value is a literal, or operators and number
/// conversions applied to literals and other constants: it is checked as an expression of
/// a body with no locals, then worked out here, so each use of the constant is its value,
/// a checked literal. One constant may use another declared anywhere in the
/// module, so each is worked out the first time it is needed, and one met again while it
/// is being worked out is defined through itself.
pub const Consts = struct {
    frozen: C.Frozen(Constant) = .{},
    list: []Constant = &.{},
    /// Each constant by its name, as a function is (see `Table.by_name`).
    by_name: Names = .empty,
    /// The constants being worked out, the innermost last, for the error of a cycle.
    stack: std.ArrayList(u32) = .empty,

    pub inline fn at(k: *const Consts, i: usize) *Constant {
        C.Reads.note(.constant, i);
        return if (i < k.frozen.len) @constCast(k.frozen.get(i)) else &k.list[i - k.frozen.len];
    }

    pub inline fn count(k: *const Consts) usize {
        return k.list.len + k.frozen.len;
    }

    pub fn markUsed(k: *const Consts, i: usize) void {
        if (i >= k.frozen.len) k.at(i).used = true;
    }
    pub fn runs(k: *const Consts) [2][]const Constant {
        C.Reads.note(.constant, null);
        return .{ k.frozen.all(), k.list };
    }
    pub inline fn local(k: *const Consts) []Constant {
        C.Reads.note(.constant, null);
        return k.list;
    }
};

pub const Constant = struct {
    decl: ast.Const,
    /// Written `pub`: other modules can use it.
    public: bool = false,
    src: *const diag.Source,
    file: *const FileScope,
    line: u32,
    in_test_file: bool,
    /// The type written, or `err` when it is missing or has had its error. Read before
    /// the fields of the structs, so an array's length can name a constant, and each
    /// resolved the first time it is needed (see `Resolver.constType`).
    type: Type,
    type_state: enum { unresolved, resolving, resolved } = .unresolved,
    state: enum { unchecked, checking, checked } = .unchecked,
    /// Once checked: the literal it stands for, of `type`, or the error expression.
    value: ?*C.Expr = null,
    /// Another constant's value uses it. A body's use is in `BodyResult.consts`.
    used: bool = false,
    /// Once checked: the `c::` name its value reads, as `EOF`, itself or through another
    /// constant, which then is `through`; null when it reads none. An `export const` can't
    /// (see `exports.constants`): a C value differs by target, and the header is one file.
    c_from: ?CFrom = null,

    pub const CFrom = struct { name: []const u8, through: ?[]const u8 = null };
};

/// The functions of struct or enum `type` that `==`, `<`, `.hash()`, a drop and a clone
/// call, by index in the module's functions: its own, or of an
/// instance, theirs for its type arguments.
pub const TypeFns = struct { type: u32, eq: ?u32 = null, lt: ?u32 = null, hash: ?u32 = null, drop: ?u32 = null, clone: ?u32 = null, format: ?u32 = null };

/// A function type as the checked tree gives it.
pub fn checkedFunc(arena: Allocator, f: Types.FuncType) !C.Func {
    const params = try arena.alloc(C.Func.Param, f.params.len);
    for (params, f.params, f.modes) |*p, t, m| p.* = .{ .type = t, .mode = m };
    return .{ .params = params, .ret = f.ret };
}

/// A module's path as a C name gives it: each name after its length, `8wordfreq4text` for
/// `wordfreq::text`. A name may hold `_`, and a function's `__`, so joining them with `__`
/// would give `p::a_b`'s `f` and `p::a`'s `b__f`, or `p::a__b` and `p::a::b`, one C name;
/// and the leading digit keeps the path apart from `std`'s modules and the root's names.
pub fn cModule(arena: Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var parts = std.mem.splitSequence(u8, path, "::");
    while (parts.next()) |part| try out.print(arena, "{d}{s}", .{ part.len, part });
    return out.items;
}

test cModule {
    const arena = std.testing.allocator;
    var a: std.heap.ArenaAllocator = .init(arena);
    defer a.deinit();
    try std.testing.expectEqualStrings("8wordfreq4text", try cModule(a.allocator(), "wordfreq::text"));
    try std.testing.expectEqualStrings("1p4a__b", try cModule(a.allocator(), "p::a__b"));
    try std.testing.expectEqualStrings("1p1a1b", try cModule(a.allocator(), "p::a::b"));
    // A digit after a component's frame belongs to that component, not the next length.
    try std.testing.expectEqualStrings("1p4a_121b", try cModule(a.allocator(), "p::a_12::b"));
    try std.testing.expectEqualStrings("1p6a_121b", try cModule(a.allocator(), "p::a_121b"));
}

/// The modules the declarations of `file` name, before `::` in a type of a field, a
/// parameter or a return value, a constraint or an interface named, or a constant's value:
/// `std` in `std::HandleMap`, and `text` in `text::Word`, each found through the file's imports.
pub fn declModules(file: *const FileScope, tree: ast.File, set: *ModuleSet) void {
    const Of = struct {
        pub fn text(f: *const FileScope, out: *ModuleSet, t: []const u8) void {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, t, from, "::")) |k| : (from = k + 2) {
                var a = k;
                while (a > 0 and (std.ascii.isAlphanumeric(t[a - 1]) or t[a - 1] == '_')) a -= 1;
                // The first segment of a path only: `std` of `std::HandleMap`.
                if (a >= 2 and std.mem.eql(u8, t[a - 2 .. a], "::")) continue;
                // `std::List` has its error, whose fix leaves `std` out.
                if (f.stdBuiltin(t[a..]) != null) continue;
                if (f.lookup(t[a..k])) |m| if (f.imported(m)) out.set(m);
            }
        }

        pub fn fields(f: *const FileScope, out: *ModuleSet, list: []const ast.Field) void {
            for (list) |x| {
                text(f, out, x.type_name.text);
                if (x.default) |e| text(f, out, f.src.text[e.start..e.end]);
            }
        }

        pub fn params(f: *const FileScope, out: *ModuleSet, list: []const ast.TypeParam) void {
            for (list) |t| for (t.constraints) |c| text(f, out, c.text);
        }

        pub fn head(f: *const FileScope, out: *ModuleSet, x: ast.Fn) void {
            for (x.params) |p| text(f, out, p.type_name.text);
            if (x.ret) |r| text(f, out, r.text);
            if (x.owner) |o| text(f, out, o.text);
            params(f, out, x.type_params);
        }
    };
    for (tree.decls) |decl| switch (decl) {
        .@"struct" => |st| {
            Of.fields(file, set, st.fields);
            Of.params(file, set, st.params);
            for (st.implements) |p| Of.text(file, set, p.text);
        },
        .@"enum" => |en| {
            for (en.variants) |v| Of.fields(file, set, v.fields);
            Of.params(file, set, en.params);
            for (en.implements) |p| Of.text(file, set, p.text);
        },
        .interface => |it| {
            for (it.fns) |f| Of.head(file, set, f);
            for (it.extends) |p| Of.text(file, set, p.text);
        },
        .func => |f| Of.head(file, set, f),
        .alias => |a| Of.text(file, set, a.target.text),
        .builtin => |b| {
            for (b.implements) |p| Of.text(file, set, p.text);
            for (b.conditions) |c| for (c.param.constraints) |q| Of.text(file, set, q.text);
        },
        .@"const" => |d| {
            if (d.type_name) |t| Of.text(file, set, t.text);
            // Another module's constant in the value, as `scan::max_digits`.
            Of.text(file, set, file.src.text[d.value.start..d.value.end]);
        },
        .@"test" => |t| for (t.params) |p| Of.text(file, set, p.type_name.text),
    };
}

test "imports past the first 256 modules count in declarations and bodies of just their file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Unreached library modules still have indices, without needing source files.
    var library: [256][]const u8 = undefined;
    for (&library, 0..) |*path, i| path.* = try std.fmt.allocPrint(a, "std::m{d}", .{i});
    const pkg: Package = .{ .name = "pkg", .dep = false, .public = &.{}, .deps = &.{} };
    var sources = [_]diag.Source{
        try .init(a, "data.kova", "pub struct Item { pub n: u32 }\n"),
        try .init(a, "calc.kova", "pub fn twice(n: u32) u32 { return n +% n }\n"),
        try .init(a, "used.kova", "import pkg::data\nimport pkg::calc\npub fn value(x: data::Item) u32 { return calc::twice(x.n) }\n"),
        try .init(a, "unused.kova", "import pkg::calc\n"),
    };
    var units: [sources.len]Unit = undefined;
    var diags: diag.List = .{ .arena = a };
    for (&sources, &units, [_][]const u8{ "pkg::data", "pkg::calc", "pkg", "pkg" }) |*src, *unit, module| {
        src.module = module;
        src.package = &pkg;
        src.root = std.mem.eql(u8, module, pkg.name);
        unit.* = .{ .src = src, .file = try @import("../parser.zig").parseStd(a, src, &diags) };
    }
    _ = try @import("../checker.zig").check(a, &units, &library, &diags, .{ .purpose = .fast }, "");
    try std.testing.expectEqual(1, diags.items.items.len);
    try std.testing.expectEqualStrings("unused-import", diags.items.items[0].name);
    try std.testing.expectEqualStrings("unused.kova", diags.items.items[0].file);
}

pub fn checkedFields(arena: Allocator, fields: []const TypeInfo.Field) ![]C.TypeDecl.Field {
    const out = try arena.alloc(C.TypeDecl.Field, fields.len);
    for (fields, out) |f, *o| o.* = .{ .name = f.name, .type = f.type, .indirect = f.indirect, .c_at = if (f.c) |x| .{ .offset = x.offset, .alignment = x.alignment } else null };
    return out;
}

/// Whether `diags` holds an error, other than a file that isn't formatted.
pub fn hasError(diags: []const diag.Diagnostic) bool {
    for (diags) |d| {
        if (isError(d)) return true;
    }
    return false;
}

fn isError(d: diag.Diagnostic) bool {
    return !d.warning and !std.mem.eql(u8, d.name, "format");
}

/// The lines of each file that hold an error, as `hasError` counts them, in a list of
/// diagnostics that only grows: each diagnostic is read once, when first asked about, so
/// asking for every function of a file costs its lines and errors, not their product.
pub const ErrorLines = struct {
    files: std.StringHashMapUnmanaged(std.DynamicBitSetUnmanaged) = .empty,
    read: usize = 0,

    /// Whether `diags`, the list this has read the start of, holds an error in `src` between
    /// the lines of the offsets `span`.
    pub fn has(e: *ErrorLines, arena: Allocator, diags: []const diag.Diagnostic, src: *const diag.Source, span: [2]u32) !bool {
        std.debug.assert(e.read <= diags.len);
        for (diags[e.read..]) |d| if (isError(d)) {
            const lines = try e.files.getOrPut(arena, d.file);
            if (!lines.found_existing) lines.value_ptr.* = .{};
            const set = lines.value_ptr;
            if (d.line >= set.bit_length) try set.resize(arena, @max(d.line + 1, 2 * set.bit_length), false);
            set.set(d.line);
        };
        e.read = diags.len;
        const set = e.files.get(src.name) orelse return false;
        const first = src.lineCol(span[0]).line;
        const last = @min(src.lineCol(span[1]).line + 1, set.bit_length);
        for (first..@max(first, last)) |line| {
            if (set.isSet(line)) return true;
        }
        return false;
    }
};

test usesOf {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out: std.ArrayList(u32) = .empty;
    const text = "import std::math\n\n// math::PI in a comment\nfn f() f64 {\n    return math::PI + mymath::x(\"http://a\") + math::sqrt(2.0)\n}\nfn g(c: u8) bool {\n    return c == '\"' && \"a//b\".len() > 0 && math::PI > 1.0\n}\n";
    try usesOf(arena.allocator(), text, "math", &out);
    try t.expectEqual(@as(usize, 3), out.items.len);
    try t.expectEqualStrings("math::PI", text[out.items[0]..][0..8]);
}

test "usesOf reads a string with strings and characters inside its values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var out: std.ArrayList(u32) = .empty;
    const text = "let a = \"${c == '\"'} ${f(\"a//b\")} ${math::PI}\" + math::E\n// math::TAU\n";
    try usesOf(arena.allocator(), text, "math", &out);
    try t.expectEqual(@as(usize, 2), out.items.len);
    try t.expectEqualStrings("math::E", text[out.items[1]..][0..7]);
}

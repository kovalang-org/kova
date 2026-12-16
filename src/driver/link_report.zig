//! Explain missing C inputs and linker failures.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const package = @import("../package.zig");
const deps = @import("../deps.zig");
const c_header = @import("../c_header_table.zig");
const Sanitizer = @import("c_build.zig").Sanitizer;
const host = @import("../host/target.zig");
const object_symbols = @import("../object_symbols.zig");
const Symbol = object_symbols.Symbol;
const ar = @import("../native/ar.zig");
const Fragment = @import("../native/image.zig").Fragment;

/// The message and the fix of `c-left-out`: `who`, the file that includes it as the message
/// names it, includes `left`; `source`, the C source of the package being built that reads
/// it, by its path, or null for `c.h`'s.
pub fn leftOutError(diags: *diag.List, who: []const u8, source: ?[]const u8, left: LeftOut) !struct { message: []const u8, fix: []const u8 } {
    const tail = "which the package doesn't hold as a dependency: it builds here, and fails in a package that depends on it";
    if (left.link) |l| return .{
        .message = if (source != null and std.mem.eql(u8, source.?, left.rel))
            try diags.print("{s} is {s}, {s}", .{ who, if (std.mem.eql(u8, l, left.rel)) "a link" else try diags.print("below the link `{s}`", .{l}), tail })
        else if (std.mem.eql(u8, l, left.rel))
            try diags.print("{s} includes `{s}`, a link, {s}", .{ who, left.rel, tail })
        else
            try diags.print("{s} includes `{s}`, through the link `{s}`, {s}", .{ who, left.rel, l, tail }),
        .fix = try diags.print("replace the link `{s}` with what it points to: as a dependency, a package holds no links", .{l}),
    };
    const message = try diags.print("{s} includes `{s}`, {s}", .{ who, left.rel, tail });
    if (package.moduleFixturePath(left.rel)) return .{
        .message = message,
        .fix = try diags.print("move `{s}` out of `testdata/` and include it by its new path: a dependency holds no test fixtures", .{left.rel}),
    };
    const holds = "as a dependency, a package holds `kova.toml`, `c.h`, `src/`, and each source of `[c]` with the directory it is in at the top, or alone at the top";
    const b = source orelse return .{ .message = message, .fix = try diags.print("write its declarations in `c.h`, or move it below the directory of a source `[c]` lists, and include it by its new path: {s}", .{holds}) };
    const fix = if (std.mem.indexOfScalar(u8, b, '/')) |slash|
        try diags.print("move `{s}` below `{s}/`, where the source is, and include it by its new path: {s}", .{ left.rel, b[0..slash], holds })
    else
        try diags.print("move `{s}` and the headers it includes into a directory, as `vendor/`, and list it there, as `vendor/{s}`: {s}", .{ b, b, holds });
    return .{ .message = message, .fix = fix };
}

/// A file of the package being built that its files as a dependency leave out, by its path
/// from the package's directory: one `deps.keeps` doesn't hold, or one it holds but reached
/// through `link`, the first part of its path that is a link, which a fetch drops
/// (`deps.treeHash`).
const LeftOut = struct { rel: []const u8, link: ?[]const u8 = null };

/// The file `read`, absolute, when it is one of the package in `dir`, whose `[c]` is `c`, and
/// its files as a dependency leave it out; else null.
pub fn leftOut(arena: Allocator, io: Io, c: package.CTable, dir: []const u8, read: []const u8) !?LeftOut {
    const file = try std.fs.path.resolveAlloc(arena, &.{read});
    if (!std.mem.startsWith(u8, file, dir) or file.len <= dir.len or file[dir.len] != '/') return null;
    const rel = file[dir.len + 1 ..];
    const sources = try arena.alloc([]const u8, c.sources.len);
    for (c.sources, sources) |x, *v| v.* = x.value;
    if (!deps.keeps(sources, rel)) return .{ .rel = rel };
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |_| {
        const part = if (parts.index) |i| rel[0 .. i - 1] else rel;
        const stat = Io.Dir.cwd().statFile(io, file[0 .. dir.len + 1 + part.len], .{ .follow_symlinks = false }) catch return null;
        if (stat.kind == .sym_link) return .{ .rel = rel, .link = part };
    }
    return null;
}

/// After a failed link: whether the linker found no library
/// `c` lists, no C function a `c.h` declares, a function or variable a `c.h` defines
/// more than once, or a name a member it took of a static library `c` lists defines and
/// `program` (`duplicates`' objects) or another such member defines too, each then reported
/// on `out` as an error of the manifest, of `c.h`, or where `duplicates` reports it. Keep
/// the raw output when these errors do not explain it all.
pub fn linkFailed(arena: Allocator, env: *const std.process.Environ.Map, out: *Io.Writer, module: C.Module, packages: package.PackageRows, c: package.CBuild, linked: std.process.RunResult, sanitize: Sanitizer, program: []const Defining) !bool {
    const report = try LinkerReport.init(arena, linked.stderr);
    var diags: diag.List = .{ .arena = arena };
    // Which members the link takes is the linker's answer, read off its report, never
    // worked out here: the error is the one `duplicates` gives, with the linker's member.
    const members = try duplicateMembers(arena, report, c.libs);
    const by_members = if (members.len == 0) &.{} else try duplicateErrors(&diags, module, packages, try withMembers(arena, program, members));
    for (by_members) |name| _ = report.find(&duplicate_phrases, name);
    // A program links a system library only for the machine kova runs on (`Cross`).
    const shared = if (host.target.os == .macos) "dylib" else "so";
    const search = if (env.get("LIBRARY_PATH")) |p| (if (p.len > 0) try diags.print("its own directories and `LIBRARY_PATH`'s, `{s}`", .{p}) else null) else null;
    for (c.libs) |l| {
        const said = report.find(&.{ "cannot find -l", "unable to find library -l", "library not found for -l", "library not found: ", "library '" }, l.name) orelse continue;
        const detail = try diags.print("  the linker: {s}\n", .{said});
        for (l.asked) |a| {
            const fix = if (a.owner.dep)
                try diags.print("install the library `{s}`, which the dependency `{s}` {s} links, as its documentation says; where the linker doesn't look, add its directory to `LIBRARY_PATH`", .{ l.name, a.owner.name, a.owner.version })
            else
                try diags.print("install the library with its development files; where the linker doesn't look, add the directory that holds `lib{s}.{s}` or `lib{s}.a` to `LIBRARY_PATH`; or correct the name", .{ l.name, shared, l.name });
            try diags.addDetail(a.src, a.at, "c-lib", try diags.print("the linker finds no C library `{s}` in {s}", .{ l.name, search orelse "its own directories, and `LIBRARY_PATH` is not set" }), fix, detail);
        }
    }
    for (module.c_headers) |h| for (h.externs) |x| {
        // One `c.h` defines is called through the side file's wrapper, which calls it by
        // its own symbol: one C's `inline` (no `static`) leaves undefined.
        const name = if (x.wraps) |n| .{ n, h.table.functions.get(n).? } else for (h.table.functions.keys(), h.table.functions.values()) |n, f| {
            if (std.mem.eql(u8, f.symbol, x.symbol)) break .{ n, f };
        } else continue;
        const said = (try undefinedSymbol(arena, report, name[1].symbol)) orelse continue;
        const at = name[1].at;
        try diags.items.append(arena, .{
            .name = "c-link",
            .file = try c_header.shownFile(arena, h.path, h.shown, at.file),
            .line = at.line,
            .col = at.col,
            .line_text = at.text,
            .message = if (x.wraps != null)
                try diags.print("the linker finds no `{s}`, which `c.h` defines `inline` and not `static`: C makes no symbol of such a definition, and no C file declares it `extern`", .{name[0]})
            else
                try diags.print("the linker finds no `{s}`, which `c.h` declares and the program calls: no library `[c] libs` lists and no source of `[c] sources` defines it", .{name[0]}),
            .fix = if (x.wraps != null) "define it `static inline` in `c.h`" else "list the library that defines it in `kova.toml`'s `[c]`, as `libs = [\"z\"]` for zlib's, or the C file that does in `sources`",
            .detail = try diags.print("  the linker: {s}\n", .{said}),
        });
    };
    // What `duplicates` finds before the link, should the linker find more.
    const defined = try cDefinitions(arena, module);
    for (defined.keys(), defined.values()) |symbol, d| {
        if (contains(by_members, symbol)) continue;
        const said = (try duplicateCDefinition(arena, report, symbol, !d.function and sanitize == .address)) orelse continue;
        try diags.items.append(arena, try d.duplicate(&diags, packages, try diags.print("the linker finds `{s}` defined more than once: `{s}` defines it with a symbol, and each C file that includes `{s}` defines it again, a source of `[c] sources` or the one kova compiles to call its inline functions", .{ d.name, d.h.shown, d.h.shown }), try diags.print("  the linker: {s}\n", .{said})));
    }
    if (diags.items.items.len == 0) return false;
    try diag.render(out, diags.items.items);
    if (linked.stdout.len != 0 or report.hasUnreported())
        try out.print("\nlinker output:\n{s}{s}", .{ linked.stdout, linked.stderr });
    return true;
}

/// A function or variable a `c.h` defines with a symbol, which each C file that includes it
/// defines too: two `[c] sources`, or one and the side file, where it is `inline` with a
/// declaration that gives it a symbol, as C99's `extern inline` (not in `Table.symbols`, so
/// not weak there).
const CDefinition = struct {
    name: []const u8,
    at: c_header.Where,
    h: C.CHeader,
    function: bool,

    /// The error at the definition, with `message`.
    fn duplicate(d: CDefinition, diags: *diag.List, packages: package.PackageRows, message: []const u8, detail: ?[]const u8) !diag.Diagnostic {
        const shown = d.h.shown;
        return .{
            .name = "c-link",
            .file = try c_header.shownFile(diags.arena, d.h.path, shown, d.at.file),
            .line = d.at.line,
            .col = d.at.col,
            .line_text = d.at.text,
            .message = message,
            .fix = if (packages.get(d.h.dep)) |dep|
                try diags.print("`{s}` is its author's C: {s}", .{ shown, try dep.anotherVersion(diags.arena) })
            else if (d.function)
                try diags.print("define it `static inline` in `{s}`; or define it in one source of `[c] sources` alone, and only declare it in `{s}`", .{ shown, shown })
            else
                try diags.print("define it in one source of `[c] sources` alone, and in `{s}` only declare it, with `extern` before it", .{shown}),
            .detail = detail,
        };
    }
};

/// Each function and variable the module's `c.h` define with a symbol, by symbol.
fn cDefinitions(arena: Allocator, module: C.Module) !std.StringArrayHashMapUnmanaged(CDefinition) {
    var defined: std.StringArrayHashMapUnmanaged(CDefinition) = .empty;
    for (module.c_headers) |h| {
        for (h.table.functions.keys(), h.table.functions.values()) |name, f| if (f.defined) try defined.put(arena, f.symbol, .{ .name = name, .at = f.at, .h = h, .function = true });
        for (h.table.symbols) |name| if (h.table.globals.get(name)) |g| try defined.put(arena, name, .{ .name = name, .at = g.at, .h = h, .function = false });
    }
    return defined;
}

/// An object the program links and its external symbols (`object_symbols`), for `duplicates`.
pub const Defining = struct {
    by: union(enum) {
        /// A source of `[c] sources`.
        source: package.CSource,
        /// The side file of a `c.h` (`c_side.zig`).
        side: C.CHeader,
        /// The program's own object.
        kova,
        /// `std`'s C of the module at this path under `std/` (`crypto`).
        std: []const u8,
        /// A member of a static library `[c] libs` lists that the link took, as the linker
        /// says: `archive` is the library's file name, `lib<name>.a`.
        member: Member,
    },
    symbols: []const Symbol,

    /// How a message names it.
    fn shown(d: Defining, diags: *diag.List) ![]const u8 {
        return switch (d.by) {
            .source => |s| if (s.owner.dep) try diags.print("`{s}@{s}/{s}`", .{ s.owner.name, s.owner.version, s.path }) else try diags.print("`{s}`", .{s.path}),
            .side => |h| try diags.print("the C file kova compiles to call `{s}`'s inline functions", .{h.shown}),
            .kova => "the program's Kova code",
            .std => |m| try diags.print("the C of `std::{s}`", .{try std.mem.replaceOwned(u8, diags.arena, m, "/", "::")}),
            .member => |m| try diags.print("`{s}({s})`, which the link takes from the library `{s}`", .{ m.archive, m.name, m.lib.name }),
        };
    }
};

/// A member of the static library `lib`, whose file is `archive` (`lib<name>.a`).
pub const Member = struct { lib: package.CLib, archive: []const u8, name: []const u8 };

/// `program`, `duplicates`' objects, with `members` before the program's own object.
pub fn withMembers(arena: Allocator, program: []const Defining, members: []const Defining) ![]const Defining {
    const c_objects = if (program.len != 0 and program[program.len - 1].by == .kova) program[0 .. program.len - 1] else program;
    return std.mem.concat(arena, Defining, &.{ c_objects, members, program[c_objects.len..] });
}

/// Each C name two of `objects` define, as `c-link` errors on `out`; whether there is one.
/// `std`'s C is one of them, for each module the program links, as a program's C or
/// export may define one of its names too: the linker would stop, or on macOS, where the
/// archive's member gives way, bind the program's in place of `std`'s.
/// A weak definition gives way to another, so it is no second one; a common one (C's
/// `int x;` under `-fcommon`) is a definition. A name C reserves for its implementation (one
/// that starts with `__`, or `_` and a capital), as a sanitizer's, is the compiler's.
/// Checked before the link, as linkers differ: one keeps a duplicate that another drops
/// unused or merges, and one stops at the first. The program's own object, if any, is the
/// last of `objects`.
pub fn duplicates(arena: Allocator, out: *Io.Writer, module: C.Module, packages: package.PackageRows, objects: []const Defining, code: []const Fragment) !bool {
    var diags: diag.List = .{ .arena = arena };
    const reported = try duplicateErrors(&diags, module, packages, objects);
    // A dependency may only declare the name. Its c:: call or function pointer
    // would then bind to the export, giving Kova code the real io through C.
    for (module.localFunctions()) |f| if (f.exported) |x| {
        if (!x.header or !x.io or contains(reported, f.name)) continue;
        for (module.c_headers) |h| {
            const dep = packages.get(h.dep) orelse continue;
            for (h.names) |name| {
                const decl = h.table.functions.getPtr(name) orelse continue;
                if (decl.defined or !std.mem.eql(u8, decl.symbol, f.name)) continue;
                if (!importsC(code, f.name)) continue;
                try diags.items.append(arena, .{
                    .name = "c-link",
                    .file = x.at.file,
                    .line = x.at.line,
                    .col = x.at.col,
                    .line_text = x.line_text,
                    .message = try diags.print("`c::{s}` in dependency `{s}` would reach this export by its C name `{s}`, giving it the real `io` that only C's own call may get", .{ name, dep.name, f.name }),
                    .fix = try diags.print("rename the export so `{s}` names only the C function `{s}` expects", .{ f.name, dep.name }),
                });
                break;
            }
        }
    };
    if (diags.items.items.len == 0) return false;
    try diag.render(out, diags.items.items);
    return true;
}

// The header records names in unreached bodies too. Only a reference in
// the image can bind to an export. Look only on a possible name clash.
fn importsC(code: []const Fragment, name: []const u8) bool {
    for (code) |fragment| for (fragment.symbols) |sym| {
        if (sym.linkage != .imported) continue;
        const n = sym.linkage.imported;
        if (std.mem.eql(u8, n.scope, @import("../native/symbols.zig").foreign_scope) and std.mem.eql(u8, n.spelling, name)) return true;
    };
    return false;
}

/// `duplicates`' errors, on `diags`; the names they are of.
fn duplicateErrors(diags: *diag.List, module: C.Module, packages: package.PackageRows, objects: []const Defining) ![]const []const u8 {
    const arena = diags.arena;
    var reported: std.ArrayList([]const u8) = .empty;
    // By name, the objects that define it, in `objects`' order.
    var by_name: std.StringArrayHashMapUnmanaged(std.ArrayList(u32)) = .empty;
    for (objects, 0..) |o, i| for (o.symbols) |s| {
        if (s.kind == .undefined or s.kind == .weak or reserved(s.name)) continue;
        // A library's tentative definition gives way to another, as `-fno-common` doesn't
        // build it.
        if (s.kind == .common and o.by == .member) continue;
        // The program's own object counts only where C defines the name too.
        const list = if (o.by == .kova) by_name.getPtr(s.name) orelse continue else list: {
            const gop = try by_name.getOrPut(arena, s.name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            break :list gop.value_ptr;
        };
        if (list.items.len == 0 or list.items[list.items.len - 1] != i) try list.append(arena, @intCast(i));
    };
    var defined: ?std.StringArrayHashMapUnmanaged(CDefinition) = null;
    for (by_name.keys(), by_name.values()) |name, list| {
        if (list.items.len < 2) continue;
        const defs = list.items;
        if (defined == null) defined = try cDefinitions(arena, module);
        try reported.append(arena, name);
        // Each object but the first, as `x`, `x and y`, `x, y and z`.
        var all: Io.Writer.Allocating = .init(arena);
        for (defs, 0..) |d, k| {
            if (k != 0) try all.writer.writeAll(if (k == defs.len - 1) " and " else ", ");
            try all.writer.writeAll(try objects[d].shown(diags));
        }
        const kova = objects[defs[defs.len - 1]].by == .kova;
        // `std`'s C, whose names the program can't take, as the link can't tell the two apart.
        const in_std = for (defs) |d| {
            if (objects[d].by == .std) break objects[d];
        } else null;
        const std_names = "the C names of `std`'s C all start with `kova_`, and one without that prefix never clashes with them";
        const export_at = if (kova) for (module.localFunctions()) |f| {
            if (f.exported) |x| if (x.header and std.mem.eql(u8, f.name, name)) break x;
        } else null else null;
        // A library's member among them, the first.
        const member = for (defs) |d| {
            if (objects[d].by == .member) break objects[d].by.member;
        } else null;
        if (export_at) |x| {
            const c_defs = defs[0 .. defs.len - 1];
            const first = try objects[c_defs[0]].shown(diags);
            try diags.items.append(arena, .{
                .name = "c-link",
                .file = x.at.file,
                .line = x.at.line,
                .col = x.at.col,
                .line_text = x.line_text,
                .message = if (objects[c_defs[0]].by == .member)
                    try diags.print("`{s}`, the C name of this export, is defined too by {s}: a program holds one `{s}`", .{ name, first, name })
                else
                    try diags.print("`{s}`, the C name of this export, is defined by {s} too: a program holds one `{s}`", .{ name, first, name }),
                .fix = if (in_std != null)
                    try diags.print("rename the function: {s}", .{std_names})
                else if (objects[c_defs[0]].by == .member)
                    "rename the function"
                else
                    try diags.print("rename the function, or the definition in {s}; for C to call this function, only declare `{s}` there", .{ first, name }),
            });
            continue;
        }
        if (defined.?.get(name)) |d| if (member == null) {
            if (in_std) |o| {
                var named = try d.duplicate(diags, packages, try diags.print("`{s}` defines `{s}` with a symbol, and so does {s}: a program holds one `{s}`", .{ d.h.shown, d.name, try o.shown(diags), d.name }), null);
                if (d.h.dep == null) named.fix = try diags.print("rename it in `{s}`: {s}", .{ d.h.shown, std_names });
                try diags.items.append(arena, named);
                continue;
            }
            try diags.items.append(arena, try d.duplicate(diags, packages, try diags.print("`{s}` defines `{s}` with a symbol, so each C file that includes it defines `{s}` too: {s} do, and a program holds one `{s}`", .{ d.h.shown, d.name, d.name, all.written(), d.name }), null));
            continue;
        };
        // At the first source of the package being built that defines it, else the first,
        // else at the line of `[c] libs` of the first library.
        var at: ?Defining = null;
        for (defs) |d| if (objects[d].by == .source) {
            const s = objects[d].by.source;
            if (at == null or (at.?.by.source.owner.dep and !s.owner.dep)) at = objects[d];
        };
        if (at == null) at = .{ .by = .{ .member = member orelse continue }, .symbols = &.{} };
        var others: Io.Writer.Allocating = .init(arena);
        var n: usize = 0;
        for (defs) |d| {
            if (same(objects[d], at.?)) continue;
            n += 1;
            if (n != 1) try others.writer.writeAll(if (n == defs.len - 1) " and " else ", ");
            try others.writer.writeAll(try objects[d].shown(diags));
        }
        const self = try at.?.shown(diags);
        // A member's name ends in a clause, which a comma closes.
        const message = try diags.print("{s}{s} defines `{s}`, and so does {s}: a program holds one `{s}`", .{ self, if (at.?.by == .member) "," else "", name, others.written(), name });
        const s = switch (at.?.by) {
            .source => |s| s,
            .member => |m| {
                const asked = for (m.lib.asked) |x| {
                    if (!x.owner.dep) break x;
                } else m.lib.asked[0];
                try diags.add(asked.src, asked.at, "c-link", message, if (asked.owner.dep)
                    try diags.print("the library `{s}` is one the dependency `{s}` links: {s}", .{ m.lib.name, asked.owner.name, try asked.owner.anotherVersion(arena) })
                else if (defined.?.get(name)) |d|
                    try diags.print("in `{s}`, only declare `{s}`: the library defines it", .{ d.h.shown, name })
                else
                    try diags.print("link a build of the library that doesn't define `{s}`, or link one of these libraries alone: a library's C isn't changed here", .{name}));
                continue;
            },
            else => unreachable,
        };
        try diags.add(s.src, s.at, "c-link", message, if (s.owner.dep)
            try diags.print("{s} is its author's C: {s}", .{ self, try s.owner.anotherVersion(arena) })
        else if (in_std != null)
            try diags.print("rename `{s}` in {s}, or make it `static` there: {s}", .{ name, self, std_names })
        else if (member != null)
            try diags.print("rename `{s}` in {s}, or make it `static` there; or define it there no more, and the program calls the library's", .{ name, self })
        else if (kova)
            try diags.print("rename `{s}` in {s}, or make it `static` there", .{ name, self })
        else if (declaredIn(module, name)) |h|
            try diags.print("define it in one of {s} alone: `{s}` declares it, so the program calls one `{s}`", .{ all.written(), h.shown, name })
        else
            try diags.print("make it `static` in {s}, or rename it there; for C files to share one `{s}`, define it in one alone and declare it `extern` in the others", .{ self, name }));
    }
    return reported.items;
}

/// The linkers' phrases for a name defined twice: GNU ld's, LLD's and Apple ld's.
const duplicate_phrases = [_][]const u8{ "multiple definition of `", "duplicate symbol: ", "duplicate symbol '_" };

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The members of static libraries `libs` lists that a link names, each with C names.
const MemberSet = struct {
    libs: []const package.CLib,
    found: std.ArrayList(struct { member: Member, symbols: std.ArrayList(Symbol) }) = .empty,

    /// The library whose file `path` is, if `libs` lists it.
    fn libOf(set: MemberSet, path: []const u8) ?package.CLib {
        const base = std.fs.path.basename(path);
        const name = std.mem.cutPrefix(u8, base, "lib") orelse return null;
        const lib = std.mem.cutSuffix(u8, name, ".a") orelse return null;
        for (set.libs) |l| if (std.mem.eql(u8, l.name, lib)) return l;
        return null;
    }

    /// Adds `symbols` to the member `name` of `path`, a library of `libs`; nothing where
    /// `libs` doesn't list it.
    fn add(set: *MemberSet, arena: Allocator, path: []const u8, name: []const u8, symbols: []const Symbol) !void {
        const lib = set.libOf(path) orelse return;
        const archive = std.fs.path.basename(path);
        const entry = for (set.found.items) |*f| {
            if (std.mem.eql(u8, f.member.archive, archive) and std.mem.eql(u8, f.member.name, name)) break f;
        } else entry: {
            try set.found.append(arena, .{ .member = .{ .lib = lib, .archive = archive, .name = name }, .symbols = .empty });
            break :entry &set.found.items[set.found.items.len - 1];
        };
        try entry.symbols.appendSlice(arena, symbols);
    }

    /// The members as `duplicates`' objects, in the order `libs` lists their libraries,
    /// then by name, so the errors don't depend on the order a linker reports them in.
    fn objects(set: MemberSet, arena: Allocator) ![]const Defining {
        const Found = @TypeOf(set.found.items[0]);
        std.mem.sort(Found, set.found.items, set.libs, struct {
            fn less(libs: []const package.CLib, x: Found, y: Found) bool {
                const xi = for (libs, 0..) |l, i| {
                    if (std.mem.eql(u8, l.name, x.member.lib.name)) break i;
                } else unreachable;
                const yi = for (libs, 0..) |l, i| {
                    if (std.mem.eql(u8, l.name, y.member.lib.name)) break i;
                } else unreachable;
                return xi < yi or (xi == yi and std.mem.order(u8, x.member.name, y.member.name) == .lt);
            }
        }.less);
        const out = try arena.alloc(Defining, set.found.items.len);
        for (set.found.items, out) |f, *o| o.* = .{ .by = .{ .member = f.member }, .symbols = f.symbols.items };
        return out;
    }
};

/// The members of static libraries `libs` lists that GNU ld or LLD names in `report` as a
/// definition of a name defined twice, each with those names: GNU ld's
/// `<dir>/lib<x>.a(<member>)` on its line, or on the `in function` heading above it, and
/// after `first defined here`'s `; `; LLD's `<member>:(…) in archive <dir>/lib<x>.a` on the
/// `>>>` lines below `duplicate symbol: `.
fn duplicateMembers(arena: Allocator, report: LinkerReport, libs: []const package.CLib) ![]const Defining {
    if (libs.len == 0) return &.{};
    var set: MemberSet = .{ .libs = libs };
    var lines: std.ArrayList([]const u8) = .empty;
    var split = std.mem.splitScalar(u8, report.text, '\n');
    while (split.next()) |line| try lines.append(arena, line);
    for (lines.items, 0..) |line, i| {
        if (std.mem.indexOf(u8, line, duplicate_phrases[0])) |at| {
            const rest = line[at + duplicate_phrases[0].len ..];
            const end = std.mem.indexOfScalar(u8, rest, '\'') orelse continue;
            const name: []const Symbol = &.{.{ .name = rest[0..end], .kind = .strong }};
            const heading = i > 0 and std.mem.indexOf(u8, lines.items[i - 1], ": in function `") != null;
            if (!try gnuMembers(&set, arena, line[0..at], name) and heading) _ = try gnuMembers(&set, arena, lines.items[i - 1], name);
            _ = try gnuMembers(&set, arena, rest[end..], name);
        } else if (std.mem.indexOf(u8, line, duplicate_phrases[1])) |at| {
            const name: []const Symbol = &.{.{ .name = std.mem.trimEnd(u8, line[at + duplicate_phrases[1].len ..], " \r"), .kind = .strong }};
            for (lines.items[i + 1 ..]) |below| {
                const object = std.mem.cutPrefix(u8, below, ">>> ") orelse break;
                const in = std.mem.indexOf(u8, object, " in archive ") orelse continue;
                const member = std.mem.trimStart(u8, object[0..in], " ");
                try set.add(arena, std.mem.trimEnd(u8, object[in + " in archive ".len ..], " \r"), member[0 .. std.mem.indexOf(u8, member, ":(") orelse member.len], name);
            }
        }
    }
    return set.objects(arena);
}

/// Adds to `set` each member GNU ld names in `text` as `<dir>/lib<x>.a(<member>)`, with
/// `name`; whether `text` names one of an archive.
fn gnuMembers(set: *MemberSet, arena: Allocator, text: []const u8, name: []const Symbol) !bool {
    var any = false;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, ".a(")) |i| : (from = i + 3) {
        const close = std.mem.indexOfScalarPos(u8, text, i + 3, ')') orelse break;
        const start = if (std.mem.lastIndexOfScalar(u8, text[0..i], ' ')) |k| k + 1 else 0;
        try set.add(arena, text[start .. i + 2], text[i + 3 .. close], name);
        any = true;
    }
    return any;
}

/// Apple ld's `-why_load` phrases, before the member it took: `'_f' caused load of
/// <dir>/lib<x>.a[<n>](<member>)`, and `forced load of` for one a flag takes whole.
const why_load = [_][]const u8{ " caused load of ", " forced load of " };

/// After a link for macOS with `-why_load`, whose output is `text`: the members of static
/// libraries `libs` lists that it took, each with its symbols (`object_symbols`), as
/// `duplicates`' objects. A member kova can't read is left out.
pub fn takenMembers(arena: Allocator, io: Io, text: []const u8, libs: []const package.CLib) ![]const Defining {
    if (libs.len == 0) return &.{};
    var set: MemberSet = .{ .libs = libs };
    var archives: std.StringHashMapUnmanaged([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    next: while (lines.next()) |line| {
        const ref = for (why_load) |p| {
            if (std.mem.indexOf(u8, line, p)) |k| break std.mem.trimEnd(u8, line[k + p.len ..], " \r");
        } else continue;
        const open = std.mem.lastIndexOfScalar(u8, ref, '(') orelse continue;
        if (!std.mem.endsWith(u8, ref, ")")) continue;
        const name = ref[open + 1 .. ref.len - 1];
        var path = ref[0..open];
        // The member's place in the archive, which tells apart two members of one name.
        var position: ?usize = null;
        if (std.mem.endsWith(u8, path, "]")) if (std.mem.lastIndexOfScalar(u8, path, '[')) |b| {
            position = std.fmt.parseInt(usize, path[b + 1 .. path.len - 1], 10) catch null;
            path = path[0..b];
        };
        if (set.libOf(path) == null) continue;
        const gop = try archives.getOrPut(arena, path);
        if (!gop.found_existing) gop.value_ptr.* = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch "";
        var first: ?[]const u8 = null;
        var members = ar.Members.init(gop.value_ptr.*) catch continue;
        const body = while (members.next() catch continue :next) |m| {
            if (!std.mem.eql(u8, m.name, name)) continue;
            if (position == null or position == members.position) break m.body;
            if (first == null) first = m.body;
        } else first orelse continue;
        const symbols = object_symbols.object(arena, body) catch |err| switch (err) {
            error.InvalidObject => continue,
            else => |e| return e,
        };
        try set.add(arena, path, name, symbols);
    }
    return set.objects(arena);
}

/// `text` without `-why_load`'s lines, as a link without it would print.
pub fn withoutWhyLoad(arena: Allocator, text: []const u8) ![]u8 {
    var kept: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (for (why_load) |p| {
            if (std.mem.indexOf(u8, line, p) != null) break true;
        } else false) continue;
        try kept.appendSlice(arena, line);
        if (lines.index != null) try kept.append(arena, '\n');
    }
    return kept.items;
}

/// Whether `x` and `y` are one object: one source, or one library's member.
fn same(x: Defining, y: Defining) bool {
    return switch (x.by) {
        .source => |s| y.by == .source and y.by.source.src == s.src and y.by.source.at == s.at,
        .member => |m| y.by == .member and std.mem.eql(u8, y.by.member.archive, m.archive) and std.mem.eql(u8, y.by.member.name, m.name),
        else => false,
    };
}

/// The `c.h` that declares the function or variable `symbol`, if one does.
fn declaredIn(module: C.Module, symbol: []const u8) ?C.CHeader {
    for (module.c_headers) |h| {
        for (h.table.functions.values()) |f| if (std.mem.eql(u8, f.symbol, symbol)) return h;
        if (h.table.globals.contains(symbol)) return h;
    }
    return null;
}

/// Whether C reserves `name` for its implementation: it starts with `__`, or `_` and a
/// capital letter.
fn reserved(name: []const u8) bool {
    return name.len >= 2 and name[0] == '_' and (name[1] == '_' or std.ascii.isUpper(name[1]));
}

const LinkerReport = struct {
    text: []const u8,
    matched: []bool,

    fn init(arena: Allocator, text: []const u8) !LinkerReport {
        const matched = try arena.alloc(bool, std.mem.count(u8, text, "\n") + 1);
        @memset(matched, false);
        return .{ .text = text, .matched = matched };
    }

    /// Mark every occurrence of this diagnostic; return the first, from the phrase on.
    fn find(report: LinkerReport, phrases: []const []const u8, name: []const u8) ?[]const u8 {
        var first: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, report.text, '\n');
        var n: usize = 0;
        next_line: while (lines.next()) |line| : (n += 1) {
            for (phrases) |p| {
                var from: usize = 0;
                while (std.mem.indexOfPos(u8, line, from, p)) |i| : (from = i + 1) {
                    const rest = line[i + p.len ..];
                    if (!std.mem.startsWith(u8, rest, name)) continue;
                    const after = rest[name.len..];
                    if (after.len > 0 and (std.ascii.isAlphanumeric(after[0]) or std.mem.indexOfScalar(u8, "_-+.", after[0]) != null)) continue;
                    report.matched[n] = true;
                    if (first == null) first = line[i..];
                    continue :next_line;
                }
            }
        }
        return first;
    }

    /// Only discard known driver summaries, headings and location-only lines: GNU ld's
    /// `in function`, and Apple ld's lines indented below a reported one (where it is
    /// referenced from, the objects that define it) and LLD's `>>>` ones. With any other unmatched line, keep
    /// the complete raw output, including its context.
    fn hasUnreported(report: LinkerReport) bool {
        var lines = std.mem.splitScalar(u8, report.text, '\n');
        var above = false;
        for (report.matched) |matched| {
            const line = lines.next().?;
            const below = std.mem.startsWith(u8, line, "    ") or std.mem.startsWith(u8, line, ">>> ");
            if (!below) above = matched;
            if (matched or line.len == 0 or (below and above)) continue;
            if (std.mem.eql(u8, line, "collect2: error: ld returned 1 exit status") or
                std.mem.eql(u8, line, "clang: error: linker command failed with exit code 1 (use -v to see invocation)")) continue;
            if (std.mem.startsWith(u8, line, "/usr/bin/ld: ") and std.mem.endsWith(u8, line, "':") and
                std.mem.indexOf(u8, line, ": in function `") != null) continue;
            if (std.mem.startsWith(u8, line, apple_undefined) or
                std.mem.startsWith(u8, line, "ld: symbol(s) not found for architecture ") or
                isDuplicateSummary(line)) continue;
            return true;
        }
        return false;
    }
};

/// Apple ld's heading of the symbols it finds no definition of, each quoted below it.
const apple_undefined = "Undefined symbols for architecture ";

/// Apple ld's count of the duplicates it listed: `ld: 2 duplicate symbols` (ld-prime),
/// `ld: 1 duplicate symbol for architecture arm64` (ld64).
fn isDuplicateSummary(line: []const u8) bool {
    if (!std.mem.startsWith(u8, line, "ld: ")) return false;
    const rest = std.mem.trimStart(u8, line[4..], "0123456789");
    return rest.len < line.len - 4 and std.mem.startsWith(u8, rest, " duplicate symbol");
}

/// The linker's line that `symbol` is undefined: GNU ld's, LLD's, or Apple ld's, which
/// quotes it with C's `_` below its heading, given here with the heading. Apple's form is
/// read only below that heading and with its closing quote, so a cut line matches nothing.
fn undefinedSymbol(arena: Allocator, report: LinkerReport, symbol: []const u8) !?[]const u8 {
    if (report.find(&.{ "undefined reference to `", "undefined symbol: " }, symbol)) |said| return said;
    var lines = std.mem.splitScalar(u8, report.text, '\n');
    const heading = while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, apple_undefined)) break line;
    } else return null;
    const said = report.find(&.{"  \"_"}, try std.mem.concat(arena, u8, &.{ symbol, "\"" })) orelse return null;
    return try std.mem.concat(arena, u8, &.{ heading, " ", said[2 .. "  \"_".len + symbol.len + 1] });
}

/// The linker's first line, with cache paths removed and an ASan ODR indicator
/// spelled as its global. GNU ld can report both (GCC) or only the indicator (Clang).
fn duplicateCDefinition(arena: Allocator, report: LinkerReport, symbol: []const u8, asan_global: bool) !?[]const u8 {
    const phrases = &duplicate_phrases;
    const real = report.find(phrases, symbol);
    var alias: ?struct { line: []const u8, prefix: []const u8 } = null;
    if (asan_global) for ([_][]const u8{ "__odr_asan_gen_", "__odr_asan." }) |prefix| {
        const name = try std.mem.concat(arena, u8, &.{ prefix, symbol });
        if (report.find(phrases, name)) |line| if (alias == null) {
            alias = .{ .line = line, .prefix = prefix };
        };
    };
    const said = real orelse if (alias) |matched| matched.line else return null;
    const end = std.mem.indexOf(u8, said, "; ") orelse std.mem.indexOf(u8, said, " in:") orelse said.len;
    if (real != null) return said[0..end];
    const prefix = alias.?.prefix;
    const start = std.mem.indexOf(u8, said, prefix).?;
    return try std.mem.concat(arena, u8, &.{ said[0..start], said[start + prefix.len .. end] });
}

test duplicateCDefinition {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const gnu = "/usr/bin/ld: b.o:(.bss+0x0): multiple definition of `__odr_asan_gen_counter'; a.o: first defined here\n";
    const report = try LinkerReport.init(a, gnu);
    try std.testing.expectEqual(null, try duplicateCDefinition(a, report, "count", true));
    try std.testing.expectEqual(null, try duplicateCDefinition(a, report, "counter", false));
    try std.testing.expect(report.hasUnreported());
    try std.testing.expectEqualStrings("multiple definition of `counter'", (try duplicateCDefinition(a, report, "counter", true)).?);
    try std.testing.expect(!report.hasUnreported());
    const lld = "ld.lld: error: duplicate symbol: __odr_asan_gen_counter\n";
    try std.testing.expectEqualStrings("duplicate symbol: counter", (try duplicateCDefinition(a, try LinkerReport.init(a, lld), "counter", true)).?);
    const real = "ld.lld: error: duplicate symbol: counter\n";
    const gcc = "/usr/bin/ld: b.o:(.bss+0x40): multiple definition of `__odr_asan.counter'; a.o: first defined here\n";
    const both = try LinkerReport.init(a, gnu ++ real ++ real ++ gcc);
    try std.testing.expectEqualStrings("duplicate symbol: counter", (try duplicateCDefinition(a, both, "counter", true)).?);
    try std.testing.expect(!both.hasUnreported());
    const mixed = try LinkerReport.init(a, gnu ++ "/usr/bin/ld: b.o: in function `bump':\nb.c:(.text+0x1): undefined reference to `unrelated'\n");
    try std.testing.expectEqualStrings("multiple definition of `counter'", (try duplicateCDefinition(a, mixed, "counter", true)).?);
    try std.testing.expect(mixed.hasUnreported());
    const apple = try LinkerReport.init(a,
        \\duplicate symbol '_counter' in:
        \\    /tmp/b.o
        \\    /tmp/a.o
        \\duplicate symbol '_count' in:
        \\    /tmp/b.o
        \\    /tmp/a.o
        \\ld: 2 duplicate symbols
        \\
    );
    try std.testing.expectEqualStrings("duplicate symbol '_counter'", (try duplicateCDefinition(a, apple, "counter", false)).?);
    try std.testing.expect(apple.hasUnreported());
    _ = try duplicateCDefinition(a, apple, "count", false);
    try std.testing.expect(!apple.hasUnreported());
    try std.testing.expect(isDuplicateSummary("ld: 1 duplicate symbol for architecture arm64"));
    try std.testing.expect(!isDuplicateSummary("ld: warning: duplicate symbol '_x'"));
    try std.testing.expect(!isDuplicateSummary("ld:  duplicate symbols"));
}

test duplicateMembers {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const libs: []const package.CLib = &.{ .{ .name = "tally", .asked = &.{} }, .{ .name = "more", .asked = &.{} } };
    const gnu =
        \\/usr/bin/ld: /l/libmore.a(more.o): in function `shared':
        \\more.c:(.text+0x0): multiple definition of `shared'; /l/libtally.a(tally.o):tally.c:(.text+0x9): first defined here
        \\/usr/bin/ld: /l/libtally.a(tally.o):(.bss+0x0): multiple definition of `count'; /tmp/k/main.o:(.bss+0x0): first defined here
        \\/usr/bin/ld: /l/libz.a(z.o):(.bss+0x0): multiple definition of `unlisted'; /tmp/k/main.o:(.bss+0x0): first defined here
        \\
    ;
    const lld =
        \\ld.lld: error: duplicate symbol: count
        \\>>> defined at main.c
        \\>>>            /tmp/k/main.o:(count)
        \\>>> defined at tally.c
        \\>>>            tally.o:(.bss+0x0) in archive /l/libtally.a
        \\
        \\ld.lld: error: duplicate symbol: shared
        \\>>> defined at tally.c
        \\>>>            tally.o:(shared) in archive /l/libtally.a
        \\>>> defined at more.c
        \\>>>            more.o:(.text+0x0) in archive /l/libmore.a
        \\
    ;
    for ([_][]const u8{ gnu, lld }) |text| {
        const members = try duplicateMembers(a, try LinkerReport.init(a, text), libs);
        try std.testing.expectEqual(2, members.len);
        try std.testing.expectEqualStrings("libtally.a", members[0].by.member.archive);
        try std.testing.expectEqualStrings("tally.o", members[0].by.member.name);
        try std.testing.expectEqual(2, members[0].symbols.len);
        try std.testing.expectEqualStrings("libmore.a", members[1].by.member.archive);
        try std.testing.expectEqualStrings("more.o", members[1].by.member.name);
        try std.testing.expectEqualStrings("shared", members[1].symbols[0].name);
    }
    try std.testing.expectEqualStrings("ld: warning: x\n", try withoutWhyLoad(a, "'_more' caused load of /l/libmore.a[2](more.o)\nld: warning: x\n"));
}

test LinkerReport {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const gnu = try LinkerReport.init(a, "/usr/bin/ld: cannot find -lzz: No such file or directory\n/usr/bin/ld: cannot find -lz: No such file or directory\ncollect2: error: ld returned 1 exit status\n");
    try std.testing.expectEqualStrings("cannot find -lz: No such file or directory", gnu.find(&.{"cannot find -l"}, "z").?);
    try std.testing.expectEqual(null, gnu.find(&.{"cannot find -l"}, "m"));
    try std.testing.expect(gnu.hasUnreported());
    _ = gnu.find(&.{"cannot find -l"}, "zz");
    try std.testing.expect(!gnu.hasUnreported());
    const lld = try LinkerReport.init(a, "ld.lld: error: unable to find library -lz\n");
    try std.testing.expectEqualStrings("unable to find library -lz", lld.find(&.{ "cannot find -l", "unable to find library -l" }, "z").?);
    const undef = try LinkerReport.init(a, "/usr/bin/ld: /tmp/x.o: in function `f':\nmain.c:(.text+0x1): undefined reference to `crc_of'\n");
    try std.testing.expectEqualStrings("undefined reference to `crc_of'", undef.find(&.{"undefined reference to `"}, "crc_of").?);
    try std.testing.expectEqual(null, undef.find(&.{"undefined reference to `"}, "crc"));
    try std.testing.expect(!undef.hasUnreported());
    const apple_lib = try LinkerReport.init(a, "ld: library 'kova_absent' not found\nclang: error: linker command failed with exit code 1 (use -v to see invocation)\n");
    try std.testing.expectEqualStrings("library 'kova_absent' not found", apple_lib.find(&.{"library '"}, "kova_absent").?);
    try std.testing.expectEqual(null, apple_lib.find(&.{"library '"}, "kova"));
    try std.testing.expect(!apple_lib.hasUnreported());
    const apple_undef = try LinkerReport.init(a,
        \\Undefined symbols for architecture arm64:
        \\  "_crc_inline", referenced from:
        \\      _kova_c_call_7_crc_inline in c.h.check.o
        \\  "_crc_of", referenced from:
        \\      kova.f in kova-code.o
        \\ld: symbol(s) not found for architecture arm64
        \\clang: error: linker command failed with exit code 1 (use -v to see invocation)
        \\
    );
    try std.testing.expectEqualStrings("Undefined symbols for architecture arm64: \"_crc_of\"", (try undefinedSymbol(a, apple_undef, "crc_of")).?);
    try std.testing.expectEqual(null, try undefinedSymbol(a, apple_undef, "crc"));
    try std.testing.expect(apple_undef.hasUnreported());
    _ = try undefinedSymbol(a, apple_undef, "crc_inline");
    try std.testing.expect(!apple_undef.hasUnreported());
    // A warning stays unexplained; a quoted name with no heading, or cut off, is no undefined symbol.
    const warned = try LinkerReport.init(a, "ld: warning: ignoring duplicate libraries: '-lc'\n" ++ apple_undefined ++ "arm64:\n  \"_crc_of\", referenced from:\n");
    try std.testing.expect((try undefinedSymbol(a, warned, "crc_of")) != null);
    try std.testing.expect(warned.hasUnreported());
    try std.testing.expectEqual(null, try undefinedSymbol(a, try LinkerReport.init(a, "  \"_crc_of\", referenced from:\n"), "crc_of"));
    try std.testing.expectEqual(null, try undefinedSymbol(a, try LinkerReport.init(a, apple_undefined ++ "arm64:\n  \"_crc_of"), "crc_of"));
}

/// Each name two packages' `c.h` define with a symbol (`Table.symbols`) as `c-link` on
/// `diags`, at the definition the package being built can change where one is its own;
/// whether there is one. Weak in each side file, the link would keep one of the two, and
/// both packages' C would call it, with no error.
pub fn symbolClashes(arena: Allocator, diags: *diag.List, module: C.Module, packages: package.PackageRows) !bool {
    var first: std.StringHashMapUnmanaged(C.CHeader) = .empty;
    var any = false;
    for (module.c_headers) |h| for (h.table.symbols) |name| {
        const gop = try first.getOrPut(arena, name);
        if (!gop.found_existing) {
            gop.value_ptr.* = h;
            continue;
        }
        const at, const other = if (h.dep != null and gop.value_ptr.dep == null) .{ gop.value_ptr.*, h } else .{ h, gop.value_ptr.* };
        const where = definedAt(at.table, name);
        const there = definedAt(other.table, name);
        try diags.items.append(arena, .{
            .name = "c-link",
            .file = try c_header.shownFile(arena, at.path, at.shown, where.file),
            .line = where.line,
            .col = where.col,
            .line_text = where.text,
            .message = try diags.print("`{s}` defines `{s}`, not `static`, and so does `{s}:{d}`: a program holds one `{s}`, so one package's C would call the other's", .{ at.shown, name, try c_header.shownFile(arena, other.path, other.shown, there.file), there.line, name }),
            .fix = if (packages.get(at.dep)) |dep|
                try diags.print("`{s}` and `{s}` are their authors' C: {s}, or ask its author to define `{s}` `static`", .{ at.shown, other.shown, try dep.anotherVersion(arena), name })
            else
                try diags.print("define `{s}` `static` in `{s}` (`static inline` for a function), or give it another name", .{ name, at.shown }),
        });
        any = true;
    };
    return any;
}

/// Where `t`'s header defines `name`, a function or a variable of `t.symbols`.
fn definedAt(t: *const c_header.Table, name: []const u8) c_header.Where {
    return if (t.functions.get(name)) |f| f.at else t.globals.get(name).?.at;
}

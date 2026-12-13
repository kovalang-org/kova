//! Type-name habits: other languages' type and module names, and the types near an unknown one
//! for fixes.

const Infos = @import("../tables.zig").Infos;
const allInfos = @import("../tables.zig").allInfos;
const infoAt = @import("../tables.zig").infoAt;
const std = @import("std");
const Allocator = std.mem.Allocator;
const C = @import("../../checked.zig");
const basics = @import("basics.zig");
const checksum = @import("checksum.zig");
const concurrency = @import("concurrency.zig");
const containers = @import("containers.zig");
const crypto = @import("crypto.zig");
const encodings = @import("encodings.zig");
const flags = @import("flags.zig");
const io = @import("io.zig");
const locks = @import("locks.zig");
const math = @import("math.zig");
const strings = @import("strings.zig");
const time = @import("time.zig");
const ast = @import("../../ast.zig");
const diag = @import("../../diag.zig");
const isOneOf = @import("../helpers.zig").isOneOf;
const Nearest = @import("../helpers.zig").Nearest;
const FileScope = @import("../tables.zig").FileScope;
const lastName = @import("../tables.zig").lastName;
const TypeInfo = @import("../types.zig").TypeInfo;
const slice_decl = @import("../types.zig").slice_decl;
const isBuiltinName = @import("../written_types.zig").isBuiltinName;
const seesType = @import("../written_types.zig").seesType;

/// How a `String` is made, for a fix.
pub const string_made = "a `String` is made by a literal, as `\"abc\"`, by interpolation, as `\"${n}\"`, or from bytes: `String.from(own list)` takes a `List<u8>` over, and `String.over(bytes)` reads a `[]u8` as one in place";

/// The spelling is looked up only after the resolver has ruled out a declaration.
pub const TypeSite = enum { bare, std_root, missing_module };

pub const TypeFix = struct {
    action: union(enum) { advice: []const u8, replace: []const u8 },
    why: ?[]const u8 = null,
    in_module: bool = false,
    needs_std: bool = false,

    pub fn advice(text: []const u8) TypeFix {
        return .{ .action = .{ .advice = text } };
    }

    pub fn replace(text: []const u8) TypeFix {
        return .{ .action = .{ .replace = text } };
    }

    pub fn words(fix: TypeFix, arena: Allocator, std_imported: bool) ![]const u8 {
        const add_import = fix.needs_std and !std_imported;
        const extra = ", and `import std` at the top of the file";
        return switch (fix.action) {
            .advice => |text| if (add_import) std.fmt.allocPrint(arena, "{s}" ++ extra, .{text}) else text,
            .replace => |text| std.fmt.allocPrint(arena, "write `{s}`{s}", .{ text, if (add_import) extra else "" }),
        };
    }
};

pub const TypeRow = struct {
    names: []const []const u8,
    bare: ?TypeFix = null,
    std_root: ?TypeFix = null,
    missing_module: ?TypeFix = null,
    match: enum {
        exact,
        std_casefold,
        // Stop and cancellation names match the final component even on a qualified path.
        last,
        // A full foreign path, with any written type arguments left out of the match.
        written,
    } = .exact,

    pub fn byLast(names: []const []const u8, text: []const u8) TypeRow {
        const fix = TypeFix.advice(text);
        return .{ .names = names, .match = .last, .bare = fix, .std_root = fix, .missing_module = fix };
    }
};

const type_rows = strings.type_rows ++ containers.type_rows ++ io.type_rows ++ time.type_rows ++ concurrency.type_rows ++ locks.type_rows ++ basics.type_rows;

pub fn findType(site: TypeSite, name: []const u8) ?TypeFix {
    const short = if (site == .std_root) name["std::".len..] else name;
    const last = lastName(name);
    const written = if (site == .missing_module) name[0 .. std.mem.indexOfScalar(u8, name, '<') orelse name.len] else name;
    for (type_rows) |row| {
        const fix = (switch (site) {
            .bare => row.bare,
            .std_root => row.std_root,
            .missing_module => row.missing_module,
        }) orelse continue;
        const spelling = switch (row.match) {
            .exact, .std_casefold => short,
            .last => last,
            .written => written,
        };
        for (row.names) |alias| {
            if (if (row.match == .std_casefold and site == .std_root) std.ascii.eqlIgnoreCase(spelling, alias) else std.mem.eql(u8, spelling, alias)) return fix;
        }
    }
    return null;
}

/// The advice-only version for an unknown `std` name used in an expression.
pub fn stdTypeFix(arena: Allocator, name: []const u8, types: Infos) !?[]const u8 {
    if (findType(.std_root, name)) |fix| return try fix.words(arena, true);
    return nearStdTypeFix(arena, name, types);
}

pub fn nearStdTypeFix(arena: Allocator, name: []const u8, types: Infos) !?[]const u8 {
    var near: Nearest = .{ .name = name["std::".len..] };
    nearStdTypes(&near, types);
    return near.fix(arena);
}

pub const ImportFix = union(enum) {
    // A handler owns the diagnostic and runs before module-name suggestions.
    handler: *const fn (*diag.List, *const diag.Source, []const ast.Import, ast.Import) error{OutOfMemory}!void,
    before_module_fix: []const u8,
    // Advice yields to a module with the same suffix; null is a spelling miss.
    advice: ?[]const u8,
};

pub const ImportRow = struct {
    names: []const []const u8,
    match: enum { exact, bare_or_std, last } = .exact,
    fix: ImportFix,
};

const import_rows = flags.import_rows ++ http_import_rows ++ encodings.import_rows ++ containers.import_rows ++ io.import_rows ++ checksum.import_rows ++ crypto.import_rows ++ math.import_rows ++ concurrency.import_rows;

const http_import_rows = [_]ImportRow{
    .{ .names = &.{"std::http::testing"}, .fix = .{ .before_module_fix = httptest_fix } },
    .{ .names = &.{"httptest"}, .match = .last, .fix = .{ .before_module_fix = httptest_fix } },
};
const httptest_fix = "write `import std::httptest`, whose `httptest::call(routes, app, request, io)` runs a server's routes in the test's task: `http::testing` and `std::testing` would both be `testing` at a call";

/// The first row for an import whose path didn't resolve. The caller still checks for a
/// module with the same suffix before using ordinary advice.
pub fn findImport(imp: ast.Import) ImportFix {
    const short = if (std.mem.startsWith(u8, imp.path, "std::")) imp.path["std::".len..] else imp.path;
    for (import_rows) |row| {
        const spelling = switch (row.match) {
            .exact => imp.path,
            .bare_or_std => short,
            .last => imp.last,
        };
        if (isOneOf(spelling, row.names)) return row.fix;
    }
    return .{ .advice = null };
}

/// Adds to `near` the types module `m` declares that `file` sees, by their names in it, as
/// `money::Price`. One without `pub` of another module is left out: naming it doesn't
/// compile there, and `std`'s own are no program's.
pub fn nearModuleTypes(arena: Allocator, near: *Nearest, types: *const @import("../tables.zig").Names, infos: Infos, file: *const FileScope, m: u32) !void {
    const names = if (m < file.modules.user) types.parent orelse types else types;
    var it = names.own.iterator();
    while (it.next()) |e| try nearModuleType(arena, near, infos, file, m, e.key_ptr.*, e.value_ptr.*);
    // `std`'s names from the closed library: a diagnostic may read every bucket.
    if (names.closed) |rows| for (0..rows.len) |b| for (rows.get(b).*) |e| try nearModuleType(arena, near, infos, file, m, e.key, e.value);
}

fn nearModuleType(arena: Allocator, near: *Nearest, infos: Infos, file: *const FileScope, m: u32, key: []const u8, t: u32) !void {
    const prefix = file.modules.prefixes[m];
    if (prefix.len > 0 and !(std.mem.startsWith(u8, key, prefix) and key.len > prefix.len + 2 and std.mem.eql(u8, key[prefix.len .. prefix.len + 2], "::") and std.mem.indexOf(u8, key[prefix.len + 2 ..], "::") == null)) return;
    if (prefix.len == 0 and std.mem.indexOf(u8, key, "::") != null) return;
    if (!seesType(file.src, infoAt(infos, t).*)) return;
    near.add(lastName(key), try std.fmt.allocPrint(arena, "{s}::{s}", .{ file.modules.last(m), lastName(key) }));
}

/// Adds to `near` the types a file names without a module of its own: the language's, as
/// `u32` and `List`, and those of `std`'s root, as `std::Duration`. `types` is the table's.
pub fn nearStdTypes(near: *Nearest, types: Infos) void {
    inline for (C.Type.integers ++ C.Type.floats ++ [_]C.Type{.bool}) |t| near.add(@tagName(t), @tagName(t));
    near.add("String", "String");
    for (allInfos(types), [_]usize{ 0, types.frozen.len }) |rows, offset| for (rows, offset..) |t, k| if (t.src.in_std and t.public and t.isDecl(@intCast(k)) and std.mem.eql(u8, t.src.module, "std") and !std.mem.eql(u8, t.name, slice_decl)) {
        const short = lastName(t.name);
        near.add(short, if (isBuiltinName(short)) short else t.name);
    };
}

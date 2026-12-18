//! Pass 1 and the body driver: imports, `Resolver`, `collect`, signatures, `main`'s and tests'
//! parameters, `checkBody`.

const Infos = @import("tables.zig").Infos;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const targets = @import("../target.zig");
const importC = @import("c_names.zig").importC;
const cWritten = @import("c_names.zig").written;
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const Unit = @import("../checker.zig").Unit;
const report = @import("../checker.zig").report;
const Attached = @import("generics.zig").Attached;
const attachTo = @import("generics.zig").attachTo;
const checkCycles = @import("generics.zig").checkCycles;
const mustAttach = @import("generics.zig").mustAttach;
const findImportHabit = @import("habits/types.zig").findImport;
const isCopyWord = @import("helpers.zig").isCopyWord;
const declared_ops = @import("declared_operators.zig");
const isPlainIn = @import("helpers.zig").isPlainIn;
const valueName = @import("helpers.zig").valueName;
const StdIface = @import("interfaces.zig").StdIface;
const numeric = @import("numeric.zig");
const Lanes = @import("vectors.zig").Lanes;
const missing_std_message = @import("helpers.zig").missing_std_message;
const takeOverFixes = @import("operators.zig").takeOverFixes;
const anyOf = @import("interfaces.zig").anyOf;
const checkCleanups = @import("interfaces.zig").checkCleanups;
const checkImplements = @import("interfaces.zig").checkImplements;
const lineConditions = @import("interfaces.zig").lineConditions;
const conformance = @import("interfaces.zig").conformance;
const constraintSigs = @import("interfaces.zig").constraintSigs;
const interfaceNamed = @import("interfaces.zig").interfaceNamed;
const interfaceSigs = @import("interfaces.zig").interfaceSigs;
const namesCopy = @import("interfaces.zig").namesCopy;
const nearStdIfaces = @import("interfaces.zig").nearStdIfaces;
const oldCleanup = @import("interfaces.zig").oldCleanup;
const sendSync = @import("interfaces.zig").sendSync;
const resolveExtends = @import("interfaces.zig").resolveExtends;
const resolveFields = @import("interfaces.zig").resolveFields;
const stdStream = @import("interfaces.zig").stdStream;
const typeParams = @import("interfaces.zig").typeParams;
const threadWhy = @import("interfaces.zig").threadWhy;
const threadFix = @import("interfaces.zig").threadFix;
const exports = @import("exports.zig").exports;
const optionalHandle = @import("exports.zig").optionalHandle;
const literalLength = @import("statements.zig").literalLength;
const Constant = @import("tables.zig").Constant;
const Consts = @import("tables.zig").Consts;
const FileScope = @import("tables.zig").FileScope;
const Iface = @import("tables.zig").Iface;
const Modules = @import("tables.zig").Modules;
const Scoped = @import("tables.zig").Scoped;
const Signature = @import("tables.zig").Signature;
const Table = @import("tables.zig").Table;
const UsedUp = @import("tables.zig").UsedUp;
const hasMark = @import("tables.zig").hasMark;
const keyOf = @import("tables.zig").keyOf;
const lastName = @import("tables.zig").lastName;
const ofDep = @import("tables.zig").ofDep;
const sameModule = @import("tables.zig").sameModule;
const Alias = @import("types.zig").Alias;
const Capability = @import("types.zig").Capability;
const TypeInfo = @import("types.zig").TypeInfo;
const Types = @import("types.zig").Types;
const stdOnlyOf = @import("types.zig").stdOnlyOf;
const std_only = @import("types.zig").std_only;
const slice_decl = @import("types.zig").slice_decl;
const typeIndex = @import("types.zig").typeIndex;
const typeNameIn = @import("types.zig").typeNameIn;
const Length = @import("written_types.zig").Length;
const NamedDecl = @import("written_types.zig").NamedDecl;
const TypeArgs = @import("written_types.zig").TypeArgs;
const TypeAt = @import("written_types.zig").TypeAt;
const declaredName = @import("written_types.zig").declaredName;
const isBuiltinName = @import("written_types.zig").isBuiltinName;
const isPointerName = @import("written_types.zig").isPointerName;
const moduleType = @import("written_types.zig").moduleType;
const otherModuleType = @import("written_types.zig").otherModuleType;
const privateType = @import("written_types.zig").privateType;
const resolveWritten = @import("written_types.zig").resolveWritten;
const scoped = @import("written_types.zig").scoped;
const seesType = @import("written_types.zig").seesType;
const sliceReturnOwner = @import("written_types.zig").sliceReturnOwner;
const ownName = @import("written_types.zig").ownName;
const spelledIn = @import("written_types.zig").spelledIn;
const twins = @import("twins.zig");
const writeNames = @import("written_types.zig").writeNames;
const selfType = @import("written_types.zig").selfType;
const self_result = @import("written_types.zig").self_result;
const selfWord = @import("written_types.zig").selfWord;
const testOnlyType = @import("written_types.zig").testOnlyType;
const topBang = @import("written_types.zig").topBang;
const unknownType = @import("written_types.zig").unknownType;
const withArgs = @import("written_types.zig").withArgs;

pub fn checkImports(arena: Allocator, units: []const Unit, library: ?C.Frozen(ImportMember), unit: Unit, modules: *const Modules, diags: *diag.List) !FileScope {
    const imports = try arena.alloc(?u32, modules.paths.len);
    @memset(imports, null);
    const binds = try arena.alloc(?[]const u8, modules.paths.len);
    @memset(binds, null);
    var bad: std.ArrayList(FileScope.RejectedImport) = .empty;
    var lone: std.ArrayList(ast.Import) = .empty;
    const own = modules.ofFile(unit.src);
    // An import with an error of its own, whose line the fix rewrites or removes: the
    // alias rules leave it out.
    const rejected = try arena.alloc(bool, unit.file.imports.len);
    var c_bound: ?*C.Header = null;
    var c_import: ?u32 = null;
    for (unit.file.imports, rejected) |imp, *r| {
        const before = bad.items.len;
        // Some rejected imports leave their uses to another binding or diagnostic.
        var removed = false;
        defer r.* = removed or bad.items.len > before;
        if (std.mem.eql(u8, imp.path, "c")) {
            if (!try importC(diags, unit, imp, c_bound != null)) {
                try bad.append(arena, .{ .name = "c" });
            } else if (c_bound == null) {
                c_bound = unit.c;
                c_import = imp.start;
            }
            continue;
        }
        const known = modules.find(imp.path);
        if (known == Modules.ptr and imp.alias != null and std.mem.eql(u8, imp.path, "std::ptr")) {
            // Keeping `ptr::` unaliased makes raw pointer operations searchable
            // (design/memory.md, Raw pointers).
            try report(diags, unit.src, imp.alias.?.start, "import-alias", "`std::ptr` takes no alias: `ptr::` marks each line that follows a raw pointer, and a reviewer searches for it", "write `import std::ptr`, and `ptr::` before each of its calls");
            try bad.append(arena, .{ .name = imp.binds() });
        } else if (known != null and !unit.src.in_std and stdOnlyOf(imp.path) != null) {
            const only = stdOnlyOf(imp.path).?;
            try report(diags, unit.src, imp.start, "not-built", try diags.print("`{s}` holds {s}, which only `std` imports so far", .{ only.path, only.holds }), try diags.print("remove this line: {s}", .{only.instead}));
            try bad.append(arena, .{ .name = imp.binds() });
        } else if (known != null and std.mem.eql(u8, imp.path, modules.path(known.?))) {
            const m = known.?;
            // `std`'s own files import `std`, to name its types as other modules do.
            if (own == m and !unit.src.in_std) {
                try report(diags, unit.src, imp.start, "self-import", try diags.print("this file is in `{s}`, whose names it sees bare, as `name`", .{imp.path}), "remove this line");
                try bad.append(arena, .{ .name = imp.binds() });
            } else if (imports[m] != null) {
                try report(diags, unit.src, imp.start, "duplicate-import", try diags.print("`{s}` is already imported in this file", .{imp.path}), "remove this line");
            } else if (try foreignModule(arena, unit.src, modules, m, imp.start, diags)) {
                try bad.append(arena, .{ .name = imp.binds() });
            } else {
                imports[m] = imp.start;
                binds[m] = imp.binds();
            }
        } else if (try siblingImport(diags, units, unit, modules, imp)) |shared| {
            removed = true;
            if (!shared) try bad.append(arena, .{ .name = imp.binds(), .handles_uses = true });
        } else if (try importMember(arena, units, library, unit, modules, imp, diags)) {
            try bad.append(arena, .{ .name = imp.binds() });
        } else if (!unit.src.in_std and try streamImport(diags, unit, imp)) {
            removed = true;
        } else {
            const habit: ?[]const u8 = switch (findImportHabit(imp)) {
                .handler => |run| {
                    try run(diags, unit.src, unit.file.imports, imp);
                    try bad.append(arena, .{ .name = imp.binds() });
                    continue;
                },
                .before_module_fix => |text| text,
                .advice => |text| if (try modules.importFix(arena, imp.path, if (imp.alias) |a| a.text else null)) |f|
                    f
                else if (stdOnlyByLast(imp.last)) |only|
                    try diags.print("remove this line: `{s}` holds {s}, which only `std` imports so far, and {s}", .{ only.path, only.holds, only.instead })
                else
                    text,
            };
            if (habit != null or !try unknownMember(arena, units, library, unit, modules, imp, diags)) {
                try report(diags, unit.src, imp.start, "unknown-module", try diags.print("there is no module `{s}`", .{imp.path}), habit orelse try modules.near(arena, imp.path));
            }
            try bad.append(arena, .{ .name = imp.binds() });
        }
    }
    for (unit.file.imports, 0..) |imp, k| {
        if (rejected[k]) continue;
        // An alias, only where two imports share a last name.
        const shared = for (unit.file.imports, 0..) |other, j| {
            if (j != k and !rejected[j] and std.mem.eql(u8, other.last, imp.last)) break other;
        } else null;
        if (imp.alias) |a| {
            if (shared == null) {
                try lone.append(arena, imp);
            } else for (unit.file.imports[0..k], rejected[0..k]) |other, r| {
                if (!r and std.mem.eql(u8, other.binds(), a.text)) {
                    try report(diags, unit.src, a.start, "import-alias", try diags.print("`{s}` already names `{s}` in this file", .{ a.text, other.path }), "choose another alias");
                    break;
                }
            }
        } else if (shared) |other| if (other.alias == null and !std.mem.eql(u8, other.path, imp.path)) {
            // Reported at the second of the two, with an alias for it.
            const first = for (unit.file.imports[0..k], rejected[0..k]) |x, r| {
                if (!r and x.alias == null and std.mem.eql(u8, x.last, imp.last)) break true;
            } else false;
            if (first) {
                const alias = try @import("tables.zig").importAlias(arena, imp.path);
                try report(diags, unit.src, imp.start, "import-alias", try diags.print("`{s}` and `{s}` share the last name `{s}`, which a call writes before `::`", .{ other.path, imp.path, imp.last }), try diags.print("give this one an alias: `import {s} as {s}`, and write `{s}::` for it", .{ imp.path, alias, alias }));
            }
        };
    }
    return .{
        .src = unit.src,
        .is_test_file = isTestFile(unit.src),
        .bad_imports = bad.items,
        .lone_aliases = lone.items,
        .modules = modules,
        .imports = imports,
        .binds = binds,
        .range_draws = unit.file.range_draws,
        .qualified = unit.file.qualified,
        .drain_ranges = unit.file.drain_ranges,
        .powers = unit.file.powers,
        .counters = unit.file.counters,
        .c = c_bound,
        .c_import = c_import,
        .last_import = if (unit.file.imports.len > 0) unit.file.imports[unit.file.imports.len - 1].start else null,
        .typed = unit.typed,
        .uses = try @import("tables.zig").FileScope.Uses.init(arena, unit.src, modules.paths.len),
    };
}

/// An import of another file in this module. Null if not a sibling, otherwise whether
/// the qualifier belongs to another import and its uses should still be checked.
fn siblingImport(diags: *diag.List, units: []const Unit, unit: Unit, modules: *const Modules, imp: ast.Import) !?bool {
    const src = unit.src;
    const split = imp.path.len - imp.last.len;
    if (split == 0) return null;
    const parent = imp.path[0 .. split - 2];
    if (!std.mem.eql(u8, parent, src.module)) {
        // The command's internal module path contains a slash and can't be written in
        // an import. A writer can mistake the command or package name for its prefix.
        if (!src.isProgram() or (!std.mem.eql(u8, parent, src.module["cmd/".len..]) and
            !std.mem.eql(u8, parent, if (modules.package_rows.get(src.package)) |p| p.name else ""))) return null;
    }
    const sibling = for (units) |u| {
        if (u.src == src or !sameModule(u.src, src)) continue;
        const name = std.fs.path.basename(u.src.name);
        if (std.mem.endsWith(u8, name, ".kova") and std.mem.eql(u8, name[0 .. name.len - ".kova".len], imp.last)) break u;
    } else return null;
    const base = std.fs.path.basename(sibling.src.name);
    const message = try diags.print("`{s}` is in this file's module, which needs no import", .{base});
    const bind = imp.binds();
    const shared = otherBinding(unit.file.imports, modules, imp);
    if (shared) {
        try report(diags, src, imp.start, "sibling-import", message, try diags.print("remove this import; keep `{s}::` for the other import and write names from `{s}` without a qualifier", .{ bind, base }));
        return true;
    }

    const arena = diags.arena;
    const text = src.text;
    const start: u32 = if (std.mem.lastIndexOfScalar(u8, text[0..imp.start], '\n')) |k| @intCast(k + 1) else 0;
    var end = afterImport(text, imp.start);
    if (unit.file.imports.len == 1) {
        // With no imports left, their separator is no longer needed.
        while (end < text.len and text[end] == '\n') end += 1;
    }
    const body = afterImport(text, unit.file.imports[unit.file.imports.len - 1].start);
    const bare_code = try arena.dupe(u8, text[body..]);
    var pieces: std.ArrayList(diag.Piece) = .empty;
    var members: std.StringArrayHashMapUnmanaged(void) = .empty;
    try pieces.append(arena, .{ .start = start, .end = end, .text = "" });
    var first: ?[]const u8 = null;
    const sure = sure: {
        for (unit.file.qualified) |q| {
            if (q.at < body or !std.mem.eql(u8, q.module, bind)) continue;
            const tail = std.mem.trimStart(u8, text[q.at + bind.len ..], " \t\r\n");
            if (!std.mem.startsWith(u8, tail, "::")) break :sure false;
            const member = std.mem.trimStart(u8, tail[2..], " \t\r\n");
            var n: usize = 0;
            while (n < member.len and (std.ascii.isAlphanumeric(member[n]) or member[n] == '_')) : (n += 1) {}
            if (n == 0 or std.mem.startsWith(u8, std.mem.trimStart(u8, member[n..], " \t\r\n"), "::")) break :sure false;
            const name = member[0..n];
            if (!members.contains(name)) {
                if (!siblingDeclares(sibling.file.decls, name)) break :sure false;
                try members.put(arena, name, {});
            }
            const to: u32 = @intCast(text.len - member.len);
            try pieces.append(arena, .{ .start = q.at, .end = to, .text = "" });
            @memset(bare_code[q.at - body .. to - body + n], ' ');
            first = first orelse name;
        }
        // A bare name may be a local binding, including a type parameter. Never put a
        // new bare use in a file that may give that name a different meaning.
        const writtenIn = @import("tables.zig").writtenIn;
        if (writtenIn(bare_code, bind)) break :sure false;
        for (members.keys()) |name| if (writtenIn(bare_code, name)) break :sure false;
        break :sure true;
    };
    if (!sure) {
        try report(diags, src, imp.start, "sibling-import", message, try diags.print("remove this import and drop `{s}::` only from names that refer to declarations in this module", .{bind}));
        return false;
    }
    const fix = if (first) |name|
        try diags.print("remove this import and write `{s}` instead of `{s}::{s}`, and likewise for its other names", .{ name, bind, name })
    else
        "remove this import";
    try diags.addEdit(src, imp.start, "sibling-import", message, fix, pieces.items);
    return false;
}

fn siblingDeclares(decls: []const ast.Decl, name: []const u8) bool {
    for (decls) |decl| {
        const decl_name = switch (decl) {
            inline .@"struct", .@"enum", .interface, .alias, .@"const" => |d| d.name.text,
            .func => |f| if (f.owner == null) f.name.text else continue,
            else => continue,
        };
        if (std.mem.eql(u8, decl_name, name)) return true;
    }
    return false;
}

fn otherBinding(imports: []const ast.Import, modules: *const Modules, imp: ast.Import) bool {
    for (imports) |other| {
        if (other.start == imp.start or !std.mem.eql(u8, other.binds(), imp.binds())) continue;
        // `import c` binds the header, not a module in the table.
        if (std.mem.eql(u8, other.path, "c")) return true;
        const m = modules.find(other.path) orelse continue;
        if (std.mem.eql(u8, modules.path(m), other.path)) return true;
    }
    return false;
}

fn afterImport(text: []const u8, at: u32) u32 {
    return @intCast(if (std.mem.indexOfScalarPos(u8, text, at, '\n')) |k| k + 1 else text.len);
}

/// A repair for `import module::member` needs names in source order, not
/// the library's parser trees or synthetic interface slots.
pub const ImportMember = struct { src: *const diag.Source, name: ast.Name, public: bool, kind: []const u8 };

pub fn importMembers(a: Allocator, units: []const Unit) ![]const ImportMember {
    var items: std.ArrayList(ImportMember) = .empty;
    for (units) |u| for (u.file.decls) |decl| {
        const named: ast.Name, const public: bool, const kind: []const u8 = switch (decl) {
            .func => |f| if (f.owner != null) continue else .{ f.name, f.public, "function" },
            .@"struct" => |st| .{ st.name, st.public, "type" },
            .@"enum" => |e| .{ e.name, e.public, "type" },
            .interface => |it| .{ it.name, it.public, "interface" },
            .alias => |alias| .{ alias.name, alias.public, "type" },
            .@"const" => |d| .{ d.name, d.public, "constant" },
            .@"test", .builtin => continue,
        };
        try items.append(a, .{ .src = u.src, .name = named, .public = public, .kind = kind });
    };
    return items.items;
}

fn repairMembers(a: Allocator, units: []const Unit, library: ?C.Frozen(ImportMember), modules: *const Modules, m: u32) ![]const ImportMember {
    if (m < modules.user) if (library) |items| return items.all();
    return importMembers(a, units);
}

/// Reports imports of `std::console` or `std::stdin`. Output uses `std::stdout` and
/// `std::stderr`; standard input is a file. The fix removes the import so each call
/// can get its own fix with the import it needs.
fn streamImport(diags: *diag.List, unit: Unit, imp: ast.Import) !bool {
    const console = std.mem.eql(u8, imp.path, "std::console");
    if (!console and !std.mem.eql(u8, imp.path, "std::stdin")) return false;
    const text = unit.src.text;
    const start: u32 = if (std.mem.lastIndexOfScalar(u8, text[0..imp.start], '\n')) |k| @intCast(k + 1) else 0;
    const end = afterImport(text, imp.start);
    const remove = try diags.arena.dupe(diag.Piece, &.{.{ .start = start, .end = end, .text = "" }});
    if (console) {
        try diags.addEdit(unit.src, imp.start, "unknown-module", "there is no module `std::console`: printing is named after its stream, `stdout::print(text, io)` of `std::stdout` and `stderr::print(text, io)` of `std::stderr`", "remove this line: the fix of each `console::` call writes the new call and imports its module", remove);
        return true;
    }
    try diags.addEdit(unit.src, imp.start, "unknown-module", "there is no module `std::stdin`: standard input is a file, made with `fs::FileReader.stdin(io)` of `std::fs`, and read as any file is", "remove this line", remove);
    return true;
}

/// Adds to the fix of each error in `file` at a built-in container named through `std`, as
/// `std::List` or `std::String(n)`, the removal of the import of `std`, when nothing else
/// in the file uses it: the fix leaves it unused.
pub fn unusedStdFix(diags: *diag.List, file: *const FileScope, tree: ast.File) !void {
    const imp = for (tree.imports) |i| {
        if (i.start == file.imports[Modules.root].?) break i;
    } else unreachable;
    const bind = imp.binds();
    for (diags.items.items) |*d| {
        if (!std.mem.eql(u8, d.file, file.src.name) or d.fix == null) continue;
        const named = for ([_][]const u8{ "builtin-path", "string-call", "not-built", "foreign-attach" }) |n| {
            if (std.mem.eql(u8, d.name, n)) break true;
        } else false;
        if (!named) continue;
        const at = d.line_text[d.col - 1 ..];
        if (!std.mem.startsWith(u8, at, bind) or !std.mem.startsWith(u8, at[bind.len..], "::")) continue;
        const line = if (imp.alias) |a| try diags.print("import {s} as {s}", .{ imp.path, a.text }) else try diags.print("import {s}", .{imp.path});
        d.fix = try diags.print("{s}, and remove `{s}`: nothing else in this file uses `{s}`", .{ d.fix.?, line, bind });
    }
}

/// Reports `imp` when it names what a module declares rather than the module, as Rust's
/// `use` and Python's `from … import` do: `import std::testing::expect`, `import std::HandleMap`,
/// or a built-in container, as `import std::List`. Returns whether it did.
fn importMember(arena: Allocator, units: []const Unit, library: ?C.Frozen(ImportMember), unit: Unit, modules: *const Modules, imp: ast.Import, diags: *diag.List) !bool {
    const name = imp.last;
    const whole = imp.path.len == name.len;
    const m = if (whole) Modules.root else modules.find(imp.path[0 .. imp.path.len - name.len - 2]) orelse return false;
    if (m == Modules.root and isBuiltinName(name)) {
        try report(diags, unit.src, imp.start, "import-member", try diags.print("`{s}` is a built-in container and needs no import", .{name}), try diags.print("remove this line: `{s}` is written bare in every file", .{name}));
        return true;
    }
    // `std::Slice` is written `[]T`, and has its own error where a type names it.
    if (whole or (m == Modules.root and std.mem.eql(u8, name, "Slice"))) return false;
    const own = modules.ofFile(unit.src) == m;
    const Member = struct { kind: []const u8, public: bool = true, src: ?*const diag.Source = null, at: u32 = 0 };
    // `std::Hash` and the like are the compiler's, not `std`'s source.
    const member: Member = if (m == Modules.root and StdIface.of(imp.path) != null) .{ .kind = "interface" } else found: for (try repairMembers(arena, units, library, modules, m)) |item| {
        if (modules.ofFile(item.src) != m) continue;
        // What `std` keeps to itself is no writer's business: the import names no module.
        if (std.mem.eql(u8, item.name.text, name) and (item.public or own or !item.src.in_std))
            break :found .{ .kind = item.kind, .public = item.public or own, .src = item.src, .at = item.name.start };
    } else return false;
    const kind = member.kind;
    const path = modules.path(m);
    const message = try diags.print("`{s}` is {s} {s} of `{s}`{s}; an import names a module", .{ name, diag.article(kind), kind, path, if (member.public) "" else ", with no `pub`" });
    if (own) {
        try report(diags, unit.src, imp.start, "import-member", message, try diags.print("remove this line: this file is in `{s}`, which names `{s}` bare", .{ path, name }));
        return true;
    }
    // The import the fix adds can be refused too: a dependency's module it doesn't make public.
    if (try foreignModule(arena, unit.src, modules, m, imp.start, diags)) return true;
    // The module may be imported already, under its last name or an alias.
    const bound = for (unit.file.imports) |other| {
        if (std.mem.eql(u8, other.path, path)) break other.binds();
    } else null;
    const q = bound orelse modules.last(m);
    const use = if (std.mem.eql(u8, kind, "function"))
        try diags.print("call `{s}::{s}(…)`", .{ q, name })
    else if (std.mem.eql(u8, kind, "constant"))
        try diags.print("read `{s}::{s}`", .{ q, name })
    else
        try diags.print("name it `{s}::{s}`", .{ q, name });
    const head = if (bound != null) "remove this line" else try diags.print("write `import {s}`", .{path});
    const fix = if (member.public)
        try diags.print("{s}, and {s}", .{ head, use })
    else if (ofDep(member.src.?))
        // A dependency's code is its author's: the fix is what it gives.
        try diags.print("{s}, and use what it marks `pub`", .{head})
    else
        try diags.print("{s}, {s}, and write `pub` before its declaration, at {s}:{d}", .{ head, use, member.src.?.name, member.src.?.lineCol(member.at).line });
    try report(diags, unit.src, imp.start, "import-member", message, fix);
    return true;
}

/// The module only `std` imports whose last name is `last`, as `os`'s `std::os`.
fn stdOnlyByLast(last: []const u8) ?@import("types.zig").StdOnly {
    for (std_only) |s| if (std.mem.eql(u8, lastName(s.path), last)) return s;
    return null;
}

/// Reports `imp` when it names, after a module other than a package's root, a name the
/// module doesn't declare, as `import std::testing::nothing`: the fix imports the module,
/// with the names it has. After a root, as `import std::asci`, the name may be meant for
/// a module. Returns whether it did.
fn unknownMember(arena: Allocator, units: []const Unit, library: ?C.Frozen(ImportMember), unit: Unit, modules: *const Modules, imp: ast.Import, diags: *diag.List) !bool {
    if (imp.path.len == imp.last.len) return false;
    const before = imp.path[0 .. imp.path.len - imp.last.len - 2];
    if (std.mem.indexOf(u8, before, "::") == null) return false;
    const m = modules.find(before) orelse return false;
    const path = modules.path(m);
    if (!std.mem.eql(u8, path, before) or modules.stdOnly(m) or !canImport(unit.src, modules, m)) return false;
    const own = modules.ofFile(unit.src) == m;
    const Named = struct { name: []const u8 };
    var names: std.ArrayList(Named) = .empty;
    for (try repairMembers(arena, units, library, modules, m)) |item| {
        if (modules.ofFile(item.src) != m or (isTestFile(item.src) and !isTestFile(unit.src))) continue;
        if (!item.public and !own) continue;
        try names.append(arena, .{ .name = item.name.text });
    }
    var list: std.ArrayList(u8) = .empty;
    try writeNames(arena, &list, names.items);
    const message = try diags.print("`{s}` has no `{s}`", .{ path, imp.last });
    const fix = if (own)
        try diags.print("remove this line: this file is in `{s}`, which names what it declares bare", .{path})
    else if (names.items.len == 0)
        try diags.print("write `import {s}`, which marks nothing `pub`", .{path})
    else
        try diags.print("write `import {s}`, and name what it has through `{s}::`: {s}", .{ path, modules.last(m), list.items });
    try report(diags, unit.src, imp.start, "unknown-module", message, fix);
    return true;
}

/// Whether file `src` may import module `m`: one of `std`, of its own package, or a public
/// one of a package it lists under `[deps]` (see `foreignModule`).
pub fn canImport(src: *const diag.Source, modules: *const Modules, m: u32) bool {
    const to = modules.packages[m] orelse return true;
    const from = modules.package_rows.get(src.package) orelse return true;
    const path = modules.path(m);
    if (std.mem.startsWith(u8, path, "cmd/")) return false;
    return if (to == from) !src.isProgram() or to.exports(path) else from.needs(to.name) and to.exports(path);
}

/// Reports the import at `at`, in file `src`, of module `m` of another package, when that
/// package isn't one `src`'s lists under `[deps]`, or doesn't make `m` public. Returns
/// whether it did.
pub fn foreignModule(arena: Allocator, src: *const diag.Source, modules: *const Modules, m: u32, at: u32, diags: *diag.List) !bool {
    const to = modules.packages[m] orelse return false;
    const from = modules.package_rows.get(src.package) orelse return false;
    const path = modules.path(m);
    if (to == from and !src.isProgram()) return false;
    if (to != from and !from.needs(to.name)) {
        const missing = "`{s}` doesn't list it under `[deps]`: a package imports `std`, its own modules, and those of the packages it lists";
        const message = if (to.local != null)
            try diags.print("this build uses local package `{s}`, but " ++ missing, .{ to.name, from.name })
        else
            try diags.print("`{s}` is a dependency of a dependency, and " ++ missing, .{ to.name, from.name });
        try report(diags, src, at, "not-a-dependency", message, try from.dependencyFix(to, arena));
        return true;
    }
    if (to.exports(path)) return false;
    var list: std.ArrayList(u8) = .empty;
    for (to.public, 0..) |p, k| try list.print(arena, "{s}`{s}`", .{ if (k == 0) "" else if (k + 1 == to.public.len) " and " else ", ", p });
    const fix = if (to.public.len == 1)
        try diags.print("import `{s}`, its only public module, and use what it marks `pub`", .{to.name})
    else
        try diags.print("import one of its public modules, {s}, and use what they mark `pub`", .{list.items});
    if (to == from) {
        try report(diags, src, at, "private-module", try diags.print("`{s}` is not public: a program in `cmd/` sees only the package's public modules", .{path}), fix);
        return true;
    }
    try report(diags, src, at, "private-module", try diags.print("`{s}` is not public: the `kova.toml` of `{s}` doesn't list `{s}` in `public`, so only `{s}`'s own modules import it", .{ path, to.name, path[to.name.len + 2 ..], to.name }), fix);
    return true;
}

/// Reports each circle of imports between the modules of the package, once, at an import
/// in it: the build is a graph of modules with no cycle.
pub fn checkImportCycles(arena: Allocator, units: []const Unit, files: []const FileScope, modules: *const Modules, diags: *diag.List) !void {
    const n = modules.paths.len;
    // Each module's imports of the package's modules, with where the first is written: in
    // a file other than a test file if there is one, so an edge in a test file is one only
    // test files make.
    const Edge = struct { to: u32, src: *const diag.Source, at: u32 };
    const edges = try arena.alloc(std.ArrayList(Edge), n);
    for (edges) |*e| e.* = .empty;
    for (units, files) |unit, file| {
        const from = modules.ofFile(unit.src) orelse continue;
        if (unit.src.in_std) continue;
        for (file.imports, 0..) |at, m| if (at) |offset| if (m >= modules.user) {
            const edge: Edge = .{ .to = @intCast(m), .src = unit.src, .at = offset };
            for (edges[from].items) |*e| {
                if (e.to != m) continue;
                if (isTestFile(e.src) and !isTestFile(unit.src)) e.* = edge;
                break;
            } else try edges[from].append(arena, edge);
        };
    }
    // A depth-first walk: a module met again while it is on the path closes a circle.
    const Visit = enum { new, open, done };
    const state = try arena.alloc(Visit, n);
    @memset(state, .new);
    var path: std.ArrayList(Edge) = .empty;
    const Walk = struct {
        pub fn visit(a: Allocator, d: *diag.List, ms: *const Modules, es: []const std.ArrayList(Edge), st: []Visit, p: *std.ArrayList(Edge), m: u32) !void {
            st[m] = .open;
            for (es[m].items) |e| switch (st[e.to]) {
                .done => {},
                .new => {
                    try p.append(a, e);
                    try visit(a, d, ms, es, st, p, e.to);
                    _ = p.pop();
                },
                .open => {
                    // The circle is the path from `e.to`, then `e` back to it.
                    var start = p.items.len;
                    while (start > 0 and p.items[start - 1].to != e.to) start -= 1;
                    var names: std.ArrayList(u8) = .empty;
                    try names.print(a, "`{s}`", .{ms.path(e.to)});
                    for (p.items[start..]) |x| try names.print(a, " imports `{s}`, which", .{ms.path(x.to)});
                    try names.print(a, " imports `{s}`", .{ms.path(e.to)});
                    // A dependency's imports are its author's: the circle is reported at the
                    // import of the package being built that leads into a dependency, if it
                    // has one, and names the dependency's import that leads back. Each edge's
                    // `to` is the module of the next one's `src`, and `e`'s of the first's.
                    const circle = try std.mem.concat(a, Edge, &.{ p.items[start..], &.{e} });
                    var own: ?Edge = null;
                    var theirs: ?Edge = null;
                    for (circle, 0..) |x, i| {
                        const next = circle[(i + 1) % circle.len];
                        if (ofDep(x.src) == ofDep(next.src)) continue;
                        if (ofDep(x.src)) theirs = x else own = x;
                    }
                    // An import only test files make is reported there: a test file's
                    // imports are its module's, and the test moves into the module it
                    // imports, in the directory of the next edge's file.
                    const in_test: ?usize = if (own != null or ofDep(e.src)) null else for (circle, 0..) |x, i| {
                        if (isTestFile(x.src)) break i;
                    } else null;
                    if (in_test) |i| {
                        const x = circle[i];
                        const from = ms.path(circle[(i + circle.len - 1) % circle.len].to);
                        const into = ms.path(x.to);
                        const dir = std.fs.path.dirname(circle[(i + 1) % circle.len].src.name) orelse ".";
                        const message = try d.print("modules can't import each other in a circle, and {s}: `{s}` imports `{s}` only in test files, and a test file's imports are its module's", .{ names.items, from, into });
                        const fix = try d.print("move the tests here that use `{s}` into a test file of `{s}`, in `{s}/`, and drop this import", .{ into, into, dir });
                        try report(d, x.src, x.at, "import-cycle", message, fix);
                    } else {
                        // A circle that leaves the package comes back: both are set, or neither.
                        const fix = if (own) |o| fix: {
                            const t = theirs.?;
                            const pkg = ms.package_rows.get(t.src.package).?;
                            break :fix try d.print("`{s}` {s} imports `{s}`, and a dependency's imports are its author's: move the code here that uses `{s}` into a module of this package that no module of the circle imports, or {s}", .{ pkg.name, pkg.version, ms.path(t.to), ms.path(o.to), try pkg.anotherVersion(d.arena) });
                        } else if (ofDep(e.src))
                            try d.print("a dependency's imports are its author's: {s}", .{try ms.package_rows.get(e.src.package).?.anotherVersion(d.arena)})
                        else
                            "move what they share into one of them, or into a module of its own that each imports";
                        const at = own orelse e;
                        try report(d, at.src, at.at, "import-cycle", try d.print("modules can't import each other in a circle, and {s}", .{names.items}), fix);
                    }
                },
            };
            st[m] = .done;
        }
    };
    for (modules.user..n) |m| if (state[m] == .new) try Walk.visit(arena, diags, modules, edges, state, &path, @intCast(m));
}

const Runs = @import("tables.zig").Runs;

pub const Collected = struct {
    table: Table,

    /// The files whose declarations name a `std::` type without `import std`, which has
    /// been reported in each.
    missing_std: []const *const diag.Source,

    pub fn deinit(c: *Collected) void {
        c.table.list.list.deinit(c.table.list.listAllocator());
    }
};

/// Resolves the names of types for pass 1, and records which structs and enums are
/// referred to.
pub const Resolver = struct {
    diags: *diag.List,
    types: *Types,
    nominal: Runs,
    /// The type parameters a name may stand for: of the declaration being read.
    scope: []const Scoped = &.{},
    type_by_name: *const @import("tables.zig").Names,
    used: []bool,
    files: []const FileScope,
    library_files: []const FileScope = &.{},
    /// The files a `std::` type is named in without `import std`, which is reported once
    /// in each.
    missing_std: std.ArrayList(*const diag.Source) = .empty,
    /// Rejected result fields whose advice needs the completed layout graph.
    result_fields: std.ArrayList(@import("interfaces.zig").ResultField) = .empty,
    /// The interface whose function's signature is being read, where `Self` names the
    /// value's type only.
    in_interface: ?[]const u8 = null,
    /// The function of `in_interface` being read is one it requires of the type itself,
    /// `fn Self.new() Self`, whose result alone names `Self`.
    on_self: bool = false,
    /// The module's constants, which an array's length may name.
    consts: ?*Consts = null,
    /// The plain function whose signature is being read, which a type parameter it names
    /// and doesn't declare is reported against, once (see `undeclaredParam`).
    plain_fn: ?PlainFn = null,
    /// The declaration with `pub` whose types are being read, which can't name a type
    /// without `pub` (see `exposes`).
    exposer: ?Exposer = null,

    pub const PlainFn = struct {
        name: ast.Name,
        type_params: []const ast.TypeParam,
        reported: bool = false,
    };

    /// A declaration with `pub`, as an error names it: `make`, `Wallet.coin`, `Event`; and
    /// the part of it whose types are read: "its signature", "its type".
    pub const Exposer = struct {
        name: []const u8,
        part: []const u8,
        /// The types without `pub` reported in it, each once.
        reported: std.ArrayList(u32) = .empty,
        /// Written `pub`: it can't name a type without `pub` (`private-in-pub`), nor, in a
        /// module other packages import, a `c::` type (`c-in-pub`).
        public: bool = true,
        /// Of an `export fn` of a public module, the file name of the library's header,
        /// which shows it, `pub` or not: it can't name a `c::` type (`c-in-export`).
        header: ?[]const u8 = null,
    };

    /// Reports `name`, written in `src` for the declared type `i`, where `exposer` is being
    /// read and `i` has no `pub`: another module would see the declaration, and not the
    /// type it names (design/modules.md, Names, calls and modules).
    pub fn exposes(r: *Resolver, src: *const diag.Source, name: ast.Name, i: u32) !void {
        const e = if (r.exposer) |*e| e else return;
        if (!e.public) return;
        const s = r.types.typeAt(i).*;
        // One of another module without `pub` has its own error, `private`.
        if (s.public or !sameModule(src, s.src) or std.mem.indexOfScalar(u32, e.reported.items, i) != null) return;
        try e.reported.append(r.diags.arena, i);
        const d = r.diags;
        const end: u32 = @intCast(s.name_start + lastName(name.text).len);
        const declared = try d.print("pub {s}", .{s.src.text[s.decl_start..end]});
        const message = try d.print("`{s}` has `pub`, and {s} names `{s}`, which has none: another module could use `{s}` but not name `{s}`", .{ e.name, e.part, name.text, e.name, name.text });
        const fix = try d.print("write `{s}`, at {s}:{d}", .{ declared, s.src.name, s.line });
        const edit = try d.arena.dupe(diag.Piece, &.{.{ .start = s.decl_start, .end = end, .text = declared, .file = if (s.src == src) null else s.src.name }});
        try d.addEdit(src, name.start, "private-in-pub", message, fix, edit);
    }

    /// Aliases are resolved in their own file, without a caller's type parameters or
    /// visibility context. A nominal declaration stops expansion; its fields are separate.
    pub fn resolveAlias(r: *Resolver, i: u32, reader: *const diag.Source, at: ast.Name) error{OutOfMemory}!Type {
        const info = r.types.typeAt(i).*;
        const a = info.alias.?;
        switch (a.state) {
            .resolved => return a.target,
            .resolving => {
                try report(r.diags, reader, at.start, "type-alias-cycle", try r.diags.print("expanding the type alias `{s}` reaches it again", .{ownName(info)}), "give one alias a target that does not refer back to it; for recursive data, declare a struct or enum with an `indirect` field");
                return .err;
            },
            .unresolved => {},
        }
        a.state = .resolving;
        defer a.state = .resolved;
        const outer = r.exposer;
        const scope = r.scope;
        const plain = r.plain_fn;
        const iface = r.in_interface;
        defer {
            r.exposer = outer;
            r.scope = scope;
            r.plain_fn = plain;
            r.in_interface = iface;
        }
        r.exposer = if (info.public) .{ .name = ownName(info), .part = "its target" } else null;
        r.scope = &.{};
        r.plain_fn = null;
        r.in_interface = null;
        a.target = try r.resolve(info.src, info.in_test_file, a.written, i, .local);
        return a.target;
    }

    /// Before fields and generic parameters are ready, an `extends`, `implements` or
    /// constraint can only need a chain of bare interface names. Don't instantiate a
    /// generic target early just to find that it isn't an interface.
    pub fn aliasesInterface(r: *const Resolver, i: u32) bool {
        var k = i;
        for (0..r.nominal.count()) |_| {
            const info = r.types.typeAt(k).*;
            const a = info.alias orelse return info.iface != null;
            if (std.mem.indexOfNone(u8, a.written.text, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_:") != null) return false;
            k = typeIndex(r.type_by_name, r.fileOf(info.src), a.written.text) orelse return false;
        }
        return false;
    }

    /// The file `src` is, with its imports.
    pub fn fileOf(r: *const Resolver, src: *const diag.Source) *const FileScope {
        for (r.files) |*f| if (f.src == src) return f;
        for (r.library_files) |*f| if (f.src == src) return f;
        unreachable;
    }

    /// Resolves the type of constant `k`. Another constant's value may be needed
    /// for it, as the length of an array.
    fn constType(r: *Resolver, k: u32) !void {
        const consts = r.consts.?;
        if (consts.at(k).type_state != .unresolved) return;
        consts.at(k).type_state = .resolving;
        defer consts.at(k).type_state = .resolved;
        const ct = consts.at(k).*;
        const written = ct.decl.type_name orelse return;
        // Another constant's type may be read for an array's length, in the middle of a
        // declaration's.
        const outer = r.exposer;
        defer r.exposer = outer;
        r.exposer = if (ct.public) .{ .name = ct.decl.name.text, .part = "its type" } else null;
        const t = try r.resolveOver(ct.src, ct.in_test_file, written, null, .local, literalLength(ct.decl.value));
        consts.at(k).type = if (!aggregateConstType(r.types, t) and
            try notConstType(r.diags, r.types, ct.src, written.start, ct.decl, t)) .err else t;
    }

    /// The value and the type of the constant `name` names in `src`, for the length of an
    /// array; null when it names none. Its value is worked out here when it isn't yet, by a
    /// body of no function that sees the types and the constants (see `checkConstant`).
    fn constLength(r: *Resolver, src: *const diag.Source, name: ast.Name) !?Length {
        const consts = r.consts orelse return null;
        const k = consts.by_name.get(try keyOf(r.diags.arena, src.prefix(), name.text)) orelse return null;
        if (consts.at(k).type_state == .resolving) {
            try report(r.diags, src, name.start, "constant-cycle", try r.diags.print("`{s}` is the length of an array in its own type", .{name.text}), "write the length itself, as `[4]`");
            return .{ .value = null, .type = .err };
        }
        try r.constType(k);
        const file = r.fileOf(src);
        var table: Table = .{ .by_name = .empty, .list = r.types, .nominal = r.nominal, .type_by_name = r.type_by_name.*, .rejected = &.{}, .consts = consts, .resolving = r, .type_used = r.used };
        const arena = r.diags.arena;
        const err_expr = try arena.create(C.Expr);
        err_expr.* = .{ .type = .err, .kind = .{ .bool = false } };
        var warnings: diag.List = .{ .arena = arena };
        var c: Checker = .{ .arena = arena, .diags = r.diags, .warnings = &warnings, .src = src, .file = file, .table = &table, .sig = null, .err_expr = err_expr };
        consts.markUsed(k);
        // Reject aggregate lengths by type alone. Their values may need fields
        // and defaults that have not been checked yet.
        const t = consts.at(k).type;
        if (aggregateConstType(r.types, t)) return .{ .value = null, .type = t };
        return try c.lengthOf(name, k);
    }

    /// Gives each type parameter of `scope`, declared as `params` in `src`, the interfaces
    /// written after it, as `std::Error` and `Writer` in `E: std::Error & Writer`. A
    /// parameter constrained by `std::Error` is an error type, the right side of `T!E`;
    /// one constrained by `std::Equality`, `std::Order` or `std::Hash` has what it grants.
    /// `std::Copy` is no constraint: a type parameter always moves (see `namesCopy`).
    pub fn constrain(r: *Resolver, src: *const diag.Source, params: []const ast.TypeParam, scope: []const Scoped) !void {
        const file = for (r.files) |*f| {
            if (f.src == src) break f;
        } else unreachable;
        for (params, scope) |p, x| {
            if (p.constraints.len == 0) continue;
            const i = x.type.namedIndex().?;
            var list: std.ArrayList(u32) = .empty;
            for (p.constraints) |c| {
                // No type argument is a capability, so none would meet the constraint.
                if (!src.in_std) if (Capability.named(c.text)) |cap| {
                    try report(r.diags, src, c.start, "capability-place", try r.diags.print("a capability can't constrain `{s}`: `{s}` is a capability, which only a parameter or a local holds, so no type argument is one", .{ p.name.text, c.text }), try r.diags.print("take `{s}` itself, as the last parameter, in place of a value of `{s}`", .{ cap.param(), p.name.text }));
                    r.types.typeAt(i).constraint_error = true;
                    continue;
                };
                if (namesCopy(r, file, c.text)) {
                    try report(r.diags, src, c.start, "plain-constraint", try r.diags.print("no constraint names plain data, so `{s}` is no interface: `{s}` always moves, whatever type it is given", .{ c.text, p.name.text }), try r.diags.print("remove `{s}` from `{s}`'s constraints; if the body needs a second value, use `std::Clone` and write `x.clone()`, which copies plain data without allocating", .{ c.text, p.name.text }));
                    continue;
                }
                if (try sendSync(r, file, c, "a type parameter's constraint") or try oldCleanup(r, file, c, "a type parameter's constraint")) {
                    r.types.typeAt(i).constraint_error = true;
                    continue;
                }
                // `std::simd`'s, which a program's function can't be generic over.
                if (Lanes.of(c.text)) |l| {
                    // Read as it in a program too, so the body's uses of it give no more errors.
                    r.types.typeAt(i).lanes = l;
                    if (!src.in_std) {
                        try report(r.diags, src, c.start, "std-constraint", try r.diags.print("`{s}` is `std`'s own, for the functions of `std::simd`: a function of a program takes one vector type, as no function is generic over the lane count", .{c.text}), try r.diags.print("remove the type parameter `{s}`, and write one vector type, as `f32x8`, where it is named; `simd::`'s functions take any vector already", .{p.name.text}));
                        r.types.typeAt(i).constraint_error = true;
                    }
                    continue;
                }
                if (numeric.Numeric.of(c.text)) |n| {
                    if (!file.imported(Modules.root)) try file.missingImport(r.diags, src, c.start, missing_std_message, Modules.root);
                    numericOn(r.types.typeAt(i), n);
                    continue;
                }
                // Another language's name for one, where the module declares no type of it.
                if (numeric.Numeric.habit(c.text)) |n| if (typeIndex(r.type_by_name, file, c.text) == null) {
                    const message = if (std.mem.endsWith(u8, c.text, "Unsigned"))
                        try r.diags.print("there is no interface `{s}`: it would grant nothing `std::Integer` doesn't, and the numeric constraints are `std::Number`, `std::Integer`, `std::Float` and `std::Signed`", .{c.text})
                    else
                        try r.diags.print("there is no interface `{s}`: the numeric constraints are `std::Number`, `std::Integer`, `std::Float` and `std::Signed`", .{c.text});
                    if (file.imported(Modules.root)) {
                        const edit = try r.diags.arena.dupe(diag.Piece, &.{.{ .start = c.start, .end = @intCast(c.start + c.text.len), .text = n.name() }});
                        try r.diags.addEdit(src, c.start, "unknown-interface", message, try r.diags.print("write `{s}`", .{n.name()}), edit);
                    } else try report(r.diags, src, c.start, "unknown-interface", message, try r.diags.print("write `{s}`, with `import std` at the top of the file", .{n.name()}));
                    // Read as it, so the body's uses of it give no more errors.
                    numericOn(r.types.typeAt(i), n);
                    continue;
                };
                if (std.mem.startsWith(u8, c.text, "std::") and !std.mem.eql(u8, c.text, "std::Error") and !std.mem.eql(u8, c.text, "std::Cleanup") and StdIface.of(c.text) == null and StdIface.habit(c.text) == null and !stdStream(r, file, c.text)) {
                    const remove = try r.diags.print("remove `{s}`, and write the operations it would grant for one type, in a function that isn't generic", .{c.text});
                    const fix = if (try nearStdIfaces(r.diags.arena, r.types.typeSlice(), c.text)) |near| try r.diags.print("{s} otherwise {s}", .{ near, remove }) else remove;
                    try report(r.diags, src, c.start, "not-built", try r.diags.print("`{s}` is not built yet, so it can't constrain `{s}`", .{ c.text, p.name.text }), fix);
                    r.types.typeAt(i).constraint_error = true;
                    continue;
                }
                // `std::Format`, or another language's name for it with no interface of
                // that name in the module, as Rust's `Display`.
                const format_named = StdIface.of(c.text) == .format or
                    (StdIface.habit(c.text) == .format and typeIndex(r.type_by_name, file, c.text) == null);
                if (format_named) {
                    try report(r.diags, src, c.start, "format-constraint", try r.diags.print("every type implements `std::Format`, so `{s}` has it already: `${{x}}` and `x.format(mut out)` work on a value of any type", .{p.name.text}), try r.diags.print("remove `{s}` from `{s}`'s constraints", .{ c.text, p.name.text }));
                    continue;
                }
                switch (try interfaceNamed(r, file, c, "a type parameter's constraint")) {
                    .iface => |k| {
                        if (typeIndex(r.type_by_name, file, c.text) == k) try r.exposes(src, .{ .text = c.text, .start = c.start }, k);
                        if (std.mem.indexOfScalar(u32, list.items, k) == null) try list.append(r.diags.arena, k);
                        // An interface that extends `std::AnyThread` grants it.
                        if (r.types.typeAt(k).std_ifaces.contains(.any_thread)) r.types.typeAt(i).std_ifaces.insert(.any_thread);
                    },
                    .std_error => r.types.typeAt(i).is_error = true,
                    .std => |s| r.types.typeAt(i).std_ifaces.insert(s),
                    .none => r.types.typeAt(i).constraint_error = true,
                }
            }
            r.types.typeAt(i).constraints = list.items;
            try numericMet(r, src, p, i);
        }
    }

    /// Constrains type parameter `info` by `n`, and what it extends: `std::Order` and
    /// `std::Equality`, which each extends through `std::Number`, and `std::Hash` of
    /// `std::Integer`.
    fn numericOn(info: *TypeInfo, n: numeric.Numeric) void {
        info.numeric.insert(n);
        info.std_ifaces.insert(.eq);
        info.std_ifaces.insert(.ord);
        if (n == .integer) info.std_ifaces.insert(.hash);
    }

    /// Reports the constraints of type parameter `i`, declared as `p` in `src`, that no type
    /// meets together: two numeric constraints no number meets both of, as `std::Integer &
    /// std::Float`, or one beside an interface or `std::Error`, which no number implements.
    fn numericMet(r: *Resolver, src: *const diag.Source, p: ast.TypeParam, i: u32) !void {
        const info = r.types.typeAt(i);
        if (info.numeric.count() == 0 or info.constraint_error) return;
        const first = for (p.constraints) |c| {
            if (numeric.Numeric.of(c.text) != null or numeric.Numeric.habit(c.text) != null) break c;
        } else unreachable;
        const any = for (Type.integers ++ Type.floats) |t| {
            if (numeric.admits(info.numeric, t)) break true;
        } else false;
        const other: ?[]const u8 = if (info.is_error) "std::Error" else if (info.constraints.len > 0) spelledIn(src, r.types.typeAt(info.constraints[0]).src, r.types.typeAt(info.constraints[0]).name) else null;
        // `std::Hash` written beside constraints that admit floats only.
        const hash = for (p.constraints) |c| {
            if (StdIface.of(c.text) == .hash) break c;
        } else null;
        const integers = for (Type.integers) |t| {
            if (numeric.admits(info.numeric, t)) break true;
        } else false;
        if (any and other == null and (hash == null or integers)) return;
        info.constraint_error = true;
        if (any and other == null) {
            try report(r.diags, src, hash.?.start, "unmet-constraint", "no type meets both `std::Float` and `std::Hash`: a float has no `std::Hash`, as it isn't equal to itself when it is NaN", try r.diags.print("remove `std::Hash`; for a map's key, constrain `{s}` by `std::Integer` in place of `std::Float`, which extends it", .{p.name.text}));
        } else if (other) |o| {
            try report(r.diags, src, first.start, "unmet-constraint", try r.diags.print("no type meets both `{s}` and `{s}`: only the built-in numbers meet `{s}`, and a number implements no interface", .{ first.text, o, first.text }), try r.diags.print("remove `{s}` or `{s}` from `{s}`'s constraints", .{ o, first.text, p.name.text }));
        } else {
            try report(r.diags, src, first.start, "unmet-constraint", try r.diags.print("no number meets all of `{s}`'s constraints: an integer is no float", .{p.name.text}), try r.diags.print("keep `std::Integer` or `std::Float`, and remove the other from `{s}`'s constraints", .{p.name.text}));
        }
    }

    /// The type `written` names, written in `src` at `at`. `from` is the struct whose
    /// declaration it is in, which doesn't count as a use of that struct.
    pub fn resolve(t: *Resolver, src: *const diag.Source, in_test_file: bool, written: ast.Name, from: ?u32, at: TypeAt) !Type {
        return t.resolveOver(src, in_test_file, written, from, at, null);
    }

    /// `resolve`, for a type given for a literal of `hole` items, which `[_]` stands for.
    fn resolveOver(t: *Resolver, src: *const diag.Source, in_test_file: bool, written: ast.Name, from: ?u32, at: TypeAt, hole: ?u64) error{OutOfMemory}!Type {
        const Names = struct {
            r: *Resolver,
            src: *const diag.Source,
            in_test_file: bool,
            from: ?u32,

            pub fn named(n: @This(), name: ast.Name, args: ?TypeArgs, decl: *?NamedDecl) !Type {
                const before = n.r.diags.items.items.len;
                const result = try n.lookup(name, args, decl);
                if (n.from) |i| {
                    const owner = n.r.types.typeAt(i).*;
                    if (owner.alias != null) {
                        // Only prefix diagnostics about this name, not those from
                        // expanding a different alias it refers to.
                        const location = n.src.lineCol(name.start);
                        for (n.r.diags.items.items[before..]) |*d| {
                            if (d.line != location.line or d.col != location.col or !std.mem.eql(u8, d.file, n.src.name)) continue;
                            if (std.mem.eql(u8, d.name, "type-alias-cycle") or std.mem.eql(u8, d.name, "private-in-pub")) continue;
                            d.message = try n.r.diags.print("the target of type alias `{s}`: {s}", .{ ownName(owner), d.message });
                        }
                    }
                }
                return result;
            }

            fn lookup(n: @This(), name: ast.Name, args: ?TypeArgs, decl: *?NamedDecl) !Type {
                if (try scoped(n.r.diags, n.src, n.r.scope, name, args)) |found| return found;
                if (Type.fromName(name.text)) |b| return b;
                if (std.mem.eql(u8, name.text, "Self")) {
                    try selfType(n.r.diags, n.src, name, n.r.in_interface, n.r.on_self);
                    return .err;
                }
                const file = for (n.r.files) |*f| {
                    if (f.src == n.src) break f;
                } else unreachable;
                if (std.mem.startsWith(u8, name.text, "c::")) {
                    if (n.from) |i| if (n.r.types.typeAt(i).alias != null) {
                        try report(n.r.diags, n.src, name.start, "c-in-type-alias", try n.r.diags.print("`{s}` is a C name, which must stay visible in public and generic types", .{name.text}), "write the `c::` type directly where it is used, or wrap it in a Kova struct");
                        return .err;
                    };
                    return cWritten(n.r.diags, n.src, file, n.r.types, name, if (n.r.exposer) |x| .{ .name = x.name, .part = x.part, .public = x.public, .header = x.header } else null);
                }
                // `std`'s import is reported once in the file; another module's still is.
                const named_std = std.mem.startsWith(u8, name.text, "std::");
                const reported = named_std and std.mem.indexOfScalar(*const diag.Source, n.r.missing_std.items, n.src) != null;
                const found = try moduleType(n.r.diags, file, name, if (reported) .import_reported else .all, n.r.type_by_name, n.r.types.typeSlice());
                if (!file.imported(Modules.root) and !reported and named_std) try n.r.missing_std.append(n.r.diags.arena, n.src);
                if (found) |ty| return ty;
                if (typeIndex(n.r.type_by_name, file, name.text)) |i| {
                    if (i != n.from) n.r.used[i] = true;
                    const s = n.r.types.typeAt(i).*;
                    if (s.in_test_file and !n.in_test_file) try testOnlyType(n.r.diags, n.src, name, s);
                    if (!seesType(n.src, s)) {
                        try privateType(n.r.diags, n.r.types.typeSlice(), n.src, name, s);
                        return .err;
                    }
                    try n.r.exposes(n.src, name, i);
                    const alias = s.alias != null and args == null;
                    decl.* = .{ .index = i, .alias = alias };
                    if (alias) return n.r.resolveAlias(i, n.src, name);
                    return withArgs(n.r.diags, n.src, n.r.types, name, i, args, null);
                }
                // A name shaped as a type parameter, `E`, and no module's type: one the
                // function names and doesn't declare.
                if (n.r.plain_fn) |*g| if (args == null and isParamShaped(name.text) and otherModuleType(file, n.r.type_by_name, n.r.types.typeSlice(), name.text) == null) {
                    if (!g.reported) try undeclaredParam(n.r.diags, n.src, g.*, name);
                    g.reported = true;
                    return .err;
                };
                try unknownType(n.r.diags, file, name, if (args) |a| a.texts.len else 0, n.r.nominal, n.r.type_by_name, n.r.types.typeSlice());
                return .err;
            }

            pub fn length(n: @This(), name: ast.Name) !?Length {
                return n.r.constLength(n.src, name);
            }
        };
        return resolveWritten(t.diags, src, t.types, written, at, Names{ .r = t, .src = src, .in_test_file = in_test_file, .from = from }, .{ .hole = hole });
    }
};

/// Whether `name` is shaped as a type parameter, as `T`, `E` or `N1`: a capital letter, then
/// digits or none.
fn isParamShaped(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isUpper(name[0])) return false;
    for (name[1..]) |ch| if (!std.ascii.isDigit(ch)) return false;
    return true;
}

/// Reports `name`, a type parameter's name that the signature of plain function `g` names
/// and doesn't declare, as `E` in `fn sift_up(heap: mut List<Timer<E>>)`, which a generic
/// type's own declaration doesn't lend the function: the edit adds it to the function's
/// type parameters (design/generics.md, Interfaces and generics).
fn undeclaredParam(diags: *diag.List, src: *const diag.Source, g: Resolver.PlainFn, name: ast.Name) !void {
    const text = src.text;
    const start = g.name.start;
    // The end of the type parameters' `>`, past any `<>` a constraint holds, else of the name.
    var end: u32 = start + @as(u32, @intCast(g.name.text.len));
    if (g.type_params.len > 0) {
        const last = g.type_params[g.type_params.len - 1].name;
        var k: usize = last.start + last.text.len;
        var depth: usize = 0;
        while (k < text.len) : (k += 1) switch (text[k]) {
            '<' => depth += 1,
            '>' => if (depth == 0) break else {
                depth -= 1;
            },
            else => {},
        };
        if (k == text.len) return report(diags, src, name.start, "unknown-type", try diags.print("there is no type `{s}`", .{name.text}), null);
        end = @intCast(k + 1);
    }
    const written = if (g.type_params.len == 0)
        try diags.print("{s}<{s}>", .{ g.name.text, name.text })
    else
        try diags.print("{s}, {s}>", .{ text[start .. end - 1], name.text });
    const pieces = try diags.arena.dupe(diag.Piece, &.{.{ .start = start, .end = end, .text = written }});
    try diags.addEdit(src, name.start, "unknown-type", try diags.print("there is no type `{s}`, and a generic function declares each type parameter it names, in `<>` after its name", .{name.text}), try diags.print("write `{s}`", .{written}), pieces);
}

fn storageField(types: *Types, i: u32, name: []const u8) ?Type {
    const d = types.typeAt(i);
    return d.fields[d.field(name) orelse return null].type;
}

fn missingMember(types: *Types, i: u32, name: []const u8) !bool {
    const decl = types.typeAt(types.typeAt(i).decl(i));
    try @import("../checker.zig").missingBuiltin(types.diags, decl.src, decl.name_start, try types.diags.print("{s}.{s}", .{ decl.name, name }));
    return false;
}

/// Indexing, slicing and the cleanup of live map entries read fields directly,
/// even if no written function mentions them. Follow the actual storage types.
fn stdStorage(types: *Types) !bool {
    // The native list descriptor has exactly two fields for a slice, four for a list.
    for ([_]struct { name: []const u8, fields: []const []const u8 }{
        .{ .name = slice_decl, .fields = &.{ "items", "count" } },
        .{ .name = "List", .fields = &.{ "items", "count", "capacity", "gap" } },
    }) |layout| {
        const i = types.std_decls.get(layout.name) orelse continue;
        const d = types.typeAt(i);
        for (layout.fields) |name| {
            if (d.field(name) == null) return missingMember(types, i, name);
        }
        if (types.listOf(.ofNamed(i)) == null) return missingMember(types, i, "items: Ptr<T>");
        if (d.fields.len != layout.fields.len) {
            try report(types.diags, d.src, d.name_start, "missing-builtin", try types.diags.print("`std` declares {d} fields on `{s}`, but this compiler requires exactly {d}", .{ d.fields.len, d.name, layout.fields.len }), try types.diags.print("keep only `{s}`, or use the standard library that comes with this compiler", .{try std.mem.join(types.arena, "`, `", layout.fields)}));
            return false;
        }
    }
    for ([_][]const u8{ "Map", "Set" }) |name| {
        const i = types.std_decls.get(name) orelse continue;
        const list = storageField(types, i, "list") orelse return missingMember(types, i, "list");
        if (types.listOf(list) == null) return missingMember(types, i, "list: List<…>");
        const table = storageField(types, i, "table") orelse return missingMember(types, i, "table");
        const t = table.namedIndex() orelse return missingMember(types, i, "table: Table<…>");
        const dead = storageField(types, t, "dead") orelse return missingMember(types, t, "dead");
        if (types.listOf(dead) == null) return missingMember(types, t, "dead: List<u64>");
        if (storageField(types, t, "holes") == null) return missingMember(types, t, "holes");
    }
    const i = types.std_decls.get("std::HandleMap") orelse return true;
    const slots = storageField(types, i, "slots") orelse return missingMember(types, i, "slots");
    if (storageField(types, i, "used") == null) return missingMember(types, i, "used");
    const list = types.listOf(slots) orelse return missingMember(types, i, "slots: List<HandleEntry<T>>");
    const item = list.item.namedIndex() orelse return missingMember(types, i, "slots: List<HandleEntry<T>>");
    const handle = storageField(types, item, "handle") orelse return missingMember(types, item, "handle");
    if (storageField(types, item, "value") == null) return missingMember(types, item, "value");
    if (types.handleGeneration(handle) == null) {
        const h = types.std_decls.get("std::Handle") orelse {
            const d = types.typeAt(i);
            try @import("../checker.zig").missingBuiltin(types.diags, d.src, d.name_start, "std::Handle");
            return false;
        };
        if (storageField(types, h, "generation") == null) return missingMember(types, h, "generation");
        return missingMember(types, item, "handle: Handle<T>");
    }
    return true;
}

/// Pass 1: the rules about declarations' headers, the structs and enums, and the table of
/// signatures. Null if std lacks a declaration the compiler needs.
pub fn collect(arena: Allocator, units: []const Unit, files: []const FileScope, diags: *diag.List, options: @import("../checker.zig").CheckOptions, prefix: ?*const Table) !?Collected {
    // The names of the structs and enums first, so any declaration can name any of them.
    const types = try arena.create(Types);
    // Only the checker reads this growable table. Back it separately so growing it
    // can move or free the old buffer; the pointers stored in it still use `arena`.
    types.* = .{ .arena = arena, .diags = diags, .target = options.target, .packages = options.packages, .list_allocator = @import("../arena_backing.zig").allocator, .files = files };
    errdefer types.list.deinit(types.listAllocator());
    var nominal: Runs = .{};
    var written: Runs = .{};
    if (prefix) |base| {
        const old = base.list;
        nominal = .{ .prefix_end = base.nominal.end, .start = @intCast(base.types().len) };
        written = .{ .prefix_end = base.written.end, .start = @intCast(base.sigCount()) };
        types.frozen = if (old.frozen.len != 0) old.frozen else .of(base.types().local);
        types.format_iface = old.format_iface;
        types.std_origin = old.std_origin;
        types.std_decls = old.std_decls;
        types.static_self = old.static_self;
        types.lines = old.lines;
        types.files = try @import("std_prefix.zig").privateFiles(arena, files, base.c_files);
        types.made.parent = &old.made;
        types.type_spellings.parent = &old.type_spellings;
        types.constant_spellings.parent = &old.constant_spellings;
        types.defaults.values.parent = &old.defaults.values;
        types.c_fns = try old.c_fns.clone(arena);
        std.debug.assert(old.fn_entries.items.len == 0);
    }
    // The fields each declares: a struct's own, or each variant's of an enum; and its type
    // parameters.
    const Members = union(enum) { fields: []const ast.Field, variants: []const ast.Variant };
    var decls: std.ArrayList(Members) = .empty;
    var decl_params: std.ArrayList([]const ast.TypeParam) = .empty;
    var type_by_name: @import("tables.zig").Names = .empty;
    if (prefix) |base| type_by_name.parent = &base.type_by_name;
    // Each struct's and enum's declaration, by type, for its marks (`wire.validate`).
    var asts: std.ArrayList(?*const ast.Decl) = .empty;
    for (units) |unit| {
        const src = unit.src;
        for (unit.file.decls) |*decl_at| {
            const decl = decl_at.*;
            const name, const params = switch (decl) {
                .@"struct" => |st| .{ st.name, st.params },
                .@"enum" => |en| .{ en.name, en.params },
                .interface => |it| .{ it.name, &.{} },
                .alias => |a| .{ a.name, &.{} },
                else => continue,
            };
            const rename: ?[]const diag.Piece = if (decl != .@"struct" or !ast.isConstantName(name.text))
                null
            else if (decl.@"struct".public or decl.@"struct".exported != null)
                &.{}
            else
                try structRename(diags, units, unit, name);
            try reportTypeName(diags, src, name, if (decl == .interface) "interface" else "type", rename);
            if (!src.in_std and (isBuiltinName(name.text) or isPointerName(name.text))) try builtinName(diags, src, types.packages.get(src.package), name, if (decl == .interface) "interface" else "type");
            const full = try declaredName(arena, src, name.text);
            const key = try keyOf(arena, src.prefix(), name.text);
            if (type_by_name.get(key)) |i| {
                const first = types.typeAt(i).*;
                try report(diags, src, name.start, "duplicate-type", try diags.print("a type named `{s}` already exists, at {s}:{d}", .{ name.text, first.src.name, first.line }), try duplicateFix(diags, first.src, src, "rename one of them, or remove one"));
            } else {
                try type_by_name.put(arena, key, @intCast(types.typeSlice().len));
            }
            var iface: ?*Iface = null;
            if (decl == .interface) {
                iface = try arena.create(Iface);
                iface.?.* = .{
                    .decl = decl.interface,
                    .every = src.in_std and std.mem.eql(u8, full, StdIface.format.name()),
                    .errors = src.in_std and std.mem.eql(u8, full, "std::Error"),
                    .threads = src.in_std and std.mem.eql(u8, full, StdIface.any_thread.name()),
                };
            }
            const alias = if (decl == .alias) try arena.create(Alias) else null;
            if (alias) |a| a.* = .{ .written = decl.alias.target };
            if (src.in_std) {
                const named = try types.std_decls.getOrPut(arena, full);
                if (!named.found_existing) named.value_ptr.* = @intCast(types.typeSlice().len);
            }
            try types.appendType(.{
                .name = full,
                .declared_name = name.text,
                .alias = alias,
                // The placeholder has no representation, like a type parameter.
                .open = alias != null,
                .public = switch (decl) {
                    .@"test" => unreachable,
                    inline else => |x| x.public,
                },
                .exported = decl == .@"struct" and decl.@"struct".exported != null,
                .src = src,
                .name_start = name.start,
                // `pub` goes before `export`.
                .decl_start = switch (decl) {
                    .@"struct" => |st| st.exported orelse st.start,
                    inline else => |x| x.start,
                },
                .line = src.lineCol(name.start).line,
                .in_test_file = isTestFile(src),
                .fields = &.{},
                .variants = if (decl == .@"enum") try checkVariants(arena, diags, src, decl.@"enum") else null,
                .iface = iface,
            });
            try decls.append(arena, switch (decl) {
                .@"struct" => |st| .{ .fields = st.fields },
                .@"enum" => |en| .{ .variants = en.variants },
                else => .{ .fields = &.{} },
            });
            try decl_params.append(arena, params);
            try asts.append(arena, if (decl == .@"struct" or decl == .@"enum") decl_at else null);
        }
    }
    // Synthetic types use the first declaration in source order. Its module
    // determines whether a local's inferred `fn()` can be written back.
    if (types.origin == null) types.origin = types.std_origin;
    // Even resolving signatures constructs slices. Establish the required std names
    // before making types, including during error recovery on a replacement library.
    if (options.require_std and prefix == null) {
        const required = [_]struct { name: []const u8, file: []const u8 }{
            .{ .name = slice_decl, .file = "std/slice.kova" },
            .{ .name = "List", .file = "std/list.kova" },
            .{ .name = "std::Duration", .file = "std/duration.kova" },
            .{ .name = "std::Capability", .file = "std/io.kova" },
            .{ .name = "std::IoError", .file = "std/io.kova" },
        };
        for (required) |r| if (!types.std_decls.contains(r.name)) {
            const src = for (units) |u| {
                if (u.src.in_std and std.mem.eql(u8, u.src.name, r.file)) break u.src;
            } else types.std_origin orelse units[0].src;
            try @import("../checker.zig").missingBuiltin(diags, src, 0, r.name);
            types.list.deinit(types.listAllocator());
            return null;
        };
    }
    nominal.end = @intCast(types.typeSlice().len);
    const used = try arena.alloc(bool, nominal.end);
    @memset(used, false);
    var resolver: Resolver = .{ .diags = diags, .types = types, .nominal = nominal, .type_by_name = &type_by_name, .used = used, .files = types.files, .library_files = if (prefix) |base| base.list.files else &.{} };
    try resolveExtends(arena, &resolver);
    // What each struct and enum implements: `std::Error`, or an interface of the module.
    {
        var i = nominal.start;
        for (units, files) |unit, *file| for (unit.file.decls) |decl| {
            const keyword, const name, const params, const implements, const parts = switch (decl) {
                .@"struct" => |st| .{ "struct", st.name, st.params, st.implements, st.conditions },
                .@"enum" => |en| .{ "enum", en.name, en.params, en.implements, en.conditions },
                .interface, .alias => {
                    i += 1;
                    continue;
                },
                else => continue,
            };
            const found = try checkImplements(arena, &resolver, file, keyword, name.text, params, implements, parts);
            types.typeAt(i).is_error = found.is_error;
            types.typeAt(i).implements = found.ifaces;
            types.typeAt(i).implements_at = found.at;
            types.typeAt(i).std_ifaces = found.std_ifaces;
            types.typeAt(i).std_at = found.std_at;
            types.typeAt(i).written_implements = implements;
            types.typeAt(i).written_conditions = parts;
            types.typeAt(i).drops = found.drops;
            if (decl == .@"struct" and unit.src.in_std) types.typeAt(i).used_up = try UsedUp.of(arena, diags, unit.src, decl.@"struct".marks);
            i += 1;
        };
    }
    // The type parameters of each generic struct and enum, which its fields may name: the
    // declaration is its own instance, with them as its type arguments.
    const scopes = try arena.alloc([]const Scoped, decl_params.items.len);
    for (decl_params.items, scopes, nominal.start..) |params, *scope, i| {
        scope.* = &.{};
        if (params.len == 0) continue;
        const info = types.typeAt(i).*;
        scope.* = try typeParams(arena, diags, types, &type_by_name, resolver.fileOf(info.src), params, &.{});
        resolver.exposer = if (info.public) .{ .name = ownName(info), .part = "a constraint on its type parameters" } else null;
        try resolver.constrain(info.src, params, scope.*);
        resolver.exposer = null;
        const args = try arena.alloc(Type, scope.len);
        for (scope.*, args) |p, *a| a.* = p.type;
        types.typeAt(i).generic = @intCast(i);
        types.typeAt(i).args = args;
        types.typeAt(i).open = true;
    }
    // The conditions on each type's line, which name its type parameters, before any type
    // is checked against an interface.
    {
        var i = nominal.start;
        for (units, files) |unit, *file| for (unit.file.decls) |decl| {
            const implements, const parts = switch (decl) {
                .@"struct" => |st| .{ st.implements, st.conditions },
                .@"enum" => |en| .{ en.implements, en.conditions },
                .interface, .alias => {
                    i += 1;
                    continue;
                },
                else => continue,
            };
            if (parts.len > 0) try lineConditions(&resolver, file, i, implements, parts);
            i += 1;
        };
    }
    try @import("interfaces.zig").builtinLines(arena, &resolver, units, files);

    // The constants, before the fields, whose arrays may take their length from one.
    const consts = try arena.create(Consts);
    consts.* = .{};
    var const_list: std.ArrayList(Constant) = .empty;
    if (prefix) |base| {
        consts.by_name.parent = &base.consts.by_name;
        consts.frozen = if (base.consts.frozen.len != 0) base.consts.frozen else .of(base.consts.local());
    }
    const const_start = consts.frozen.len;
    for (units, files) |unit, *file| for (unit.file.decls) |decl| if (decl == .@"const") {
        const d = decl.@"const";
        const src = unit.src;
        if (!d.name_reported) try checkConstName(diags, src, d.name);
        // Known as a function is, by its module's path and its name (see `keyOf`).
        const key = try keyOf(arena, src.prefix(), d.name.text);
        if (consts.by_name.get(key)) |k| {
            const first = if (k < const_start) consts.at(k).* else const_list.items[k - const_start];
            try report(diags, src, d.name.start, "duplicate-constant", try diags.print("a constant named `{s}` already exists, at {s}:{d}", .{ d.name.text, first.src.name, first.line }), try duplicateFix(diags, first.src, src, "rename one of them, or remove one"));
        } else {
            try consts.by_name.put(arena, key, @intCast(const_start + const_list.items.len));
        }
        try const_list.append(arena, .{ .decl = d, .public = d.public, .src = src, .file = file, .line = src.lineCol(d.name.start).line, .in_test_file = isTestFile(src), .type = .err });
    };
    consts.list = const_list.items;
    resolver.consts = consts;
    for (const_start..consts.count()) |k| try resolver.constType(@intCast(k));
    for (nominal.start..nominal.end) |k| {
        const info = types.typeAt(k).*;
        if (info.alias) |a| _ = try resolver.resolveAlias(@intCast(k), info.src, a.written);
    }

    // The fields, of a struct and of each variant of an enum. A variant's list is apart
    // from the list of types, so a field that makes an instance moves neither.
    for (decls.items, scopes, decl_params.items, nominal.start..) |d, scope, params, k| {
        const i: u32 = @intCast(k);
        resolver.scope = scope;
        // Named as the type's own module writes it, where its fields' errors are.
        const own = ownName(types.typeAt(i).*);
        switch (d) {
            .fields => |fields| {
                const out = try resolveFields(arena, &resolver, types.typeAt(i).*, own, fields, i, params);
                types.typeAt(i).fields = out;
            },
            .variants => |variants| for (variants, types.typeAt(i).variants.?) |v, *out| {
                out.fields = try resolveFields(arena, &resolver, types.typeAt(i).*, try diags.print("{s}.{s}", .{ own, v.name.text }), v.fields, i, params);
            },
        }
    }
    resolver.scope = &.{};
    try types.fillPending(nominal.start);
    if (options.require_std and prefix == null and !try stdStorage(types)) {
        types.list.deinit(types.listAllocator());
        return null;
    }
    for (resolver.result_fields.items) |r| try r.diagnose(types, diags);
    try checkCycles(arena, diags, types.typeSlice(), nominal.start);
    try types.checkOwnPlain();
    // Plainness depends on the complete field graph, including generic instances.
    for (consts.local()) |*ct| {
        if (!aggregateConstType(types, ct.type)) continue;
        const at = ct.decl.type_name.?.start;
        if (try notConstType(diags, types, ct.src, at, ct.decl, ct.type) or
            try clockInConst(diags, types, ct.src, at, ct.decl, ct.type)) ct.type = .err;
    }

    // The functions.
    var sigs: @import("tables.zig").Signatures = .{};
    var by_name: @import("tables.zig").Names = .empty;
    var operators: declared_ops.Index = .empty;
    var rejected: std.ArrayList(Table.Rejected) = .empty;
    var test_names: std.ArrayList(struct { name: []const u8, src: *const diag.Source, line: u32 }) = .empty;
    if (prefix) |base| {
        by_name.parent = &base.by_name;
        operators.parent = &base.operators;
        sigs.frozen = base.signatureRows();
    }
    // Source references are local to this run. Synthetic slots have none.
    var fn_decls: std.ArrayList(*const ast.Fn) = .empty;
    var test_io: std.ArrayList(?Type) = .empty;
    for (units) |unit| {
        const src = unit.src;
        const is_test_file = isTestFile(src);
        // The type parameters of each generic function of the file, by its start, which a
        // function declared in its body reads (see `ast.Fn.local`).
        var fn_scopes: std.AutoHashMapUnmanaged(u32, []const Scoped) = .empty;
        for (unit.file.decls) |*decl| switch (decl.*) {
            .@"struct", .@"enum", .interface, .alias, .@"const", .builtin => {},
            .@"test" => |t| {
                if (!is_test_file) {
                    const stem = if (std.mem.endsWith(u8, src.name, ".kova")) src.name[0 .. src.name.len - ".kova".len] else src.name;
                    try report(diags, src, t.start, "test-placement", "a `test` block can only be in a `.test.kova` file", try diags.print("move it to `{s}.test.kova`", .{stem}));
                }
                // A test's name is unique in its module.
                for (test_names.items) |s| {
                    if (std.mem.eql(u8, s.name, t.name) and sameModule(s.src, src)) {
                        try report(diags, src, t.name_start, "duplicate-test", try diags.print("a test named \"{s}\" already exists, at {s}:{d}", .{ t.name, s.src.name, s.line }), "give each test its own name");
                        break;
                    }
                }
                try test_names.append(arena, .{ .name = t.name, .src = src, .line = src.lineCol(t.start).line });
                try test_io.append(arena, try testParam(diags, &resolver, src, is_test_file, t));
                if (t.params.len != 0 and ast.CCallMark.of(t.marks) == .blocks) {
                    const p = t.params[0];
                    try report(diags, src, p.name.start, "blocks-io", try diags.print("test \"{s}\" can't take `io` under `#c(blocks)`, which can run on another thread", .{t.name}), "move the C call into a named `fn` marked `#c(blocks)` and call it from the test, or use `#c(thread_bound)` to keep the C work on this thread");
                }
            },
            .func => |f| {
                if (f.synthetic_twin) {
                    try twins.signature(arena, &sigs, f);
                    try fn_decls.append(arena, &decl.func);
                    continue;
                }
                const name = f.name.text;
                // These two std methods describe the kind of capability they derive.
                const capability_projection = if (src.in_std and f.on_value) blk: {
                    const owner = (f.owner orelse break :blk false).text;
                    break :blk (std.mem.eql(u8, src.module, "std::testing") and std.mem.eql(u8, owner, "World") and std.mem.eql(u8, name, "io")) or
                        (std.mem.eql(u8, src.module, "std") and std.mem.eql(u8, owner, "Io") and std.mem.eql(u8, name, "cpu"));
                } else false;
                if (f.operator == null and !capability_projection) try checkName(diags, src, f.name, "function");
                var owner: ?Attached = null;
                var scope: []const Scoped = &.{};
                if (f.owner) |o| {
                    owner = try attachTo(arena, diags, &resolver, &type_by_name, src, is_test_file, f);
                    if (owner) |a| scope = a.scope;
                    // `Self` outside an interface has had its one error, which fixes each.
                    if (std.mem.eql(u8, o.text, "Self")) scope = &.{.{ .name = "Self", .type = .err }};
                    if (owner == null or owner.?.foreign) {
                        owner = null;
                        try rejected.append(arena, .{ .owner = o.text, .name = name });
                    }
                }
                if (f.operator != null) scope = try declared_ops.scopeOf(&resolver, src, f);
                const attachment_visible = if (owner) |a| if (a.decl) |d| types.typeAt(d).public else true else f.owner == null;
                // The header shows an `export fn` of a public module, `pub` or not, and
                // `pub` and `export` are independent (design/c-abi.md, Being called from C).
                const header: ?[]const u8 = if (f.exported == null or f.owner != null)
                    null
                else if (types.packages.get(src.package)) |pk|
                    if (pk.exports(src.module)) try diags.print("{s}.h", .{pk.name}) else null
                else
                    "the library's header";
                resolver.exposer = if (ast.functionIsPublic(f.public, attachment_visible))
                    .{ .name = if (f.owner) |o| try diags.print("{s}.{s}", .{ o.text, name }) else name, .part = "its signature", .header = header }
                else if (header != null)
                    .{ .name = name, .part = "its signature", .public = false, .header = header }
                else
                    null;
                defer resolver.exposer = null;
                // Those of the function around it that it doesn't declare itself.
                if (f.local) |l| if (l.around) |at| if (fn_scopes.get(at)) |outer| {
                    var kept: std.ArrayList(Scoped) = .empty;
                    for (outer) |x| if (for (f.type_params) |t| {
                        if (std.mem.eql(u8, t.name.text, x.name)) break false;
                    } else true) try kept.append(arena, x);
                    scope = kept.items;
                };
                if (f.type_params.len > 0) {
                    const own = try typeParams(arena, diags, types, &type_by_name, resolver.fileOf(src), f.type_params, scope);
                    try resolver.constrain(src, f.type_params, own);
                    scope = try std.mem.concat(arena, Scoped, &.{ scope, own });
                }
                resolver.scope = scope;
                const named_main = f.owner == null and !src.in_std and std.mem.eql(u8, name, "main");
                // A program starts in its package's root module (design/modules.md, Packages),
                // and a dependency is a library.
                if (named_main and ofDep(src) and std.mem.eql(u8, src.module, types.packages.get(src.package).?.name)) {
                    const dep = types.packages.get(src.package).?;
                    const fix = if (dep.local != null)
                        try diags.print("move the program into `cmd/` in the local package, or remove `{s}` from `[deps]`", .{dep.name})
                    else
                        try diags.print("depend on a version of `{s}` that has no `main`, or remove `{s}` from `[deps]`", .{ dep.name, dep.name });
                    try report(diags, src, f.name.start, "dependency-main", try diags.print("`main` starts a program, and `{s}` is a dependency, which is a library: a build's `main` is the one of the package being built", .{dep.name}), fix);
                } else if (named_main and !src.root and !src.isProgram()) {
                    try report(diags, src, f.name.start, "main-place", try diags.print("`main` starts a program, so it is in the package's root module, the files directly in `src/`, or directly in a program's `cmd/<name>/` folder; this file is in `{s}`", .{src.module}), "move `main` to a file directly in `src/`, as `src/main.kova`, which imports this module for what it needs");
                }
                const is_main = named_main and (src.root or src.isProgram());
                // C's `int main`, also as `int!E`: the error is `main`'s, whose fix is a `u8`, so
                // the signature resolves `u8!E`, which checks `E` as any `!` does.
                const int_main = is_main and f.ret != null and isIntRet(f.ret.?.text);
                resolver.plain_fn = if (f.operator == null and f.owner == null and f.local == null) .{ .name = f.name, .type_params = f.type_params } else null;
                var sig = try signature(arena, diags, &resolver, src, is_test_file, if (int_main) try intRetAsU8(arena, f) else f, owner, scope);
                resolver.plain_fn = null;
                resolver.scope = &.{};
                if (f.local) |l| try localFunction(arena, diags, types, src, f, l, sig) else if (scope.len > 0) try fn_scopes.put(arena, f.start, scope);
                if (is_main) {
                    if (int_main) sig.ret = sig.ret orelse .err;
                    try checkMain(diags, types, src, is_test_file, f, sig);
                    sig.is_main = !is_test_file;
                }
                if (f.type_params.len > 0 and f.local == null) {
                    const file = for (resolver.files) |*x| {
                        if (x.src == src) break x;
                    } else unreachable;
                    sig.single_type_params = try usedOnce(diags, types, src, f, sig, scope[scope.len - f.type_params.len ..], try file.importIt(arena, Modules.root));
                }
                // A built-in type `std` attaches functions to has no fields, and no copy word.
                if (f.operator != null) {
                    try declared_ops.register(arena, diags, types, &operators, &sigs, f, sig);
                } else if (if (owner) |a| a.decl != null else false) {
                    try declared_ops.habit(diags, types, f, sig);
                    const s = owner.?.decl.?;
                    const info = types.typeAt(s).*;
                    // A type that implements `std::Cleanup` writes its own `clone`, and so does
                    // the slice, whose clone is a `List`.
                    if (isCopyWord(name) and !((info.drops or std.mem.eql(u8, info.name, slice_decl)) and std.mem.eql(u8, name, "clone"))) {
                        try report(diags, src, f.name.start, "reserved-name", try diags.print("the compiler writes `clone`, and `copy` is no function, so a function attached to {s} can't be named `{s}`", .{ info.kind(), name }), try diags.print("rename it, or remove it: plain data is copied without a word, and `{s}.clone()` copies any other value", .{valueName("_", info.name)}));
                    } else if (info.field(name)) |k| {
                        try report(diags, src, f.name.start, "field-function", try diags.print("`{s}` has a field `{s}`, so a function attached to it can't take that name", .{ spelledIn(src, info.src, info.name), name }), try diags.print("rename the function or the field `{s}`, on {s}:{d}, so that `{s}` and `{s}()` don't both exist", .{ name, info.src.name, info.src.lineCol(info.fields[k].start).line, name, name }));
                    } else if (sigs.method(s, name)) |id| duplicate: {
                        const other = sigs.get(id);
                        // Point to the declaration to remove, whichever came first.
                        const separate: ?Signature = if (sig.arrow() and other.pair != null)
                            sig
                        else if (other.arrow() and f.writableHeader() != null and f.alsoMut() != null)
                            other
                        else
                            null;
                        if (separate) |arrow| {
                            try report(diags, arrow.src, arrow.name_start, "also-mut", try diags.print("`#also_mut` on `.{s}` already declares `->{s}`", .{ name, name }), try diags.print("remove the separate `->{s}` declaration, or give it its own name", .{name}));
                            break :duplicate;
                        }
                        const fix = try duplicateFix(diags, other.src, src, "rename one of them, or remove one");
                        try report(diags, src, f.name.start, "duplicate-function", try diags.print("a function named `{s}` already exists, at {s}:{d}", .{ spelledIn(src, sig.src, sig.name), other.src.name, other.line }), fix);
                    }
                } else if (f.owner == null) {
                    // A function of a module other than the package's root is known by its
                    // module's path and its name, as `std::testing::expect` (see `keyOf`):
                    // the modules don't see each other's.
                    const key = try keyOf(arena, src.prefix(), name);
                    if (by_name.get(key)) |i| {
                        const first = sigs.get(i);
                        try report(diags, src, f.name.start, "duplicate-function", try diags.print("a function named `{s}` already exists, at {s}:{d}", .{ name, first.src.name, first.line }), try duplicateFix(diags, first.src, src, "rename one of them, or remove one"));
                    } else {
                        try by_name.put(arena, key, @intCast(sigs.count()));
                    }
                }
                try sigs.append(arena, sig);
                try fn_decls.append(arena, &decl.func);
            },
        };
    }

    // A function whose first parameter is a struct or enum of the module is declared on that
    // value: a plain one, and one declared on the type that it takes first. Of a generic
    // type, only one written for every instance can be, with a type parameter of its own
    // for each of the type's and no other. One that returns another such type, a `T!E` of one
    // too, may be declared on that type instead, as a constructor is: `fn Line.new(from: Point, to: Point) Line`.
    const Own = struct {
        fn attachable(info: TypeInfo, unit: Unit, sig: *const Signature) bool {
            return !(info.param or info.iface != null or info.func != null or info.c_record != null or info.array != null or info.pointer or !sameModule(info.src, unit.src) or !sameSet(info.args, sig.type_params));
        }
    };
    written.end = @intCast(sigs.count());
    var i: usize = written.start;
    for (units) |unit| for (unit.file.decls) |decl| if (decl == .func) {
        const sig = sigs.edit(i);
        i += 1;
        // A capability is passed, never what a function is declared on: `time::now(io)`
        // (design/effects.md, Effects).
        // An `export fn` is free: its name is C's (design/c-abi.md, Being called from C).
        if (sig.operator != null or sig.on_value or sig.params.len == 0 or types.capability(sig.params[0].type) != null or decl.func.exported != null) continue;
        const s = sig.params[0].type.namedIndex() orelse continue;
        const info = types.typeAt(s).*;
        // A type of another module, as `std`, is that module's, a function type is no struct,
        // and a C struct is `c.h`'s, which takes no function.
        if (!Own.attachable(info, unit, sig)) continue;
        if (decl.func.owner != null and sig.owner != info.decl(s)) continue;
        const name = spelledIn(unit.src, info.src, info.name);
        const first = decl.func.params[0].type_name.text;
        const aliased = if (typeIndex(&type_by_name, resolver.fileOf(unit.src), first)) |k| types.typeAt(k).alias != null else false;
        // A result that is a view or a place lies in a parameter, and an iterator's is each
        // value it yields: neither is a value it builds.
        const made: ?u32 = if (sig.ret == null or decl.func.view != null or decl.func.place != null or decl.func.iterator) null else (if (sig.ret.?.isUnion()) sig.ret.?.unionValue() else sig.ret.?).namedIndex();
        const result: ?[]const u8 = if (made) |r| if (r != s and Own.attachable(types.typeAt(r).*, unit, sig)) spelledIn(unit.src, types.typeAt(r).src, types.typeAt(r).name) else null else null;
        try mustAttach(arena, diags, units, unit.src, decl.func, name, if (aliased) name else first, result);
        sig.on_value = true;
        sig.misdeclared = true;
    };
    // The functions of the interfaces, then those each constraint grants a type parameter,
    // after every declared function: pass 2 checks the bodies in the order of `sigs`.
    try interfaceSigs(arena, diags, &resolver, &sigs);
    try constraintSigs(arena, diags, types, &sigs, nominal.start);
    try @import("wire.zig").validate(arena, diags, types, asts.items, &sigs, scopes, nominal.start, written);
    var implementing = try conformance(arena, diags, types, nominal, &sigs, written, fn_decls.items, &operators);
    try checkCleanups(arena, diags, types, nominal, &sigs, written, &implementing);
    for (sigs.building()[0 .. written.end - written.start], fn_decls.items) |sig, f| {
        if (!sig.twin and sig.c_call_mark == .blocks) try checkBlocksTransport(diags, types, sig, f.params);
    }
    var builtins: std.ArrayList(u32) = .empty;
    if (prefix == null) {
        for (sigs.building(), 0..) |sig, k| if (sig.builtin() != null) try builtins.append(arena, @intCast(k));
        try @import("interfaces.zig").builtinConformance(diags, types, sigs.building(), builtins.items);
    }
    const hashing: ?C.Hashing = if (prefix) |base| base.hashing else hashing: {
        var fns: [5]u32 = undefined;
        for ([_][]const u8{ "std::hash_u64", "std::hash_string", "std::hash_mix", "std::os::hash_seed", "std::os::hash_bytes" }, &fns) |key, *f| {
            f.* = by_name.get(key) orelse break :hashing null;
            if (!sigs.get(f.*).src.in_std) break :hashing null;
        }
        break :hashing .{ .int = fns[0], .string = fns[1], .mix = fns[2], .seed = fns[3], .bytes = fns[4] };
    };

    // A constant takes no function's name.
    for (consts.local()) |ct| {
        const key = try keyOf(arena, ct.src.prefix(), ct.decl.name.text);
        if (consts.by_name.get(key) == null) continue;
        if (by_name.get(key)) |k| {
            _ = consts.by_name.own.remove(key);
            const f = sigs.get(k);
            try report(diags, ct.src, ct.decl.name.start, "duplicate-name", try diags.print("`{s}` is the name of a function, at {s}:{d}", .{ ct.decl.name.text, f.src.name, f.line }), try duplicateFix(diags, f.src, ct.src, "rename one of them: a name means one thing throughout a module"));
        }
    }

    const exported = try exports(arena, diags, types, units, sigs.building(), written.start);
    const function_values = try arena.alloc(bool, sigs.count());
    @memset(function_values, false);

    return .{
        .table = .{
            .sigs = .of(sigs.building()),
            .written = written,
            .prefix = prefix,
            .function_values = function_values,
            .by_name = by_name,
            .operators = operators,
            .list = types,
            .nominal = nominal,
            .type_by_name = type_by_name,
            .type_used = used,
            .rejected = rejected.items,
            .implementing = implementing.items,
            .builtins = if (prefix) |base| base.builtins else builtins.items,
            .hashing = hashing,
            .exports = if (prefix) |base| try std.mem.concat(arena, @import("exports.zig").Exported, &.{ exported.entries, base.exports }) else exported.entries,
            .io_exports = exported.io,
            .test_io = test_io.items,
            .consts = consts,
            .units = units,
        },
        .missing_std = resolver.missing_std.items,
    };
}

/// Whether `a` and `b` hold the same types, each once: the type arguments of an instance
/// that are exactly a function's type parameters, in any order.
fn sameSet(a: []const Type, b: []const Type) bool {
    if (a.len != b.len) return false;
    for (a, 0..) |x, k| {
        if (std.mem.indexOfScalar(Type, b, x) == null) return false;
        if (std.mem.indexOfScalar(Type, a[0..k], x) != null) return false;
    }
    return true;
}

/// The fix of the error of `f`, declared inside a body (see `ast.Fn.local`), when its header
/// names a type parameter of the function around it: the declaration at the top level
/// declares it, with its constraints, as the body around it has them, before its own.
fn localFunction(arena: Allocator, diags: *diag.List, types: *const Types, src: *const diag.Source, f: ast.Fn, l: ast.Fn.Hoisted, sig: Signature) !void {
    const own = f.type_params.len - l.inherited;
    var named: std.ArrayList(ast.TypeParam) = .empty;
    for (sig.scope, 0..) |x, k| {
        const in_header = for (sig.params) |q| {
            if (types.mentions(q.type, x.type)) break true;
        } else if (sig.ret) |r| types.mentions(r, x.type) else false;
        if (k < sig.scope.len - own and !in_header) continue;
        const info = types.typeAt(x.type.namedIndex() orelse continue).*;
        var spelled: std.ArrayList(u8) = .empty;
        try spelled.appendSlice(arena, x.name);
        var n: usize = 0;
        for (std.enums.values(numeric.Numeric)) |nc| if (info.numeric.contains(nc)) {
            try spelled.print(arena, "{s}{s}", .{ if (n == 0) ": " else " & ", nc.name() });
            n += 1;
        };
        // What a numeric constraint extends is spelled by it.
        for (std.enums.values(StdIface)) |si| if (info.std_ifaces.contains(si) and (info.numeric.count() == 0 or si == .any_thread)) {
            try spelled.print(arena, "{s}{s}", .{ if (n == 0) ": " else " & ", si.name() });
            n += 1;
        };
        if (info.is_error) {
            try spelled.print(arena, "{s}std::Error", .{if (n == 0) ": " else " & "});
            n += 1;
        }
        for (info.constraints) |c| {
            try spelled.print(arena, "{s}{s}", .{ if (n == 0) ": " else " & ", spelledIn(src, types.typeAt(c).src, types.typeAt(c).name) });
            n += 1;
        }
        try named.append(arena, .{ .name = .{ .text = spelled.items, .start = 0 } });
    }
    if (named.items.len == own) return;
    var top = ast.FnHeader.of(f);
    top.type_params = named.items;
    var header = top;
    header.name = "";
    header.type_params = f.type_params[l.inherited..];
    const anon = try std.mem.replaceOwned(u8, arena, try diags.print("{f}", .{header}), "fn (", "fn(");
    const fix = try diags.print("move it to the top level, as `{f} {{ … }}`, where it reads only its parameters; or where `{s}` is passed, write the function there without its name: `{s} {{ … }}`", .{ top, f.name.text, anon });
    const lc = src.lineCol(f.start);
    for (diags.items.items) |*d| if (d.line == lc.line and d.col == lc.col and std.mem.eql(u8, d.file, src.name) and std.mem.eql(u8, d.name, "local-function")) {
        d.fix = fix;
    };
}

/// Whether interface `i`, or one it extends, requires a function of the type itself,
/// `fn Self.new()`, read from the declarations: their signatures are read after.
fn requiresOfType(types: Infos, i: u32) bool {
    const it = infoAt(types, i).iface.?;
    for (it.decl.fns) |f| if (f.onSelf()) return true;
    for (it.ancestors) |a| for (infoAt(types, a).iface.?.decl.fns) |f| if (f.onSelf()) return true;
    return false;
}

/// Reports each type parameter of `own`, those of function `f` (`sig`) itself, that its
/// signature names once, as the bare type of a read-only or `mut` parameter: an interface
/// does that job, as the parameter's type, dispatched through a table.
/// `import_std` is what the fix adds when the file doesn't import `std`, as `importIt` gives.
fn usedOnce(diags: *diag.List, types: *const Types, src: *const diag.Source, f: ast.Fn, sig: Signature, own: []const Scoped, import_std: []const u8) ![]Signature.SingleTypeParam {
    // This std callback has to match the exact App type of the server it is passed to.
    // An interface parameter would give it a different function type, even if App implements it.
    if (src.in_std and std.mem.eql(u8, sig.name, "http::report_faults_to_stderr")) return &.{};
    var hints: std.ArrayList(Signature.SingleTypeParam) = .empty;
    for (own) |x| {
        const info = types.typeAt(x.type.namedIndex().?).*;
        if (info.constraint_error) continue;
        // A numeric constraint is no interface: `fn is_nan<T: std::Float>(x: T) bool` is the
        // signature it looks like (design/generics.md, Interfaces and generics).
        if (info.numeric.count() > 0 or info.std_ifaces.contains(.clone)) continue;
        // `std::Error` beside an interface of the module, as `<E: std::Error & Shape>`: no one
        // interface is both, as an interface that extends `std::Error` is not built, so `e: Shape`
        // would drop what passes `e` on as an error (provisional; design/generics.md, Interfaces and generics).
        if (info.is_error and info.constraints.len > 0) continue;
        // A value of an interface has none of the functions it requires of the type itself,
        // which a body calls on `T`.
        const on_type = for (info.constraints) |c| {
            if (requiresOfType(types.typeSlice(), c)) break true;
        } else false;
        if (on_type) continue;
        var n: u32 = 0;
        for (sig.params) |p| n += types.count(p.type, x.type);
        if (sig.ret) |r| n += types.count(r, x.type);
        if (n != 1) continue;
        const k = for (sig.params, 0..) |p, k| {
            if (p.type == x.type and !p.own) break k;
        } else continue;
        const p = f.params[k];
        const mode = if (p.isMut()) "mut " else "";
        const what = if (p.isMut()) "`mut` parameter" else "read-only parameter";
        const message = try diags.print("`{s}` is named once, as the type of the {s} `{s}`: a type parameter is for a type that several places share, and one value of any type that implements an interface is what the interface itself is, as a parameter's type", .{ x.name, what, p.name.text });
        // `std::AnyThread` asked beside the constraints, not granted by one of them.
        const granted = for (info.constraints) |c| {
            if (types.typeAt(c).std_ifaces.contains(.any_thread)) break true;
        } else false;
        const threads = info.std_ifaces.contains(.any_thread) and !granted;
        // `std::Error` is the interface when no other constrains it.
        const fix = if (info.is_error and info.constraints.len == 0)
            try diags.print("write the interface as the parameter's type, `{s}: {s}std::Error`, and remove `{s}`", .{ p.name.text, mode, x.name })
        else if (threads and info.constraints.len == 0 and info.std_ifaces.count() == 1)
            try diags.print("write the interface as the parameter's type, `{s}: {s}std::AnyThread`{s}, and remove `{s}`", .{ p.name.text, mode, import_std, x.name })
        else if (threads and info.constraints.len == 1)
            try diags.print("declare an interface that extends both, `interface {s}Anywhere extends {s}, std::AnyThread {{}}`, and write it as the parameter's type, `{s}: {s}{s}Anywhere`", .{ spelledIn(src, types.typeAt(info.constraints[0]).src, types.typeAt(info.constraints[0]).name), spelledIn(src, types.typeAt(info.constraints[0]).src, types.typeAt(info.constraints[0]).name), p.name.text, mode, spelledIn(src, types.typeAt(info.constraints[0]).src, types.typeAt(info.constraints[0]).name) })
        else switch (info.constraints.len) {
            // Constrained by none, it may be any type, which a body can only move, drop and
            // format: every type implements `std::Format`.
            0 => if (info.std_ifaces.count() == 0)
                try diags.print("write `std::Format` as the parameter's type, `{s}: {s}std::Format`{s}, and remove `{s}`: constrained by none, `{s}` may be any type, which a body can only move, drop and format, and every type implements `std::Format`", .{ p.name.text, mode, import_std, x.name, x.name })
            else
                try diags.print("declare an interface with the functions the body needs, and take it as the parameter's type, as in `{s}: {s}Shape` with `interface Shape {{ … }}`", .{ p.name.text, mode }),
            1 => try diags.print("write the interface as the parameter's type, `{s}: {s}{s}`, and remove `{s}`", .{ p.name.text, mode, spelledIn(src, types.typeAt(info.constraints[0]).src, types.typeAt(info.constraints[0]).name), x.name }),
            else => try diags.print("declare an interface that extends each of `{s}`'s constraints, as in `interface Both extends {s}, {s} {{}}`, and write it as the parameter's type, `{s}: {s}Both`", .{ x.name, spelledIn(src, types.typeAt(info.constraints[0]).src, types.typeAt(info.constraints[0]).name), spelledIn(src, types.typeAt(info.constraints[1]).src, types.typeAt(info.constraints[1]).name), p.name.text, mode }),
        };
        try hints.append(diags.arena, .{
            .diagnostic = diags.items.items.len,
            .parameter = k,
            .argument = std.mem.indexOfScalar(Type, sig.type_params, x.type).?,
        });
        try report(diags, src, p.type_name.start, "interface-parameter", message, fix);
    }
    return hints.items;
}

/// Track both typed callback uses and ordinary calls: a callback's concrete
/// parameter is a good declaration fix only when the other uses agree.
pub fn noteCallbackTypes(table: *const Table, uses: []const @import("generics.zig").GenericUse) void {
    for (uses) |use| if (use.callee >= table.written.start) for (table.sigAt(use.callee).single_type_params) |*hint| {
        const t = use.args[hint.argument];
        hint.has_callback = hint.has_callback or use.callback;
        hint.concrete = if ((hint.concrete orelse t) == t) t else .err;
    };
}

pub fn fixCallbackTypeParameters(table: *const Table, diags: *diag.List) !void {
    for (table.localSigs()) |sig| for (sig.single_type_params) |hint| {
        const t = hint.concrete orelse continue;
        if (!hint.has_callback) continue;
        const p = sig.params[hint.parameter];
        const generic = try table.typeName(diags.arena, sig.type_params[hint.argument], sig.src);
        const d = &diags.items.items[hint.diagnostic];
        std.debug.assert(std.mem.eql(u8, d.name, "interface-parameter"));
        const what = if (p.mut) "`mut` parameter" else "read-only parameter";
        if (t == .err or table.list.isOpen(t)) {
            d.message = try diags.print("`{s}` is named once, as the type of the {s} `{s}`; no single concrete parameter type fits all uses of this callback", .{ generic, what, p.name });
            d.fix = try diags.print("{s}; pass a separate wrapper with the exact function type at each callback use, and have it call this function", .{d.fix.?});
            continue;
        }
        const typ = try table.typeName(diags.arena, t, sig.src);
        d.message = try diags.print("`{s}` is named once, as the type of the {s} `{s}`; this function is used as a callback whose parameter must be `{s}`", .{ generic, what, p.name, typ });
        d.fix = try diags.print("write `{s}: {s}{s}` to match the callback type, and remove the type parameter `{s}`", .{ p.name, if (p.mut) "mut " else "", typ, generic });
    };
}

/// The fix that has test `t` take the `io` the test runner gives it, for a `cpu` too
/// with `cpu`: a test derives it from its `io` (design/concurrency.md, Task blocks).
pub fn testHeader(diags: *diag.List, t: ast.Test, cpu: bool) ![]const u8 {
    const panics = if (t.panics) |x| try diags.print(" panics {s}", .{x.written}) else "";
    return if (cpu)
        diags.print("write `test \"{s}\" (io: std::Io){s} {{`, and derive `let cpu = io.cpu()` in the body", .{ t.name, panics })
    else
        diags.print("write `test \"{s}\" (sim: testing::World){s} {{` for a simulated world, or `(io: std::Io)` for the real OS", .{ t.name, panics });
}

/// The type of the parameter of test `t`, as the test runner gives it: `std::Io` or
/// `testing::World`, `err` after an error, which is reported, or null when it has
/// none.
fn testParam(diags: *diag.List, resolver: *Resolver, src: *const diag.Source, is_test_file: bool, t: ast.Test) !?Type {
    if (t.params.len == 0) return null;
    // A test derives `cpu`; only its `io` comes from the test runner.
    const cpu = for (t.params) |p| {
        if (std.mem.eql(u8, p.name.text, "cpu") or (std.mem.eql(u8, p.type_name.text, "std::Scheduler") or std.mem.eql(u8, p.type_name.text, "std::Cpu"))) break true;
    } else false;
    const fix = if (cpu)
        try testHeader(diags, t, true)
    else
        try diags.print("{s}; or take no parameter and make what the test needs in its body", .{try testHeader(diags, t, false)});
    if (t.params.len > 1) {
        try report(diags, src, t.params[1].name.start, "test-parameter", "a test takes one parameter at most, `sim: testing::World` or `io: std::Io`, which the test runner passes", fix);
        return .err;
    }
    const p = t.params[0];
    const ty = try resolver.resolve(src, is_test_file, p.type_name, null, .param);
    if (ty == .err) return .err;
    // `_: std::Io` would silence `unused-parameter` on a test that never reads it.
    const name: ?[]const u8 = if (resolver.types.isIo(ty)) "io" else if (resolver.types.isTestingWorld(ty)) "sim" else null;
    if (name == null or p.mode != null or !std.mem.eql(u8, p.name.text, name.?)) {
        try report(diags, src, p.type_name.start, "test-parameter", try diags.print("a test's parameter is `sim: testing::World` or `io: std::Io`, which the test runner passes, and this one is `{f}`", .{p}), fix);
        return .err;
    }
    return ty;
}

/// The message for a capability taken with `mut`, or `own`, named `name` (empty for a
/// function type's parameter).
pub fn capabilityMode(diags: *diag.List, name: []const u8, mut: bool) ![]const u8 {
    const what = if (name.len > 0) try diags.print("`{s}` is", .{name}) else "this one is";
    return if (mut)
        diags.print("a capability is taken read-only, and {s} taken with `mut`: its own value never changes, and what a call changes through it is the world outside the program", .{what})
    else
        diags.print("a capability is taken read-only, and {s} taken with `own`: it is borrowed for the call, and nothing keeps one", .{what});
}

/// Reports the first parameter of `f` out of the order every function takes them in:
/// ordinary parameters, then the capability (design/effects.md, Effects).
/// The value a function is declared on stays first. `params` are its resolved parameters;
/// one whose type has had an error is placed by its name.
fn paramOrder(arena: Allocator, diags: *diag.List, types: *const Types, src: *const diag.Source, f: ast.Fn, params: []const Signature.Param) !void {
    const first: usize = if (f.on_value) 1 else 0;
    const ranks = try arena.alloc(u8, f.params.len);
    for (f.params, params, ranks) |p, sp, *r| {
        const cap: ?Capability = if (sp.type == .err)
            (if (ast.capabilityWord(p.name.text)) |w| std.meta.stringToEnum(Capability, w) else null)
        else
            types.capability(sp.type);
        r.* = @intFromBool(cap != null);
    }
    var highest: u8 = 0;
    const out = for (f.params[first..], ranks[first..], first..) |_, r, k| {
        if (r < highest) break k;
        highest = r;
    } else return;
    // Stable: each kind keeps its order.
    var sorted: std.ArrayList(ast.Param) = .empty;
    if (f.on_value) try sorted.append(arena, f.params[0]);
    for (0..2) |rank| for (f.params[first..], ranks[first..]) |p, r| if (r == rank) try sorted.append(arena, p);
    var fixed = ast.FnHeader.of(f);
    fixed.params = sorted.items[first..];
    const p = f.params[out];
    const message = try diags.print("`{f}` is an ordinary parameter, after a capability: a function takes its capability last", .{p});
    try report(diags, src, p.name.start, "parameter-order", message, try diags.print("write `{f}`, and each call in that order", .{fixed}));
}

/// Which of `names`, the parameters of a function, each of a type that implements `std::Io`,
/// is the second `std::Io`, the one to report: the first other than the one named `io`, or
/// else the second.
fn secondIo(names: []const []const u8) usize {
    var plain: ?usize = null;
    for (names, 0..) |n, k| if (std.mem.eql(u8, n, "io")) {
        plain = k;
        break;
    };
    const keep = plain orelse 0;
    for (0..names.len) |k| if (k != keep) return k;
    unreachable;
}

/// The message for `param`, a second parameter of a type that implements `std::Io`.
pub fn secondIoMessage(diags: *diag.List, param: []const u8) ![]const u8 {
    return diags.print("`{s}` is a second `std::Io`: a function takes one, the world, and what its caller decides about part of its waits arrives as a `std::Stop` or a `std::Duration`, by which the function narrows its `io` where the wait is", .{param});
}

/// The name for the `std::Stop` that replaces `name`, a second `io`: `io_shutdown` gives
/// `shutdown`, and a name with nothing after `io_` gives `stop`.
fn stopName(name: []const u8) []const u8 {
    if (std.mem.startsWith(u8, name, "io_") and name.len > 3 and !std.mem.eql(u8, name, "io_stop")) return name[3..];
    return "stop";
}

/// Reports a second parameter of `f` of a type that implements `std::Io`: a function takes
/// one `io` (design/effects.md, Effects). The fix takes a `std::Stop` in its
/// place, among the ordinary parameters, and names the `std::Duration` beside it.
fn oneIo(arena: Allocator, diags: *diag.List, types: *const Types, src: *const diag.Source, f: ast.Fn, params: []const Signature.Param) !void {
    var io: ?usize = null;
    var cpu: ?usize = null;
    for (params, 0..) |p, k| switch (types.capability(p.type) orelse continue) {
        .io => if (io == null) {
            io = k;
        },
        .cpu => if (cpu) |first| {
            if (io == null) try report(diags, src, f.params[k].name.start, "second-capability", "a function takes at most one capability, and this is a second `std::Cpu`", try diags.print("keep `{s}` and take a `std::Stop` before it; narrow with `{s}.until(stop)` where needed", .{ params[first].name, params[first].name }));
        } else {
            cpu = k;
        },
        .capability => {},
    };
    if (io != null and cpu != null) {
        const i = io.?;
        const k = cpu.?;
        const io_name = if (ast.capabilityWord(params[i].name) != null) params[i].name else "io";
        const cpu_name = if (ast.capabilityWord(params[k].name) != null) params[k].name else "cpu";
        return report(diags, src, f.params[k].name.start, "second-capability", "a function takes at most one capability: `std::Io` or `std::Cpu`, not both", try diags.print("take only `{s}: {s}`, last, and derive `let {s} = {s}.cpu()` in the body", .{ io_name, f.params[i].type_name.text, cpu_name, io_name }));
    }
    const first: usize = if (f.on_value) 1 else 0;
    var ios: std.ArrayList(usize) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    for (params[first..], first..) |p, k| if (p.type != .err and types.capability(p.type) == .io) {
        try ios.append(arena, k);
        try names.append(arena, p.name);
    };
    if (ios.items.len < 2) return;
    const k = ios.items[secondIo(names.items)];
    const p = f.params[k];
    const stop = stopName(p.name.text);
    // The header with `stop: std::Stop` last among the ordinary parameters, in its place.
    var fixed: std.ArrayList(ast.Param) = .empty;
    var placed = false;
    for (f.params[first..], params[first..], first..) |q, sp, n| {
        if (n == k) continue;
        if (!placed and sp.type != .err and types.capability(sp.type) != null) {
            try fixed.append(arena, .{ .name = .{ .text = stop, .start = 0 }, .mode = null, .type_name = .{ .text = "std::Stop", .start = 0 } });
            placed = true;
        }
        try fixed.append(arena, q);
    }
    if (!placed) try fixed.append(arena, .{ .name = .{ .text = stop, .start = 0 }, .mode = null, .type_name = .{ .text = "std::Stop", .start = 0 } });
    var header = ast.FnHeader.of(f);
    header.params = fixed.items;
    try report(diags, src, p.name.start, "second-io", try secondIoMessage(diags, try diags.print("{f}", .{p})), try diags.print("take a `std::Stop` in its place, before the capabilities, `{f}`, and narrow `io` where a wait ends at it, `io.until({s})`; for a time limit, take `limit: std::Duration` and pass `io.within(limit)`; a function that needs two worlds is two functions", .{ header, stop }));
}

/// Whether a return type is C's `int`, alone or before `!`.
fn isIntRet(text: []const u8) bool {
    return std.mem.eql(u8, if (topBang(text)) |k| text[0..k] else text, "int");
}

/// `f`, whose return type is `int` or `int!E`, with no return type, or `u8!E`, whose
/// signature then resolves that much. `u8!` is as long as `int`'s last two bytes and its
/// `!`, so `E` is where the source has it, for the resolver's reports.
fn intRetAsU8(arena: Allocator, f: ast.Fn) !ast.Fn {
    var g = f;
    const r = f.ret.?;
    g.ret = if (topBang(r.text)) |k| .{ .text = try std.fmt.allocPrint(arena, "u8!{s}", .{r.text[k + 1 ..]}), .start = r.start + @as(u32, @intCast(k)) - 2 } else null;
    return g;
}

/// The rules for `fn main`, where a program starts (design/effects.md, Effects): in a file
/// that isn't a test file, with no type parameters, `args: []String` and `io: std::Io` its
/// parameters, each only when it reads it, in that order, and nothing, a `u8`, `!E` or
/// `u8!E` returned. `sig` is its signature, whose types have had their errors.
fn checkMain(diags: *diag.List, types: *const Types, src: *const diag.Source, is_test_file: bool, f: ast.Fn, sig: Signature) !void {
    if (is_test_file) {
        const base = if (std.mem.lastIndexOfScalar(u8, src.name, '/')) |k| k + 1 else 0;
        const stem = src.name[0..std.mem.indexOfPos(u8, src.name, base, ".test.").?];
        try report(diags, src, f.name.start, "main-place", "`main` starts a program, and a test file is built only for its tests", try diags.print("move `main` to `{s}.kova`, or to another file of the module that isn't a test file", .{stem}));
        return;
    }
    // The return type the fix keeps: `main`'s own when it is one `main` may have.
    const ret: ?Type = if (sig.ret) |r| r else null;
    // C's `int main`, whose `int` is left unresolved (see `collect`): the fix writes `u8` for it.
    const int_ret = f.ret != null and isIntRet(f.ret.?.text);
    const ret_ok = if (int_ret) false else if (ret) |r| r == .err or r == .u8 or (r.isUnion() and (r.unionValue() == .void or r.unionValue() == .u8)) else true;
    const ret_text = if (ret_ok) (if (f.ret) |r| try diags.print(" {s}", .{r.text}) else "") else if (int_ret) try diags.print(" u8{s}", .{f.ret.?.text["int".len..]}) else if (ret.?.isUnion()) try diags.print(" u8!{s}", .{spelledIn(src, types.typeAt(ret.?.unionError().namedIndex().?).src, types.typeAt(ret.?.unionError().namedIndex().?).name)}) else " u8";
    // What each parameter is meant to be, by its type or its name: the command line, as
    // Go's `os.Args` and C's `argv` are, or a capability; null for none.
    const Meant = enum { args, io, cpu };
    var meant: [3]?usize = .{ null, null, null };
    var neither: ?usize = null;
    // C's `argc` beside `argv`: the slice is the command line.
    const a_slice = for (f.params) |p| {
        if (std.mem.startsWith(u8, p.type_name.text, "[]")) break true;
    } else false;
    for (f.params, sig.params, 0..) |p, sp, k| {
        const m: ?Meant = if (types.isIo(sp.type) or std.mem.eql(u8, p.name.text, "io"))
            .io
        else if (types.capability(sp.type) == .cpu or std.mem.eql(u8, p.name.text, "cpu") or std.mem.eql(u8, p.type_name.text, "std::Scheduler"))
            .cpu
        else if (std.mem.startsWith(u8, p.type_name.text, "[]") or (!a_slice and std.mem.startsWith(u8, p.name.text, "arg")))
            .args
        else
            null;
        if (m == null or meant[@backingInt(m.?)] != null) {
            // One whose type has had an error is left out of the fix with no error of its own.
            if (neither == null and sp.type != .err) neither = k;
            continue;
        }
        meant[@backingInt(m.?)] = k;
    }
    var params: std.ArrayList(u8) = .empty;
    if (meant[0] != null) try params.appendSlice(diags.arena, "args: []String");
    if (meant[1] != null or meant[2] != null) try params.print(diags.arena, "{s}io: std::Io", .{if (meant[0] != null) ", " else ""});
    const header = try diags.print("fn main({s}){s}", .{ params.items, ret_text });
    const forms = "`main` takes `args: []String`, the command line, and `io: std::Io`, the world outside the program, each only when it reads it";
    if (f.type_params.len > 0) {
        try report(diags, src, f.type_params[0].name.start, "main-signature", "`main` takes no type parameters: start-up calls it, and gives it none", try diags.print("write `{s}`", .{header}));
    } else if (neither) |k| {
        const p = f.params[k];
        try report(diags, src, p.name.start, "main-signature", try diags.print("{s}, and `{f}` is none of them", .{ forms, p }), try diags.print("write `{s}`", .{header}));
    } else if (if (meant[0]) |k| !std.mem.eql(u8, f.params[k].name.text, "args") or f.params[k].mode != null or (sig.params[k].type != .err and !types.isStrings(sig.params[k].type)) else false) {
        const k = meant[0].?;
        try report(diags, src, f.params[k].name.start, "main-signature", try diags.print("the command line is `args: []String`, the program's name first, and this is `{f}`", .{f.params[k]}), try diags.print("write `{s}`", .{header}));
    } else if (if (meant[1]) |j| !std.mem.eql(u8, f.params[j].name.text, "io") or (sig.params[j].type != .err and !types.isIo(sig.params[j].type)) else false) {
        // A mode on `io` is `capability-mode`, from its signature. `_: std::Io` would
        // silence `unused-parameter`, so a second form would be clean.
        const j = meant[1].?;
        try report(diags, src, f.params[j].name.start, "main-signature", try diags.print("the world outside the program is `io: std::Io`, and this is `{f}`", .{f.params[j]}), try diags.print("write `{s}`", .{header}));
    } else if (meant[2]) |j| {
        try report(diags, src, f.params[j].name.start, "main-signature", "start-up gives `main` an `io`, not a `cpu`", try diags.print("write `{s}` and derive `let cpu = io.cpu()` in the body", .{header}));
    } else if (meant[0] != null and meant[1] != null and meant[1].? < meant[0].?) {
        try report(diags, src, f.params[meant[1].?].name.start, "main-signature", "`main` takes `args` before `io`, as every function takes its ordinary parameters before its capability", try diags.print("write `{s}`", .{header}));
    }
    if (ret_ok) return;
    if (int_ret) return report(diags, src, f.ret.?.start, "main-result", "there is no type `int`: `main` returns its exit status as a `u8`, from 0 to 255", try diags.print("write `{s}`", .{header}));
    const r = ret.?;
    const shown = try typeNameIn(diags.arena, types.typeSlice(), r, src);
    const at = f.ret.?.start;
    if (r.isUnion()) {
        try report(diags, src, at, "main-result", try diags.print("`main` returns its exit status as a `u8`, so a value beside an error is a `u8`, and `{s}` holds {f}", .{ shown, diag.an(try typeNameIn(diags.arena, types.typeSlice(), r.unionValue(), src)) }), try diags.print("write `{s}`", .{header}));
    } else if (r.isInt()) {
        try report(diags, src, at, "main-result", try diags.print("`main` returns its exit status as a `u8`, from 0 to 255, and `{s}` is {s}", .{ shown, if (r.isSigned()) "signed" else "wider" }), try diags.print("write `{s}`", .{header}));
    } else {
        try report(diags, src, at, "main-result", try diags.print("`main` returns nothing, its exit status as a `u8`, or an error, as `!E` or `u8!E`, and `{s}` is none of them", .{shown}), try diags.print("write `fn main({s})`, which ends with status 0; or `{s}`, to give the status", .{ params.items, header }));
    }
}

/// The fix of a name declared in `a` and again in `b`, or `default`: two files whose names
/// end in different targets' words, as `backend_linux.kova` and `backend_macos.kova`, are
/// both for every target (`targets.duplicateFix`).
fn duplicateFix(diags: *diag.List, a: *const diag.Source, b: *const diag.Source, default: []const u8) ![]const u8 {
    if (a == b) return default;
    return try targets.duplicateFix(diags.arena, a.name, b.name) orelse default;
}

pub fn isTestFile(src: *const diag.Source) bool {
    return targets.isTest(src.name);
}

/// Only number types and numeric aliases can be called to convert a value. Let
/// replay check the operand and range once the target is known to support conversion.
pub fn checkCastTargets(table: *const Table, units: []const Unit, files: []const FileScope, diags: *diag.List, parsed: usize) !void {
    for (units, files) |unit, file| for (unit.file.cast_targets) |cast| {
        if (Type.fromName(cast.text)) |t| if (t.isNumber()) continue;
        const info = if (table.findType(&file, cast.text)) |i| table.typeAt(i) else null;
        if (info) |t| if (t.alias) |a| {
            if (a.target.isNumber()) continue;
        };
        const at = unit.src.lineCol(cast.start);
        for (diags.items.items[0..parsed]) |*d| {
            if (d.line != at.line or d.col != at.col or !std.mem.eql(u8, d.file, unit.src.name)) continue;
            const dotted = std.mem.eql(u8, d.name, "module-dot");
            if (!dotted and !std.mem.eql(u8, d.name, "c-habit")) continue;
            const nominal_struct = if (info) |t| t.alias == null and t.iface == null and !t.isEnum() else false;
            d.fix = if (nominal_struct)
                try diags.print("make a `{s}` with a struct literal or a function on the type", .{cast.text})
            else
                try diags.print("give a value of `{s}` instead of casting with `as`", .{cast.text});
            const why = "`as` does not convert a value to this type";
            d.message = if (dotted) diag.module_dot_type ++ "; " ++ why else why;
            d.edit = &.{};
            break;
        }
    };
}

/// An edit renames a private struct, in each file of its module, when its other occurrences
/// are all known type references. An ambiguous use, or an occupied new name, leaves advice.
fn structRename(diags: *diag.List, units: []const Unit, unit: Unit, name: ast.Name) ![]const diag.Piece {
    if (unit.src.in_std or ofDep(unit.src) or unit.src.partial_module) return &.{};
    const renamed = try ast.toTypeName(diags.arena, name.text);
    if (isBuiltinName(renamed) or isPointerName(renamed) or std.mem.eql(u8, renamed, "Self")) return &.{};
    var edits: std.ArrayList(diag.Piece) = .empty;
    for (units) |other| {
        if (!sameModule(other.src, unit.src)) continue;
        if (nextWord(other.src.text, renamed, 0) != null) return &.{};
        // Two simultaneous renames must not pick the same new name.
        for (other.file.decls) |decl| {
            if (decl != .@"struct") continue;
            const n = decl.@"struct".name;
            if (other.src == unit.src and n.start == name.start) continue;
            if (ast.isConstantName(n.text) and std.mem.eql(u8, try ast.toTypeName(diags.arena, n.text), renamed)) return &.{};
        }
        const file = if (other.src == unit.src) null else other.src.name;
        var from: usize = 0;
        while (nextWord(other.src.text, name.text, from)) |at| {
            const declared = other.src == unit.src and at == name.start;
            if (!declared and std.mem.indexOfScalar(u32, other.file.constant_shaped_types, @intCast(at)) == null) return &.{};
            from = at + name.text.len;
            try edits.append(diags.arena, .{ .start = @intCast(at), .end = @intCast(from), .text = renamed, .file = file });
        }
    }
    return edits.items;
}

fn nextWord(text: []const u8, name: []const u8, from: usize) ?usize {
    var i = from;
    while (std.mem.indexOfPos(u8, text, i, name)) |at| {
        i = at + name.len;
        if (at > 0 and (std.ascii.isAlphanumeric(text[at - 1]) or text[at - 1] == '_')) continue;
        if (i == text.len or !(std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) return at;
    }
    return null;
}

/// The rules for the name of a type or a variant (`what`): capitalised, with no two
/// capitals in a row and no `_`.
pub fn checkTypeName(diags: *diag.List, src: *const diag.Source, name: ast.Name, what: []const u8) !void {
    return reportTypeName(diags, src, name, what, null);
}

fn reportTypeName(diags: *diag.List, src: *const diag.Source, name: ast.Name, what: []const u8, rename: ?[]const diag.Piece) !void {
    if (ast.isTypeName(name.text)) return;
    // This exception only applies to `std::ptr::CString`.
    if (src.in_std and std.mem.eql(u8, src.module, "std::ptr") and std.mem.eql(u8, name.text, "CString")) return;
    const message = if (std.mem.indexOfScalar(u8, name.text, '_') != null and std.ascii.isUpper(name.text[0]))
        try diags.print("the name of {s} {s} has no `_`, and `{s}` has one", .{ diag.article(what), what, name.text })
    else
        try diags.print("the name of {s} {s} is capitalised, with no two capitals in a row, and `{s}` is not", .{ diag.article(what), what, name.text });
    const edit = rename orelse &.{};
    const renamed = if (edit.len > 0) edit[0].text else try ast.toTypeName(diags.arena, name.text);
    const fix = try diags.print("rename it `{s}`{s}", .{ renamed, if (rename != null and edit.len != 1) ", and each use of it" else "" });
    try diags.addEdit(src, name.start, "naming", message, fix, edit);
    if (edit.len > 0) diags.items.items[diags.items.items.len - 1].verify_edit = .compile;
}

/// Reports a type of a module, or a type parameter (`what`), named as a built-in container,
/// `name`: a bare `Map` is the built-in map in every module.
pub fn builtinName(diags: *diag.List, src: *const diag.Source, pkg: ?*const @import("tables.zig").Package, name: ast.Name, what: []const u8) !void {
    const param = std.mem.eql(u8, what, "type parameter");
    const example = if (param) name.text[0..1] else if (std.mem.eql(u8, name.text, "String")) "FastString" else if (std.mem.eql(u8, name.text, "List")) "TaskList" else if (std.mem.eql(u8, name.text, "Map")) "TileMap" else if (std.mem.eql(u8, name.text, "Set")) "TagSet" else if (std.mem.eql(u8, name.text, "Ptr")) "NodeRef" else "Opaque";
    const kind = if (isPointerName(name.text)) "raw pointer type" else "container";
    const rename = if (param) try diags.print("another name, as `{s}`", .{example}) else try diags.print("a name that says how it differs from the built-in `{s}`, as `{s}`", .{ name.text, example });
    // A dependency's code is its author's.
    const fix = if (ofDep(src)) try diags.print("`{s}` is a dependency, whose code is its author's: depend on a version of `{s}` that gives it {s}", .{ pkg.?.name, pkg.?.name, rename }) else try diags.print("{s} {s}", .{ if (param) "give it" else "rename it:", rename });
    try report(diags, src, name.start, "builtin-name", try diags.print("`{s}` is the name of a built-in {s}, so no {s}{s} takes it: a bare `{s}` is the built-in one in every file", .{ name.text, kind, what, if (param) "" else " of a module", name.text }), fix);
}

/// The rules for the variants of an enum: there is one at least, each is named as a type
/// is, and no two have one name. Returns them, without their fields.
fn checkVariants(arena: Allocator, diags: *diag.List, src: *const diag.Source, e: ast.Enum) ![]TypeInfo.Variant {
    if (e.variants.len == 0) {
        try report(diags, src, e.name.start, "empty-enum", try diags.print("`{s}` has no variants, and an enum has one at least", .{e.name.text}), "list its variants between the braces, one to a line, each followed by `,`");
    }
    const out = try arena.alloc(TypeInfo.Variant, e.variants.len);
    for (e.variants, out, 0..) |v, *o, k| {
        try checkTypeName(diags, src, v.name, "variant");
        for (e.variants[0..k]) |prev| {
            if (std.mem.eql(u8, prev.name.text, v.name.text)) {
                try report(diags, src, v.name.start, "duplicate-variant", try diags.print("`{s}` already has a variant `{s}`, on line {d}", .{ e.name.text, v.name.text, src.lineCol(prev.name.start).line }), "rename one of them, or remove one");
                break;
            }
        }
        o.* = .{ .name = v.name, .tuple = v.tuple };
    }
    return out;
}

/// The rules for the name of a field: not the name of a type, and lowercase `snake_case`.
pub fn checkFieldName(diags: *diag.List, src: *const diag.Source, name: ast.Name) !void {
    const text = name.text;
    if (std.mem.eql(u8, text, "error")) {
        try report(diags, src, name.start, "reserved-name", "a field can't be named `error`: `x.error` is the error of a value or an error, `T!E`, and reads one way", "rename it `cause`");
    } else if (Type.fromName(text) != null) {
        try report(diags, src, name.start, "reserved-name", try diags.print("`{s}` is a type, so it can't name a field", .{text}), "choose another name");
    } else if (!ast.isSnakeCase(text)) {
        try report(diags, src, name.start, "naming", try diags.print("the name of a field is lowercase `snake_case`, and `{s}` is not", .{text}), try diags.print("rename it `{s}`", .{try ast.toSnakeCase(diags.arena, text)}));
    }
}

/// The rule for the name of a declared constant: `SCREAMING_SNAKE_CASE`, with two capitals in
/// a row or a `_`, so it is never shaped as a type's, as `T` and `V2` are (design/modules.md, Names, calls and modules).
pub fn checkConstName(diags: *diag.List, src: *const diag.Source, name: ast.Name) !void {
    if (ast.isConstantName(name.text)) return;
    const renamed = try ast.toConstantName(diags.arena, name.text);
    if (ast.isConstantName(renamed)) {
        return report(diags, src, name.start, "naming", try diags.print("the name of a constant is in capitals, with `_` between its words (`SCREAMING_SNAKE_CASE`), and `{s}` is not", .{name.text}), try diags.print("rename it `{s}`, and each use of it", .{renamed}));
    }
    // `T`, `V2` or `t`: a capital alone, or with digits, is a type's name.
    try report(diags, src, name.start, "naming", try diags.print("the name of a constant has two capitals in a row or a `_`, and `{s}` has neither: a capital alone, or with digits, is spelled as a type's name is, after which `<` starts type arguments", .{name.text}), try diags.print("rename it, and each use of it, after what it holds, as `MAX_{s}` or `{s}_COUNT`", .{ renamed, renamed }));
}

/// The rules for the name of a function, parameter or local: not the name of a type,
/// lowercase `snake_case`, and not a name reserved for capability values.
pub fn checkName(diags: *diag.List, src: *const diag.Source, name: ast.Name, what: []const u8) !void {
    const text = name.text;
    if (Type.fromName(text) != null) {
        try report(diags, src, name.start, "reserved-name", try diags.print("`{s}` is a type, so it can't name {s} {s}", .{ text, diag.article(what), what }), "choose another name");
    } else if (!ast.isSnakeCase(text)) {
        try report(diags, src, name.start, "naming", try diags.print("the name of {s} {s} is lowercase `snake_case`, and `{s}` is not", .{ diag.article(what), what, text }), try diags.print("rename it `{s}`", .{try ast.toSnakeCase(diags.arena, text)}));
    } else if (ast.capabilityWord(text)) |cap| {
        const marks = try diags.print("a name that is `{s}` or starts with `{s}_` marks a capability value", .{ cap, cap });
        const rest = std.mem.trimStart(u8, text[cap.len..], "_");
        const fix = if (rest.len > 0)
            try diags.print("{s}; drop the word or move it, as in `{s}` → `{s}`", .{ marks, text, rest })
        else
            try diags.print("{s}; name the {s} after what it {s}", .{ marks, what, if (std.mem.eql(u8, what, "function")) "does" else "holds" });
        try report(diags, src, name.start, "reserved-name", try diags.print("`{s}` is reserved for a capability value, so it can't name {s} {s}", .{ text, diag.article(what), what }), fix);
    }
}

pub fn signature(arena: Allocator, diags: *diag.List, resolver: *Resolver, src: *const diag.Source, is_test_file: bool, f: ast.Fn, attached: ?Attached, scope: []const Scoped) !Signature {
    if (f.iterator) try @import("iterators.zig").declaration(diags, src, f);
    const owner: ?u32 = if (attached) |a| a.decl else null;
    const params = try arena.alloc(Signature.Param, f.params.len);
    for (f.params, params, 0..) |p, *sp, k| {
        // The type of the value a function is declared on has had its check, and its error.
        // Go's `a, b int`, read as `a: int, b: int`: one type written, read once. Not a
        // parameter the parser adds at the same place, as `out_len: usize` after an exported
        // `out: ?mut []u8`, whose type is another.
        const shared = k > 0 and !(k == 1 and f.on_value) and f.params[k - 1].type_name.start == p.type_name.start and std.mem.eql(u8, f.params[k - 1].type_name.text, p.type_name.text);
        const t = if (k == 0 and f.on_value)
            if (attached) |a| a.type else Type.fromName(p.type_name.text) orelse .err
        else if (shared)
            params[k - 1].type
        else
            try resolver.resolve(src, is_test_file, if (f.operator != null and std.mem.indexOf(u8, p.type_name.text, ": ") != null)
                .{ .start = p.type_name.start, .text = try ast.withoutTypeConstraints(arena, p.type_name.text) }
            else
                p.type_name, null, .param);
        try resolver.types.bindTypeSpelling(src, p.type_name, p.name.start);
        sp.* = .{ .name = p.name.text, .type = t, .mut = p.isMut(), .start = p.name.start };
        if (f.operator != null) {
            sp.mut = false;
            continue;
        }
        // A capability's own value never changes: what I/O changes is the world outside it
        // (design/effects.md, Effects). The capability is borrowed only for the call.
        if (p.mode) |m| if (!(k == 0 and f.on_value) and resolver.types.capability(t) != null) {
            try report(diags, src, m.start, "capability-mode", try capabilityMode(diags, p.name.text, m.kind == .mut), try diags.print("write `{s}: {s}`", .{ p.name.text, p.type_name.text }));
            sp.mut = false;
            continue;
        };
        if (resolver.types.ifaceIn(t)) |i| if (!(k == 0 and f.on_value)) {
            const iface = spelledIn(src, resolver.types.typeAt(i).src, resolver.types.typeAt(i).name);
            const own = if (p.mode) |m| m.kind == .own else false;
            if (own) {
                try report(diags, src, p.mode.?.start, "not-built", try diags.print("an owned interface value, `{s}: own {s}`, is not built yet: an interface value is a borrow of a value that implements `{s}`", .{ p.name.text, p.type_name.text, iface }), try diags.print("take it read-only, `{s}: {s}`, or `mut`; to take any implementing value with `own`, take a type parameter: `{s}` after the function's name and `{s}: own W`", .{ p.name.text, p.type_name.text, try anyOf(diags, iface), p.name.text }));
                sp.type = .err;
                continue;
            }
            if (t != Type.ofNamed(i)) {
                try report(diags, src, p.type_name.start, "interface-place", try diags.print("a parameter can't be {f}: an interface is the whole of a parameter's type, a borrow of a value that implements `{s}`", .{ diag.an(p.type_name.text), iface }), try diags.print("take a type parameter in its place: `{s}` after the function's name, and `W` for `{s}` in `{s}`", .{ try anyOf(diags, iface), iface, p.type_name.text }));
                sp.type = .err;
                continue;
            }
        };
        if (p.mode) |m| if (m.kind == .own and t != .err) {
            // A borrow of plain data is copied for nothing, so `own` on it would be a
            // second spelling of a copy in the body.
            const copy = try diags.print("{s}_copy", .{p.name.text});
            // `own` on a function type limits it to a declared function, which the body
            // may keep (see `callbackKept`). On a handle of an `export fn`, C gives it
            // up, plain data or not, and its box is freed (design/c-abi.md, Being called from C).
            if (resolver.types.funcOf(t) != null or (f.exported != null and optionalHandle(resolver.types.typeSlice(), t) != null)) {
                sp.own = true;
            } else if (resolver.types.sliceItem(t)) |item| {
                // The items of a concrete plain-data type are copied for nothing, as one is.
                if (resolver.types.primitive(item) or isPlainIn(resolver.types.typeSlice(), item)) {
                    const shown = try typeNameIn(arena, resolver.types.typeSlice(), item, src);
                    try report(diags, src, m.start, "own-plain", try diags.print("`own` means nothing on {f}, whose items are {s}: a borrow of them can be copied for nothing", .{ diag.an(p.type_name.text), if (!resolver.types.primitive(item)) "plain data" else "copied without a word" }), try diags.print("remove it, `{s}: {s}`; to keep the items, copy them in the body: `{s}.clone()` is a `List<{s}>` of them", .{ p.name.text, p.type_name.text, p.name.text, shown }));
                } else sp.own = true;
            } else if (resolver.types.primitive(t)) {
                try report(diags, src, m.start, "own-plain", try diags.print("`own` means nothing on {f}, which is copied without a word", .{diag.an(p.type_name.text)}), try diags.print("remove it, `{s}: {s}`; to change the value in the body, copy it into a `var` there: `var {s}: {s} = {s}`", .{ p.name.text, p.type_name.text, copy, p.type_name.text, p.name.text }));
            } else if (isPlainIn(resolver.types.typeSlice(), t)) {
                try report(diags, src, m.start, "own-plain", try diags.print("`own` means nothing on {f}, which is plain data: a borrow of it can be copied for nothing", .{diag.an(p.type_name.text)}), try diags.print("remove it, `{s}: {s}`; to change the value in the body, copy it into a `var` there: `var {s}: {s} = {s}`", .{ p.name.text, p.type_name.text, copy, p.type_name.text, p.name.text }));
            } else sp.own = true;
        };
    }
    // `main`'s order has its error in `checkMain`.
    if (f.operator == null and !(f.owner == null and !src.in_std and std.mem.eql(u8, f.name.text, "main"))) try paramOrder(arena, diags, resolver.types, src, f, params);
    if (f.operator == null and !src.in_std and !(f.owner == null and std.mem.eql(u8, f.name.text, "main"))) try oneIo(arena, diags, resolver.types, src, f, params);
    // A declaration on a value is written as its call is: with `->` on a `mut` value, and
    // with `.` on any other.
    var shape_error = false;
    if (f.on_value and f.arrow != f.params[0].isMut()) {
        shape_error = true;
        const value = f.params[0];
        var both = ast.FnHeader.of(f);
        both.value.?.mode = .{ .kind = .mut, .start = 0 };
        both.elide = true;
        both.ret = null;
        if (f.arrow and value.mode != null and value.mode.?.kind == .own) {
            var dot = both;
            dot.value.?.mode = value.mode;
            try report(diags, src, f.sep_start, "arrow-declaration", try diags.print("`->` marks a function that may change the value it is declared on, which it borrows with `->`, and `{s}` is taken with `own`: the caller gives it away", .{value.name.text}), try diags.print("declare it with a dot: `{f}`; or, for the caller to keep `{s}` and see the changes, take it as `mut`: `{f}`", .{ dot, value.name.text, both }));
        } else if (f.arrow) {
            var dot = both;
            dot.value.?.mode = value.mode;
            try report(diags, src, f.sep_start, "arrow-declaration", try diags.print("`->` marks a function that may change the value it is declared on, and `{s}` is taken read-only", .{value.name.text}), try diags.print("take it as `mut`: `{f}`; or, if `{s}` doesn't change it, declare it with a dot: `{f}`", .{ both, f.name.text, dot }));
        } else {
            try report(diags, src, f.sep_start, "arrow-declaration", try diags.print("`{s}` is taken as `mut`, so `{s}` is declared with `->`, as its call is written: `{s}->{s}({s})`", .{ value.name.text, f.name.text, valueName(value.name.text, value.type_name.text), f.name.text, if (f.params.len > 1) "…" else "" }), try diags.print("write `{f}`", .{both}));
        }
    }
    var ret: ?Type = null;
    if (f.ret) |r| {
        if (std.mem.eql(u8, r.text, "void")) {
            var fixed = ast.FnHeader.of(f);
            fixed.ret = null;
            fixed.elide = true;
            // C's and Zig's `void`: the edit removes it, with the space before it.
            const from = if (r.start > 0 and src.text[r.start - 1] == ' ') r.start - 1 else r.start;
            try diags.addEdit(src, r.start, "void-return", "there is no `void`: a function that returns nothing has no return type, and one that may fail writes the error type alone, as `!ParseError`", try diags.print("leave the return type out: `{f}{s}`", .{ fixed, if (resolver.in_interface != null) "" else " {" }), try diags.arena.dupe(diag.Piece, &.{.{ .start = from, .end = r.start + @as(u32, "void".len), .text = "" }}));
            ret = .err;
        } else {
            // A function an interface requires of the type itself names that type `Self` in
            // its result alone, `Self` or `Self!E`.
            // `?mut Self` writes `?Self`: a place, whose error is `placeOf`'s.
            const bare = if (f.place != null and f.place.?.maybe) r.text[1..] else r.text;
            const self_ret = resolver.on_self and (std.mem.eql(u8, bare, "Self") or std.mem.startsWith(u8, bare, "Self!"));
            // Its error side names no `Self`, as `Self!Self` would.
            const error_self = if (self_ret and r.text.len > "Self!".len) selfWord(r.text["Self!".len..]) else null;
            if (error_self) |k| {
                try report(diags, src, r.start + @as(u32, @intCast("Self!".len + k)), "not-built", self_result, "give it an error type of its own, as `E` in `Self!E`");
                ret = .err;
            } else {
                const outer = resolver.scope;
                const self_scope = [_]Scoped{.{ .name = "Self", .type = if (self_ret) try resolver.types.staticSelf(src) else .err }};
                if (self_ret) resolver.scope = &self_scope;
                ret = try resolver.resolve(src, is_test_file, r, null, .ret);
                resolver.scope = outer;
            }
            if (resolver.types.ifaceIn(ret.?)) |i| {
                const iface = spelledIn(src, resolver.types.typeAt(i).src, resolver.types.typeAt(i).name);
                try report(diags, src, r.start, "interface-place", try diags.print("a function can't return {f}: an interface value is a borrow of a value that implements `{s}`, which ends with the call it is passed to", .{ diag.an(r.text), iface }), try diags.print("return the type that implements `{s}`, or a type parameter, as `W` with `{s}` after the function's name", .{ iface, try anyOf(diags, iface) }));
                ret = .err;
            }
        }
    }
    // A function of a type of `std` is named as a caller writes the type, as `List<T>.push`
    // and `std::HandleMap<T>.add`.
    const owner_text = if (f.owner) |o| if (src.in_std) try declaredName(arena, src, o.text) else o.text else null;
    // One of a module of `std`'s source is named as a call writes it, as `testing::expect`,
    // and so is one of a module of the package other than its root, as `text::split`.
    const name = if (f.operator) |op|
        try declared_ops.label(diags, resolver.types, src, op, params)
    else if (f.owner) |o|
        try diags.print("{s}.{s}", .{ try ast.withoutTypeConstraints(arena, try declaredName(arena, src, o.text)), f.name.text })
    else if (!src.root)
        try diags.print("{s}::{s}", .{ lastName(src.module), f.name.text })
    else
        f.name.text;
    // As this file writes it, for its errors.
    const shown = spelledIn(src, src, name);
    // The type before the dot gives its own parameters; the arguments, or the type
    // arguments written after the name, give the rest.
    const type_params = try arena.alloc(Type, scope.len);
    for (scope, type_params) |x, *t| t.* = x.type;
    // A type parameter no parameter holds is named at each call (design/generics.md, Interfaces and generics): see
    // `type_args.zig`.
    // `in` names a parameter the function borrows, which outlives the call: read-only or
    // `mut`, never `own`, which the function drops. With no result the parser has reported it.
    var view: ?u32 = null;
    if (f.view) |v| if (f.ret != null) {
        const found = for (f.params, 0..) |p, k| {
            if (std.mem.eql(u8, p.name.text, v.text)) break k;
        } else null;
        if (found) |k| {
            const p = f.params[k];
            if (p.mode != null and p.mode.?.kind == .own) {
                var fixed = ast.FnHeader.of(f);
                fixed.elide = true;
                fixed.view = null;
                try report(diags, src, v.start, "view-own", try diags.print("`{s}` is taken with `own`, so `{s}` drops it as it returns, and a view of it would outlive it", .{ v.text, shown }), try diags.print("take it read-only, `{s}: {s}`, which the caller keeps; or return an owner: `{f}`", .{ v.text, p.type_name.text, fixed }));
            } else view = @intCast(k);
        } else {
            var list: std.ArrayList(u8) = .empty;
            for (f.params, 0..) |p, k| try list.print(arena, "{s}`in {s}`", .{ if (k == 0) "" else if (k + 1 == f.params.len) " or " else ", ", p.name.text });
            const fix = if (f.params.len == 0)
                try diags.print("a function with no parameters returns an owner: remove `in {s}`", .{v.text})
            else
                try diags.print("name the parameter the result lies in: {s}; or return an owner: remove `in {s}`", .{ list.items, v.text });
            try report(diags, src, v.start, "view-parameter", try diags.print("`{s}` has no parameter `{s}`, and `in` names the parameter a returned view lies in", .{ shown, v.text }), fix);
        }
    };
    const place = try placeOf(diags, src, f, view, shown, resolver.in_interface != null, resolver.on_self);
    // A slice is a view, never an owner: a function returns one only inside a parameter.
    var slice_error = false;
    if (ret) |r| if (f.view == null) if (resolver.types.sliceIn(r)) |of| {
        slice_error = true;
        // A parameter the items can lie in: a list, a slice, or a string's bytes.
        const borrowed = for (f.params, params) |p, sp| {
            const holds = sp.type == .string or resolver.types.listOf(sp.type) != null;
            if (holds and (p.mode == null or p.mode.?.kind != .own)) break p.name.text;
        } else null;
        const owner_fix = try sliceReturnOwner(diags, src, resolver.types, r, of);
        const fix = if (borrowed) |p| blk: {
            var fixed = ast.FnHeader.of(f);
            fixed.elide = true;
            fixed.view = p;
            break :blk try diags.print("name the parameter it lies in: `{f}`; or {s}", .{ fixed, owner_fix });
        } else owner_fix;
        try report(diags, src, f.ret.?.start, "slice-return", try diags.print("`{s}` returns a slice, `{s}`, a view of items another value holds, so it returns one only inside a parameter, which `in` names after the return type", .{ shown, f.ret.?.text }), fix);
    };
    return .{
        .name = name,
        .public = f.public,
        .exported = f.exported != null,
        .view = view,
        .view_error = (f.view != null and view == null) or slice_error or (f.place != null and place == .none),
        .place = place,
        .must_use = src.in_std and hasMark(f.marks, "must_use"),
        .c_call_mark = ast.CCallMark.of(f.marks),
        .short = if (f.operator != null) name else f.name.text,
        .operator = f.operator,
        .owner = owner,
        .owner_type = if (attached) |a| a.type else null,
        .type_params = type_params,
        .owner_type_params = if (attached) |a| a.scope.len else 0,
        .scope = scope,
        .owner_text = owner_text,
        .on_value = f.on_value,
        .shape_error = shape_error,
        .src = src,
        .name_start = f.name.start,
        .line = src.lineCol(f.name.start).line,
        .in_test_file = is_test_file,
        // Iterator parameters have had their errors. Only a twin's receiver stays mutable.
        .params = if (f.iterator) readOnly: {
            for (params) |*sp| {
                sp.mut = false;
                sp.own = false;
            }
            break :readOnly params;
        } else params,
        .ret = if (f.iterator and ret != null and ret.?.isUnion()) ret.?.unionValue() else ret,
        .ret_at = if (f.ret) |r| r.start else null,
        .iterator = f.iterator,
    };
}

const keep_c_inline = "use `#c(thread_bound)` to keep the C work on the caller's thread";

/// A pool thread would borrow or take every input, then hand the result or error back.
/// Like `spawn`, check the types by `std::AnyThread`; the call itself stays synchronous.
fn checkBlocksTransport(diags: *diag.List, types: *const Types, sig: Signature, written: []const ast.Param) !void {
    const shown = ownName(sig);
    for (sig.params, written, 0..) |p, q, i| {
        const at = p.start orelse sig.name_start;
        if (types.isIo(p.type)) {
            try report(diags, sig.src, at, "blocks-io", try diags.print("`{s}` can run on another thread under `#c(blocks)`, so it can't take `{s}: std::Io`", .{ shown, p.name }), keep_c_inline ++ ", or use `std::Io` in the caller and put the C work in a separate `#c(blocks)` function");
            continue;
        }
        const what = if (i == 0 and sig.on_value) "receiver" else "parameter";
        // Export signatures have their own ABI check; `own fn` is not a C parameter.
        if (!sig.exported and p.borrowedCallback(types)) {
            const fix = if (sig.fixed_by) |iface|
                try diags.print(keep_c_inline ++ "; or, if you control `{s}`, make its callback parameter `own` in the interface and its implementations, and pass declared functions at its calls", .{iface})
            else
                try diags.print(keep_c_inline ++ ", or take `{s}: own {s}` and pass a declared function at each call", .{ p.name, q.type_name.text });
            try report(diags, sig.src, at, "blocks-callback", try diags.print("`{s}`'s {s} `{s}` goes to another thread under `#c(blocks)`, but the callback may borrow values tied to the caller's thread", .{ shown, what, p.name }), fix);
        }
        try checkBlocksPart(diags, types, sig.src, at, p.type, try diags.print("`{s}`'s {s} `{s}`", .{ shown, what, p.name }), "goes to another thread");
    }
    const ret = sig.ret orelse return;
    const at = sig.ret_at orelse sig.name_start;
    const union_type = ret.base();
    const value = if (union_type.isUnion()) union_type.unionValue() else ret;
    try checkBlocksPart(diags, types, sig.src, at, value, try diags.print("`{s}`'s result", .{shown}), "comes back to the caller from another thread");
    if (union_type.isUnion()) try checkBlocksPart(diags, types, sig.src, at, union_type.unionError(), try diags.print("`{s}`'s error", .{shown}), "comes back to the caller from another thread");
}

fn checkBlocksPart(diags: *diag.List, types: *const Types, src: *const diag.Source, at: u32, t: Type, what: []const u8, crosses: []const u8) !void {
    const bound = types.threadBound(t) orelse return;
    const fix = if (bound == .pointer)
        "pass or return data instead of a raw pointer, or " ++ keep_c_inline
    else
        try diags.print(keep_c_inline ++ "; or {s}", .{try threadFix(diags, types, bound, src)});
    try report(diags, src, at, "thread-bound", try diags.print("{s}, {f}, {s} under `#c(blocks)`, and needs `std::AnyThread`: {s}", .{ what, diag.an(try typeNameIn(diags.arena, types.typeSlice(), t, src)), crosses, try threadWhy(diags, types, t, bound, src) }), fix);
}

/// What checking one body gives besides its errors and warnings.
pub const BodyResult = struct {
    body: C.Body,
    /// The functions the body calls, by index in the table, once or more each.
    calls: []const u32,
    /// Resolved generic calls and function values, with the type arguments they give.
    generic_uses: []const @import("generics.zig").GenericUse = &.{},
    /// The structs and enums the body refers to, by index in the table, once or more each.
    types: []const u32,
    /// The modules the body names, by index in `Modules`, once or more each.
    names: []const u32,
    /// The constants the body uses, by index in `Consts.list`, once or more each.
    consts: []const u32,
    /// The capabilities the body reads and its function or test doesn't take.
    lacks: std.EnumSet(Capability) = .empty,
    least_authority: ?ast.Name = null,
};

/// A candidate for a struct or enum constant, before checking plainness.
/// This much can be decided even before the fields are resolved.
pub fn aggregateConstType(types: *const Types, t: Type) bool {
    var item = t;
    while (types.arrayOf(item)) |a| item = a.item;
    const i = item.namedIndex() orelse return false;
    const info = types.typeAt(i).*;
    return !info.open and !info.param and !info.pointer and info.iface == null and
        info.func == null and info.c_record == null and info.alias == null and
        !stdTime(info, "std::Duration");
}

fn stdTime(info: TypeInfo, name: []const u8) bool {
    return info.src.in_std and std.mem.eql(u8, info.name, name);
}

const Clock = enum {
    instant,
    timestamp,

    fn of(info: TypeInfo) ?Clock {
        if (stdTime(info, "std::Instant")) return .instant;
        if (stdTime(info, "std::Timestamp")) return .timestamp;
        return null;
    }

    fn name(clock: Clock) []const u8 {
        return switch (clock) {
            .instant => "std::Instant",
            .timestamp => "std::Timestamp",
        };
    }
};

const type_walk = @import("helpers.zig");

fn clockWithin(types: *const Types, t: Type, visited: *type_walk.Visited, path: ?*const type_walk.TypePath) ?Clock {
    const b = t.base();
    if (b.isUnion()) return clockWithin(types, b.unionValue(), visited, path) orelse clockWithin(types, b.unionError(), visited, path);
    const i = b.namedIndex() orelse return null;
    const info = types.typeAt(i).*;
    if (Clock.of(info)) |clock| return clock;
    if (visited.met(i, path)) return null;
    const here: type_walk.TypePath = .{ .index = i, .parent = path };
    if (types.arrayOf(b)) |a| return clockWithin(types, a.item, visited, &here);
    if (!aggregateConstType(types, b) or stdTime(info, "std::Duration")) return null;
    for (info.fields) |f| if (clockWithin(types, f.type, visited, &here)) |clock| return clock;
    for (info.variants orelse &.{}) |v| for (v.fields) |f| {
        if (clockWithin(types, f.type, visited, &here)) |clock| return clock;
    };
    return null;
}

fn clockInConst(diags: *diag.List, types: *const Types, src: *const diag.Source, at: u32, d: ast.Const, t: Type) !bool {
    var visited: type_walk.Visited = .{};
    defer visited.deinit();
    const clock = clockWithin(types, t, &visited, null) orelse return false;
    const written = try typeNameIn(diags.arena, types.typeSlice(), t, src);
    const fix = try constFunctionFix(diags, d, written);
    try report(diags, src, at, "constant-type", try diags.print("a constant can't hold `{s}`: it contains `{s}`, a clock value with no literal", .{ written, clock.name() }), fix);
    return true;
}

/// Made once and passed down, never per use: the value may be costly to make, as a
/// table or a pattern. The type is the one written on the constant, an alias kept; `t`
/// where none is.
pub fn constFunctionFix(diags: *diag.List, d: ast.Const, t: []const u8) ![]const u8 {
    const name = try ast.toSnakeCase(diags.arena, d.name.text);
    const written = if (d.type_name) |w| w.text else t;
    return diags.print("make it once, as `let {s}: {s} = …` in `main` or in a constructor, and pass `{s}` to what needs it", .{ name, written, name });
}

/// Whether `t` is a `List`, a `Map` or a `Set`: a constant's type when its value is the
/// empty one, `.new()`, which allocates nothing.
pub fn isContainer(types: *const Types, t: Type) bool {
    const i = t.namedIndex() orelse return false;
    const info = types.typeAt(i).*;
    if (info.param or !info.src.in_std) return false;
    const name = types.typeAt(info.decl(i)).name;
    return std.mem.eql(u8, name, "List") or std.mem.eql(u8, name, "Map") or std.mem.eql(u8, name, "Set");
}

/// Reports `t` at `at` unless it can hold a constant. The fields of the
/// represented struct or variant have to hold constants in their own right.
pub fn notConstType(diags: *diag.List, types: *const Types, src: *const diag.Source, at: u32, d: ?ast.Const, t: Type) !bool {
    if (isContainer(types, t)) return false;
    var item = t;
    while (types.arrayOf(item)) |a| item = a.item;
    if (item == .err or item.isNumber() or item == .bool or item == .string) return false;
    const info = if (item.namedIndex()) |i| types.typeAt(i).* else null;
    const clock = if (info) |n| Clock.of(n) else null;
    if (info) |n| if (stdTime(n, "std::Duration")) return false;
    if (clock == null and aggregateConstType(types, item) and isPlainIn(types.typeSlice(), item)) return false;
    const written = try typeNameIn(diags.arena, types.typeSlice(), t, src);
    if (item.isOptional()) {
        const non_optional = try typeNameIn(diags.arena, types.typeSlice(), item.base(), src);
        const fix = if (d == null)
            try diags.print("use `{s}` in place of the optional field type, or build the value in a function instead", .{non_optional})
        else
            try diags.print("a constant always has its value: write `{s}`", .{non_optional});
        try report(diags, src, at, "not-built", try diags.print("`{s}` is an optional, and a constant of an optional type is not built yet", .{written}), fix);
    } else if (types.capabilityIn(t)) |cap| {
        // No function returns one.
        try report(diags, src, at, "constant-type", try diags.print("a constant can't hold `{s}`: `{s}` is a capability, which only a parameter or a local holds, and {s}", .{ written, cap.typeName(), cap.source() }), try cap.passFix(diags));
    } else if (clock == .instant) {
        try report(diags, src, at, "constant-type", try diags.print("a constant can't hold `{s}`: a point in time has no literal, and only a clock gives one, `time::monotonic(io)`, when the program runs", .{written}), "read the clock in the function that needs the point, `time::monotonic(io)`; a constant holds a span of time, as `const IDLE: std::Duration = 30s`, and `time::monotonic(io) + IDLE` is a point that far ahead");
    } else if (clock == .timestamp) {
        try report(diags, src, at, "constant-type", try diags.print("a constant can't hold `{s}`: a timestamp has no literal", .{written}), "make it in a function with `std::Timestamp.from_unix_seconds(n)` for its Unix seconds `n`, or read the clock with `time::now(io)`");
    } else {
        try report(diags, src, at, "constant-type", try diags.print("a constant holds a number, a `bool`, a `String`, a `std::Duration`, a plain-data struct or enum, an array of those, or an empty `List`, `Map` or `Set`, and `{s}` is not one", .{written}), if (d) |decl| try constFunctionFix(diags, decl, written) else "write the value it comes to; or make it once, in `main` or in a constructor, and pass it to what needs it");
    }
    return true;
}

/// Works out the value of constant `k`, unless it is worked out already, with the values
/// of the constants it uses first. Errors go to `diags`.
pub fn checkConstant(arena: Allocator, diags: *diag.List, table: *const Table, k: u32) !void {
    const consts = table.consts;
    if (consts.at(k).state != .unchecked) return;
    consts.at(k).state = .checking;
    try consts.stack.append(arena, k);
    defer _ = consts.stack.pop();
    const ct = consts.at(k).*;
    const err_expr = try arena.create(C.Expr);
    err_expr.* = .{ .type = .err, .kind = .{ .bool = false } };
    // A constant's value gives no warnings: it has no locals, and it never leaves.
    var warnings: diag.List = .{ .arena = arena };
    var c: Checker = .{ .arena = arena, .diags = diags, .warnings = &warnings, .src = ct.src, .file = ct.file, .table = table, .sig = null, .err_expr = err_expr };
    const outer_spot = table.list.spot;
    defer table.list.spot = outer_spot;
    table.list.spot = .{ .diags = diags, .src = ct.src, .at = ct.decl.name.start };
    const value = try c.constant(ct.decl, ct.type);
    for (c.types.items) |i| table.type_used[i] = true;
    consts.at(k).value = value;
    consts.at(k).state = .checked;
    // The `c::` name it reads, itself (`c_names.literals` has made it a literal), or
    // through a constant it uses, each checked by now.
    var from: CFromC = .{};
    ast.walk(ct.decl.value, &from);
    consts.at(k).c_from = if (from.name) |n| .{ .name = n } else for (c.consts.items) |j| {
        if (consts.at(j).c_from) |f| break .{ .name = f.name, .through = consts.at(j).decl.name.text };
    } else null;
}

/// Finds the first `c::` number an expression reads, made a literal by `c_names.literals`.
const CFromC = struct {
    name: ?[]const u8 = null,

    pub fn expr(v: *CFromC, e: *const ast.Expr) void {
        if (v.name != null) return;
        switch (e.kind) {
            .int => |n| if (n.c) |from| {
                v.name = from.name;
            },
            .float => |x| if (x.c) |from| {
                v.name = from.name;
            },
            else => e.children(v),
        }
    }
};

/// Pass 2: checks one body, of a function (`sig` and its `params`) or of a test. `end` is
/// where a missing `return` is reported. Errors go to `diags` and warnings to `warnings`.
/// A deferred parse with missing statements returns null, like a body skipped up front.
pub fn checkAndPublishBody(
    arena: Allocator,
    body_scratch: *@import("../scratch_arena.zig"),
    workspace: *@import("type_job.zig").Workspace,
    facts_rows: *@import("facts.zig").Rows,
    diags: *diag.List,
    warnings: *diag.List,
    file: *const FileScope,
    table: *const Table,
    root: @import("../checked.zig").facts.BodyKey.Root,
    sig: ?*const Signature,
    params: []const ast.Param,
    /// The type of a test's parameter, `params[0]`: `std::Io`, or `err` after an error.
    test_io: ?Type,
    stmts: []const ast.Stmt,
    end: u32,
    /// Where the function or the test starts, its header included.
    start: u32,
    /// The body's `}`.
    close: u32,
    pending: ?*ast.Fn.Pending,
    /// Where a fix changes the body's header (see `Checker.header`).
    header: Checker.Header,
) !?BodyResult {
    // Reuse backing for ordinary bodies without retaining an outlier's working set.
    defer body_scratch.reset(1024 * 1024);
    const scratch = body_scratch.allocator();
    const hashes = @import("../result_hashes.zig");
    // Why a body with a summary store isn't looked up, for the receipt.
    var refused: []const u8 = "";
    const cache = if (hashes.active) |state| eligible: {
        const db = state.cache orelse break :eligible null;
        // Only images key deferred library bodies. Generated source has a
        // temporary file scope; templates need the tree for substitution.
        if (file.src.in_std) {
            if (!db.emit or sig == null) {
                refused = "std-check";
                break :eligible null;
            }
            // A deferred c:: path can register a constant for the C compiler's
            // assertions. It must run before linking, not on a fragment miss
            // in a private workspace. Package spans already exclude these.
            if (pending != null and file.c != null) for (file.qualified) |q| {
                if (q.at > pending.?.open and q.at < close and std.mem.eql(u8, q.module, "c")) {
                    refused = "c-path";
                    break :eligible null;
                }
            };
        } else if (diags == table.list.diags) {
            refused = "shared-diagnostics";
            break :eligible null;
        }
        if (sig) |s| {
            if (s.written or s.type_params.len != 0 or s.pair != null) {
                refused = if (s.written) "written" else if (s.pair != null) "pair" else "template";
                break :eligible null;
            }
            if (table.export_facts and (s.operator != null or s.c_call_mark != null)) {
                refused = "exported-facts";
                break :eligible null;
            }
        }
        break :eligible db;
    } else null;
    if (refused.len != 0) if (table.receipt) |l| try l.cache(table, root, "lookup", "", refused);
    var source: @import("body_replay.zig").Source = .{ .pending = pending, .root = root, .file = file, .start = start, .end = end, .close = close, .params = params, .stmts = stmts, .test_io = test_io, .header = header };
    if (cache) |db| if (try db.lookup(source)) |hit| {
        if (table.receipt) |l| try l.status(table, root, null, .summary);
        return hit;
    };
    const errors_before = diags.items.items.len;
    if (!try source.read(arena, diags)) {
        if (table.receipt) |l| try l.record(table, root, null, .incomplete, null, diags.items.items[errors_before..], null);
        return null;
    }
    const typed = if (file.typed) |t| t.entries.items.len else 0;
    var job: @import("type_job.zig").Job = .{ .scratch = scratch };
    var type_diags: diag.List = .{ .arena = arena };
    var local: Types = undefined;
    const view = try job.begin(table, &local, workspace, &type_diags);
    defer workspace.list = local.list;
    const kernel = @import("kernel_trace.zig");
    const recording = if (kernel.enabled) start: {
        const trace = kernel.active orelse break :start null;
        break :start if (trace.beginJob(&local.made)) trace else null;
    } else null;
    defer if (kernel.enabled) if (recording) |trace| trace.endJob();
    const live = table.list.diags;
    // A deferred body used one stream for both kinds of error; keep that order.
    const observation = try hashes.watch(if (root.test_) .{ .test_body = root.ordinal } else .{ .function = root.ordinal }, "check");
    const warnings_before = warnings.items.items.len;
    const result = checked: {
        defer if (observation) |watcher| watcher.end();
        const fresh = try checkBody(arena, scratch, facts_rows, if (diags == live) &type_diags else diags, warnings, file, &view, root, sig, params, test_io, source.stmts, end, start, close, source.header.test_decl, source.header);
        if (table.receipt) |l| {
            try l.expectBody(&view, root, null, fresh.body);
            const admission = try l.admit(table, root, null, .types_published);
            try job.publish(&local, table, .all);
            try live.items.appendSlice(live.arena, type_diags.items.items);
            try l.observe(admission, .published, null);
            const edits = try std.mem.concat(scratch, diag.Diagnostic, &.{ diags.items.items[errors_before..], warnings.items.items[warnings_before..], if (diags != live) type_diags.items.items else &.{} });
            try l.record(table, root, null, .checked, fresh.body, edits, if (file.typed) |t| .{ .list = t, .from = typed } else null);
        } else {
            try job.publish(&local, table, .all);
            try live.items.appendSlice(live.arena, type_diags.items.items);
        }
        if (observation) |watcher| {
            if (diags.items.items.len > errors_before or warnings.items.items.len > warnings_before or type_diags.items.items.len != 0) try watcher.diagnosed();
            if (file.typed) |t| if (t.entries.items.len != typed) watcher.reject();
        }
        break :checked fresh;
    };
    if (cache) |db| {
        // Deferred bodies share a diagnostic stream with earlier bodies.
        const clean = diags.items.items.len == errors_before and warnings.items.items.len == warnings_before and type_diags.items.items.len == 0 and
            (file.typed == null or file.typed.?.entries.items.len == typed) and job.headers.count() == 0 and local.defaults.uses.count() == 0;
        // A cold build still needs this checked tree for discovery and emission.
        // Only an actual hit should replace it with a summary.
        try db.record(root, file, start, close, result, job.function_values.items, clean, scratch);
    }
    return result;
}

pub fn checkBody(
    arena: Allocator,
    body_scratch: Allocator,
    facts_rows: *@import("facts.zig").Rows,
    diags: *diag.List,
    warnings: *diag.List,
    file: *const FileScope,
    table: *const Table,
    root: @import("../checked.zig").facts.BodyKey.Root,
    sig: ?*const Signature,
    params: []const ast.Param,
    /// The type of a test's parameter, `params[0]`: `std::Io`, or `err` after an error.
    test_io: ?Type,
    stmts: []const ast.Stmt,
    end: u32,
    /// Where the function or the test starts, its header included.
    start: u32,
    /// The body's `}`.
    close: u32,
    test_decl: ?ast.Test,
    /// Where a fix changes the body's header (see `Checker.header`).
    header: Checker.Header,
) !BodyResult {
    std.debug.assert(table.list.job != null);
    // A consumer never checks library source, even on a fragment miss.
    std.debug.assert(table.prefix == null or !file.src.in_std);
    const err_expr = try arena.create(C.Expr);
    err_expr.* = .{ .type = .err, .kind = .{ .bool = false } };
    var c: Checker = .{ .arena = arena, .body_scratch = body_scratch, .facts_rows = facts_rows, .diags = diags, .warnings = warnings, .src = file.src, .file = file, .table = table, .sig = sig, .facts_key = .{ .root = root }, .err_expr = err_expr, .header = header, .statement = .{ .body = stmts, .text = file.src.text[start..@min(close + 1, file.src.text.len)] } };
    if (test_decl) |t| c.test_c_mark = ast.CCallMark.of(t.marks);
    // An iterator's body is checked as a function's that returns nothing: a bare `return`
    // ends it, and its end needs none. Its `yield`s are checked against the declaration.
    var body_sig: Signature = undefined;
    if (sig) |s| if (s.iterator) {
        body_sig = s.*;
        body_sig.ret = null;
        c.sig = &body_sig;
        c.iter.sig = s;
    };
    // A test's `end` is its start: it has no `return` to miss.
    const outer_spot = table.list.spot;
    defer table.list.spot = outer_spot;
    table.list.spot = .{ .diags = diags, .src = file.src, .at = if (sig) |s| s.name_start else end };
    if (sig) |s| {
        for (params, s.params) |p, sp| try c.declareParam(p.name, sp);
        // `main`'s `io`, which start-up passes with no time limit (see `Unlimited`).
        if (s.is_main) for (c.locals.items) |*l| {
            if (table.list.capability(l.type) == .io) l.unlimited = .{ .from = .main };
        };
    } else if (test_io) |t| {
        for (params, 0..) |p, k| try c.declareParam(p.name, .{ .name = p.name.text, .type = if (k == 0) t else .err });
        if (params.len > 0 and table.list.isIo(t)) c.locals.items[0].unlimited = .{ .from = .test_io };
    }
    var out: std.ArrayList(C.Stmt) = .empty;
    const errors = diags.items.items.len;
    const warned = warnings.items.items.len;
    if (sig) |s| if (s.twin) try twins.returnedPath(&c, stmts);
    _ = try c.statements(stmts, &out);
    const operator_foreign = sig != null and sig.?.operator != null and try declared_ops.checkBody(&c, stmts);
    if (!operator_foreign) try c.requireCMark(if (test_decl) |t| (if (c.test_c_mark == null) .{ .text = t.name, .start = t.name_start } else null) else null);
    try c.ownsJudged(stmts, errors);
    try c.unfinished(0, close, .end);
    if (c.sig) |s| try c.bodyEnd(s, stmts, end, &out);
    try c.neverAssigned();
    try twins.onlyRead(&c, errors);
    c.outlivesFixes();
    takeOverFixes(&c);
    try @import("operators.zig").completeNeverNullFixes(&c, errors);
    try c.warnUnused();
    try @import("habits/digests.zig").check(&c, stmts, errors);
    try @import("habits/strings.zig").textBuilders(&c, stmts, errors);
    // What the checks after the last statement reported, or wrote again, too.
    try c.typeFixes(.{ errors, warned }, true);
    var body: C.Body = .{ .locals = try c.checkedLocals(), .stmts = out.items, .end = c.loc(close), .formats = c.formats.items, .anons = c.anons.items, .calls_c = c.c_call != null, .foreign_call = c.foreign_call };
    if (c.table.export_facts and !c.erredSince(errors) and !c.ownership.met_err) {
        if (c.table.facts_census) |count| try count.expect(c.facts_key);
        try @import("facts.zig").seal(&c, &body, @intCast(if (sig != null or test_io != null) params.len else 0));
        if (c.table.facts_census) |count| count.body(body, false) catch @panic("invalid checked body facts");
    }
    return .{ .body = body, .calls = c.calls.items, .generic_uses = c.generic_uses.items, .types = c.types.items, .names = c.names.items, .consts = c.consts.items, .lacks = c.capabilities.lacks, .least_authority = if (sig != null and c.fixedBy() == null and !c.src.in_std) c.leastAuthority(stmts, params) else null };
}

/// What `mut` on `f`'s result hands out (design/memory.md, Names for places): a place in
/// the `mut` parameter `in` names, `view`, by index. With no `in`, or `in` naming a
/// read-only parameter, the error, and the result is read as an owner or a read-only view.
fn placeOf(diags: *diag.List, src: *const diag.Source, f: ast.Fn, view: ?u32, shown: []const u8, in_interface: bool, on_self: bool) !C.Place {
    const pl = f.place orelse return .none;
    const ret = f.ret orelse return .none;
    const written = if (pl.maybe) try diags.print("?mut {s}", .{ret.text[1..]}) else try diags.print("mut {s}", .{ret.text});
    // A function an interface requires of the type itself gives `Self` as a value: no
    // parameter holds a `Self` for a place of one to lie in.
    if (on_self and selfWord(ret.text) != null) {
        var to: u32 = pl.start + @as(u32, "mut".len);
        while (src.text[to] == ' ') to += 1;
        const value = if (pl.maybe) ret.text[1..] else ret.text;
        const edit = try diags.arena.dupe(diag.Piece, &.{.{ .start = if (pl.maybe) ret.start else pl.start, .end = to, .text = "" }});
        try diags.addEdit(src, pl.start, "place-in", try diags.print("`{s}` returns `{s}`, a place, and a function an interface requires of the type itself gives a value, `Self` or `Self!E`: no parameter holds a `Self` for the place to lie in", .{ shown, written }), try diags.print("return the value: `{s}`, without `mut`", .{value}), edit);
        return .none;
    }
    const mut_params = for (f.params) |p| {
        if (p.isMut()) break p.name.text;
    } else null;
    const k = view orelse {
        // `in` that named no parameter has had its error.
        if (f.view != null) return .none;
        // The header's end: an interface's function, or a bodyless one, has no brace.
        const end: u32 = if (f.bodyless or in_interface) f.end else @intCast(std.mem.trimEnd(u8, src.text[0 .. std.mem.indexOfScalarPos(u8, src.text, ret.start, '{') orelse return .none], " ").len);
        if (mut_params) |m| {
            const edit = try diags.arena.dupe(diag.Piece, &.{.{ .start = end, .end = end, .text = try diags.print(" in {s}", .{m}) }});
            try diags.addEdit(src, pl.start, "place-in", try diags.print("`{s}` returns `{s}`, a place, and names no parameter it lies in", .{ shown, written }), try diags.print("name the `mut` parameter it lies in after the type: `{s} in {s}`", .{ written, m }), edit);
        } else try report(diags, src, pl.start, "place-in", try diags.print("`{s}` returns `{s}`, a place, and names no parameter it lies in: a place handed out lies in a `mut` parameter", .{ shown, written }), try diags.print("take the value it lies in with `mut` and name it, `{s} in m`; or return a copy, `{s}`, without `mut`", .{ written, f.ret.?.text }));
        return .none;
    };
    const p = f.params[k];
    // `?mut ?V`: a place of an optional that may be absent (provisional).
    if (pl.maybe and ret.text.len > 1 and ret.text[1] == '?') {
        try report(diags, src, pl.start, "not-built", try diags.print("`{s}` hands out a place that may be absent and holds an optional, which is not built", .{written}), try diags.print("hand out the optional's place, `mut {s}`, which the caller tests and sets", .{ret.text[1..]}));
        return .none;
    }
    if (p.isMut()) return if (pl.maybe) .maybe else .whole;
    // A read-only parameter, or one taken with `own` (which has had its error).
    if (p.mode != null) return .none;
    var edit: std.ArrayList(diag.Piece) = .empty;
    try edit.append(diags.arena, .{ .start = p.type_name.start, .end = p.type_name.start, .text = "mut " });
    if (f.on_value and k == 0 and !f.arrow) try edit.append(diags.arena, .{ .start = f.sep_start, .end = f.sep_start + 1, .text = "->" });
    const header = if (f.on_value and k == 0) try diags.print("fn ({s}: mut {s})->{s}", .{ p.name.text, p.type_name.text, f.name.text }) else try diags.print("{s}: mut {s}", .{ p.name.text, p.type_name.text });
    try diags.addEdit(src, pl.start, "place-in", try diags.print("`{s}` returns `{s} in {s}`, a place the caller changes, and `{s}` is read-only", .{ shown, written, p.name.text, p.name.text }), try diags.print("take `{s}` with `mut`: `{s}`; or return a read-only view, `{s} in {s}`", .{ p.name.text, header, ret.text, p.name.text }), edit.items);
    return .none;
}

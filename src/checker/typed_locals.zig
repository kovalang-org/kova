//! Typed locals (design/tooling.md, Typed locals): a `let` or `var`
//! shows its type after its name unless its value, after `try`, starts with exactly that
//! type, as `User.new(…)`, `User{…}`, `List<u32>.new()`, `u16(x)`, a string or a `bool`
//! literal. The check writes a missing one itself: each `let` and `var` of a file whose unit
//! has a `Typed` (`Unit.typed`, `FileScope.typed`) with no type written and a value that
//! doesn't show it is recorded here, its type spelled as the file writes types (`spell`).
//! `driver/diagnose.zig` uses them only where the check found no error: a development build writes
//! them (`edits`), a release build reports each, `untyped-local`, with its edit
//! (`diagnostics`). A type it can't spell leaves the line untyped (`left`). A written type is
//! never rewritten: one that differs from its value's is that `let`'s `type-mismatch`. A
//! fix's `let`s get their types here too: where the fix is built, from the type its producer
//! knows the value has (`binding`), one text for its words and its edit, the fix then marked
//! `typed`; else by a scan of the fix's text, each checked where the fix is given
//! (`typeFixes`). A fix checked again reports each its edit declares untyped
//! (`editedDiagnostics`).

const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const arena_backing = @import("../arena_backing.zig");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Types = @import("types.zig").Types;
const AliasSpelling = @import("types.zig").AliasSpelling;
const Checker = @import("../checker.zig").Checker;
const tables = @import("tables.zig");
const FileScope = tables.FileScope;
const lastName = tables.lastName;
const sameModule = tables.sameModule;
const modeWord = tables.modeWord;
const canImport = @import("declarations.zig").canImport;
const written_types = @import("written_types.zig");
const isBuiltinName = written_types.isBuiltinName;
const seesType = written_types.seesType;
const slice_decl = @import("types.zig").slice_decl;
const typeNameIn = @import("types.zig").typeNameIn;
const resultSpelling = @import("types.zig").resultSpelling;
const lexer = @import("../lexer.zig");
const parser = @import("../parser.zig");
const loops = @import("loops.zig");
const jobs = @import("type_job.zig");

/// The types a check would write, of the files whose units hold this.
pub const Typed = struct {
    arena: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    /// Each entry by where its name is. A local two checks of one body type apart, as a
    /// twin's (`#also_mut`), is null: neither is written.
    at: std.AutoHashMapUnmanaged(Key, ?u32) = .empty,
    /// The locals whose type can't be written: of another module that the file can't
    /// import, private to one, or one the spelling doesn't name back.
    left: u32 = 0,

    const Key = struct { src: *const diag.Source, at: u32 };

    const Entry = struct {
        src: *const diag.Source,
        file: *const FileScope,
        keyword: []const u8,
        name: ast.Name,
        /// The type as the file writes it.
        type: []const u8,
        /// What goes after the name: `: ` and the type.
        text: []const u8,
        /// `s.bytes()` of a `String` given a `[]u8`, which the `String` itself is then
        /// (`whole-bytes`): `s` in its place.
        bytes: ?diag.Piece = null,
        /// The modules it names that the file doesn't import, as `std::x509`.
        imports: []const []const u8,
    };

    /// Each type as an error, `untyped-local`, whose fix is the edit that writes it, with
    /// the import it needs.
    pub fn diagnostics(t: *const Typed, diags: *diag.List) !void {
        try t.report(diags, null);
    }

    /// The `untyped-local` of each `let` and `var` an edit of file `name` declares: one whose
    /// name is in the text of a piece of `edit`, `edit` being what made the text checked from
    /// the file's own. How a fix that teaches an untyped `let` fails its check
    /// (`kova check --fixes`), whatever else the file has wrong.
    pub fn editedDiagnostics(t: *const Typed, diags: *diag.List, name: []const u8, edit: []const diag.Piece) !void {
        try t.report(diags, .{ .name = name, .edit = edit });
    }

    fn report(t: *const Typed, diags: *diag.List, edited: ?struct { name: []const u8, edit: []const diag.Piece }) !void {
        for (t.entries.items, 0..) |e, k| {
            if (!t.kept(e, k)) continue;
            if (edited) |x| if (!std.mem.eql(u8, e.src.name, x.name) or !try declares(diags.arena, e.name.start, x.edit)) continue;
            var pieces: std.ArrayList(diag.Piece) = .empty;
            try pieces.append(diags.arena, insertion(e));
            if (e.bytes) |b| try pieces.append(diags.arena, b);
            var import: []const u8 = "";
            if (e.imports.len > 0) {
                const lines = try importLines(diags.arena, e.imports);
                try pieces.append(diags.arena, try e.file.importPiece(diags.arena, lines));
                import = try importAdvice(diags.arena, e.imports);
            }
            const message = try diags.print("`{s}` is declared without its type, `{s}`, which its value doesn't start with: a `{s}` shows its type after its name unless its value names it first, as `User.new(…)` does", .{ e.name.text, e.type, e.keyword });
            const value = if (e.bytes) |b| try diags.print(" = {s}", .{b.text}) else "";
            const fix = try diags.print("write `{s} {s}: {s}{s}`{s}; a build without `--release` writes it itself", .{ e.keyword, e.name.text, e.type, value, import });
            try diags.addEdit(e.src, e.name.start, "untyped-local", message, fix, pieces.items);
        }
    }

    /// The edit of each file that writes all its types, and one piece with every import
    /// they need.
    pub fn edits(t: *const Typed, arena: Allocator) ![]const FileEdit {
        var out: std.ArrayList(FileEdit) = .empty;
        var imports: std.ArrayList(std.ArrayList([]const u8)) = .empty;
        for (t.entries.items, 0..) |e, k| {
            if (!t.kept(e, k)) continue;
            const f = for (out.items, 0..) |x, i| {
                if (x.src == e.src) break i;
            } else f: {
                try out.append(arena, .{ .src = e.src, .file = e.file, .pieces = &.{} });
                try imports.append(arena, .empty);
                break :f out.items.len - 1;
            };
            out.items[f].pieces = try std.mem.concat(arena, diag.Piece, &.{ out.items[f].pieces, &.{insertion(e)} });
            if (e.bytes) |b| out.items[f].pieces = try std.mem.concat(arena, diag.Piece, &.{ out.items[f].pieces, &.{b} });
            for (e.imports) |m| {
                const known = for (imports.items[f].items) |x| {
                    if (std.mem.eql(u8, x, m)) break true;
                } else false;
                if (!known) try imports.items[f].append(arena, m);
            }
        }
        for (out.items, imports.items) |*x, ms| if (ms.items.len > 0) {
            x.pieces = try std.mem.concat(arena, diag.Piece, &.{ x.pieces, &.{try x.file.importPiece(arena, try importLines(arena, ms.items))} });
        };
        return out.items;
    }

    /// Whether entry `e`, the `k`th, is written: no other check typed its local apart.
    fn kept(t: *const Typed, e: Entry, k: usize) bool {
        const at = t.at.get(.{ .src = e.src, .at = e.name.start }).? orelse return false;
        return at == k;
    }

    fn insertion(e: Entry) diag.Piece {
        const end: u32 = e.name.start + @as(u32, @intCast(e.name.text.len));
        return .{ .start = end, .end = end, .text = e.text };
    }
};

/// Whether `at`, an offset of the text `edit` gave, is in the text of one of its pieces.
fn declares(arena: Allocator, at: u32, edit: []const diag.Piece) !bool {
    const sorted = try arena.dupe(diag.Piece, edit);
    std.mem.sort(diag.Piece, sorted, {}, struct {
        fn before(_: void, a: diag.Piece, b: diag.Piece) bool {
            return a.start < b.start;
        }
    }.before);
    var shift: i64 = 0;
    for (sorted) |p| {
        const start: i64 = p.start + shift;
        if (at >= start and at < start + @as(i64, @intCast(p.text.len))) return true;
        shift += @as(i64, @intCast(p.text.len)) - (p.end - p.start);
    }
    return false;
}

/// A file's types, all at once (see `Typed.edits`).
pub const FileEdit = struct { src: *const diag.Source, file: *const FileScope, pieces: []const diag.Piece };

fn importLines(arena: Allocator, paths: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (paths, 0..) |p, k| try out.print(arena, "{s}import {s}", .{ if (k > 0) "\n" else "", p });
    return out.items;
}

/// Records local `l`, just checked, where its file's unit is typed (see `Typed`) and it has
/// no type written. A trial check of a fix's `let` (`typeFixes`) records nothing.
pub fn record(c: *Checker, l: ast.Local) !void {
    const t = c.file.typed orelse return;
    if (c.diags.trial) return;
    const m = switch (try missing(c, l, null)) {
        .shown => return,
        .left => {
            t.left += 1;
            return;
        },
        .type => |m| m,
    };
    const key: Typed.Key = .{ .src = c.src, .at = l.name.start };
    const got = try t.at.getOrPut(t.arena, key);
    if (got.found_existing) {
        const k = got.value_ptr.* orelse return;
        if (!std.mem.eql(u8, t.entries.items[k].type, m.text)) {
            got.value_ptr.* = null;
            t.left += 1;
        }
        return;
    }
    got.value_ptr.* = @intCast(t.entries.items.len);
    try t.entries.append(t.arena, .{
        .src = c.src,
        .file = c.file,
        .keyword = if (l.mutable) "var" else "let",
        .name = l.name,
        .type = m.text,
        .text = try c.print(": {s}", .{m.text}),
        .imports = m.imports,
        .bytes = m.bytes,
    });
}

/// The type a fix that writes the `let` or `var` of `l`, just checked, puts after the name
/// (see `Typed`), and the modules it names that the file doesn't import; null where the
/// value shows it, or the file can't write it.
pub fn writtenType(c: *Checker, l: ast.Local) !?struct { text: []const u8, imports: []const []const u8 } {
    return switch (try missing(c, l, null)) {
        .shown, .left => null,
        .type => |m| .{ .text = m.text, .imports = m.imports },
    };
}

/// The local `l` declares, just checked.
fn localOf(c: *Checker, l: ast.Local) ?*Checker.LocalDecl {
    var k = c.locals.items.len;
    while (k > 0) : (k -= 1) if (c.locals.items[k - 1].start == l.name.start) return &c.locals.items[k - 1];
    return null;
}

/// What local `l`, just checked, lacks of the rule (see `Typed`).
const Missing = union(enum) {
    /// Nothing: its type is written, its value shows it, or it has an error.
    shown,
    /// A type the file can't write (`Typed.left`).
    left,
    /// The type as the file writes it, the modules it names that the file doesn't import,
    /// and `s` in place of `s.bytes()` (`Typed.Entry.bytes`).
    type: struct { text: []const u8, imports: []const []const u8, bytes: ?diag.Piece },
};

/// `as`: the type it has, where the check gave it none (see `trial`).
fn missing(c: *Checker, l: ast.Local, as: ?Type) !Missing {
    if (l.type_name != null or l.pull) return .shown;
    const lv = l.value orelse return .shown;
    const local = localOf(c, l) orelse return .shown;
    const ty = as orelse local.type;
    if (ty == .err) return .shown;
    if (lv.kind == .borrow_mut) {
        const s = (try placeSpelling(c, ty, local.bound.?.value, l.name.start, local.binding.?.maybe)) orelse return .left;
        return .{ .type = .{ .text = s.text, .imports = s.imports, .bytes = null } };
    }
    var inner = lv.stripParens();
    if (inner.kind == .@"try") inner = inner.kind.@"try".stripParens();
    // This narrowing's name and required local name already show its concrete type.
    if (c.table.list.capability(ty) == .cpu and inner.kind == .method_call and
        std.mem.eql(u8, inner.kind.method_call.name.text, "cpu")) return .shown;
    // A literal shows its type, a string's and a `bool`'s.
    if (ty == .string and (inner.kind == .string or inner.kind == .interp)) return .shown;
    if (ty == .bool and inner.kind == .bool) return .shown;
    // A literal given its type, `u8(5)` or `[_]u32([5, 1, 4])`, which the formatter moves to
    // the name, or keeps where a comment is among it.
    if (parser.typedLiteral(inner) != null) return .shown;
    const value = if (as != null) null else if (local.bound) |b| b.value else null;
    const operator = inner.kind == .binary or inner.kind == .unary;
    if (try shows(c, c.source(inner), l.name.start, ty, !operator)) {
        // A type at the start of an operator's text need not be shared by its operands.
        if (operator) if (value) |v| {
            _ = try aliasOf(c, v, l.name.start, .{}, ty);
        };
        return .shown;
    }
    const hole: ?u64 = if (inner.kind == .array_lit) inner.kind.array_lit.len else null;
    const s = (try spelling(c, ty, value, l.name.start, hole)) orelse return .left;
    // With its type written, `s.bytes()` is `s` (design/strings.md, What a `String` does).
    const bytes: ?diag.Piece = if (local.bound) |b| (if (b.value.kind == .str_bytes and inner.kind == .method_call and std.mem.eql(u8, inner.kind.method_call.name.text, "bytes"))
        .{ .start = inner.start, .end = inner.end, .text = c.source(inner.kind.method_call.object) }
    else
        null) else null;
    return .{ .type = .{ .text = s.text, .imports = s.imports, .bytes = bytes } };
}

/// The alias of `ty` from a declaration or shared by an operator's operands, as the
/// file at `at` names it: bare in its own module, through an import in another.
fn aliasOf(c: *Checker, v: *const C.Expr, at: u32, options: written_types.ResolveOptions, ty: Type) !?[]const u8 {
    const declared = written_types.valueSpelling(c, v);
    const text = if (c.expr_aliases.get(v)) |i|
        (try aliasName(c, i, ty)) orelse return null
    else if (declared) |w|
        (try repeatAlias(c, w, ty)) orelse return null
    else
        return null;
    return if (try namesBack(c, text, at, options, ty)) text else null;
}

/// An annotation can travel with a value, but its names cannot bind to new
/// declarations in the reader. Check the bindings without reading those rows.
fn repeatAlias(c: *Checker, w: AliasSpelling, ty: Type) !?[]const u8 {
    if (w.declaration) |i| return aliasName(c, i, ty);
    if (!w.repeatable) return null;
    for (w.references) |r| switch (r.kind) {
        .type => {
            if (std.mem.lastIndexOf(u8, r.text, "::")) |k| {
                const m = c.file.lookup(r.text[0..k]) orelse return null;
                if (!c.file.imported(m)) return null;
            }
            if (c.table.findType(c.file, r.text) != r.index) return null;
        },
        .constant => if (c.findConst(r.text) != r.index) return null,
    };
    return w.text;
}

fn aliasName(c: *Checker, i: u32, ty: Type) !?[]const u8 {
    const info = c.table.typeAt(i).*;
    if (info.alias.?.target != ty or !seesType(c.src, info) or (info.in_test_file and !c.file.is_test_file)) return null;
    const name = lastName(info.name);
    if (sameModule(c.src, info.src)) return name;
    const module = c.file.modules.ofFile(info.src) orelse return null;
    const bind = c.file.binds[module] orelse return null;
    return try c.print("{s}::{s}", .{ bind, name });
}

/// Whether `value`, a value's text after `try`, written at `at`, starts with its type `ty`,
/// by any name the file has for it, an alias's too: a call on it or a constant of it (`.`), a
/// literal of it (`{`), a conversion to it (`(`), as `List<u32>.new()`.
fn shows(c: *Checker, value: []const u8, at: u32, ty: Type, remember_spelling: bool) !bool {
    // An array's lengths, `[4]` and `?`, a name, through its modules, and its type
    // arguments, whose `<` touches the name as a comparison's never does.
    var k: usize = 0;
    while (k < value.len and (value[k] == '[' or value[k] == '?')) k = if (value[k] == '[') (std.mem.indexOfScalarPos(u8, value, k, ']') orelse return false) + 1 else k + 1;
    const first = k;
    var last: usize = k;
    while (k < value.len and (std.ascii.isAlphanumeric(value[k]) or value[k] == '_' or value[k] == ':')) : (k += 1) {
        if (value[k] == ':') last = k + 1;
    }
    if (k == first or last >= k) return false;
    if (k < value.len and value[k] == '<') {
        var depth: usize = 0;
        while (k < value.len) : (k += 1) {
            if (value[k] == '<') depth += 1;
            if (value[k] == '>') {
                depth -= 1;
                if (depth == 0) break;
            }
            if (value[k] == '\n') return false;
        }
        if (k == value.len) return false;
        k += 1;
    }
    if (k == value.len or std.mem.indexOfScalar(u8, ".{(", value[k]) == null) return false;
    // A type's name is capitalised, a number type's reserved, and C's is after `c::`.
    // Anything else is a call.
    const name = value[last..k];
    if (!std.ascii.isUpper(name[0]) and Type.fromName(name[0 .. std.mem.indexOfScalar(u8, name, '<') orelse name.len]) == null and !std.mem.startsWith(u8, value[first..], "c::")) return false;
    return namesBack(c, value[0..k], at, .{ .remember_spelling = remember_spelling }, ty);
}

/// Whether the type `text` names, written at `at`, is `want`, with nothing reported.
fn namesBack(c: *Checker, text: []const u8, at: u32, options: written_types.ResolveOptions, want: Type) !bool {
    const diags = c.diags.items.items.len;
    const warnings = c.warnings.items.items.len;
    const types_diags = c.table.list.diags.items.items.len;
    const types = c.types.items.len;
    const names = c.names.items.len;
    defer {
        c.diags.items.shrinkRetainingCapacity(diags);
        c.warnings.items.shrinkRetainingCapacity(warnings);
        c.table.list.diags.items.shrinkRetainingCapacity(types_diags);
        c.types.shrinkRetainingCapacity(types);
        c.names.shrinkRetainingCapacity(names);
    }
    return try written_types.resolveLocalType(c, .{ .text = text, .start = at }, options) == want;
}

pub const Spelling = struct {
    text: []const u8,
    imports: []const []const u8,

    /// Add the type's prerequisites to a replacement that needs no other imports.
    pub fn forEdit(s: Spelling, edit: Checker.Edit) Checker.Edit {
        std.debug.assert(edit.import == null and edit.import_also == null);
        var out = edit;
        if (s.imports.len > 0) out.import = s.imports[0];
        if (s.imports.len > 1) out.import_also = s.imports[1];
        return out;
    }

    /// Replace a local's initializer (or part of it), writing the type on its name.
    pub fn forLocal(s: Spelling, c: *Checker, l: ast.Local, value_edit: Checker.Edit) !Checker.Edit {
        const src = c.src.text;
        const name_end = l.name.start + l.name.text.len;
        const end = l.value.?.end;
        var edit = value_edit;
        edit.start = l.start;
        edit.end = end;
        edit.text = try c.print("{s}: {s}{s}{s}{s}", .{ src[l.start..name_end], s.text, src[name_end..value_edit.start], value_edit.text, src[value_edit.end..end] });
        return s.forEdit(edit);
    }

    /// Write the type of a place, which may itself be absent (`?mut T`).
    pub fn asPlace(s: Spelling, c: *Checker, maybe: bool) !Spelling {
        return .{ .text = try c.print("{s}{s}", .{ if (maybe) "?mut " else "mut ", s.text }), .imports = s.imports };
    }
};

pub fn importAdvice(arena: Allocator, imports: []const []const u8) ![]const u8 {
    return switch (imports.len) {
        0 => "",
        1 => std.fmt.allocPrint(arena, ", with `import {s}` at the top of the file", .{imports[0]}),
        2 => std.fmt.allocPrint(arena, ", with `import {s}` and `import {s}` at the top of the file", .{ imports[0], imports[1] }),
        else => unreachable,
    };
}

/// Type `ty` of the value `v`, as the file being checked writes it at `at`: the alias `v`'s
/// declaration writes (`aliasOf`), else as `Speller` spells it, with the modules it names that
/// the file doesn't import, two at most; `hole`, the length of an array literal `[_]` stands
/// for. Confirmed by naming it back where the file has every module it names; null where it
/// can't be written.
pub fn spelling(c: *Checker, ty: Type, v: ?*const C.Expr, at: u32, hole: ?u64) !?Spelling {
    const options: written_types.ResolveOptions = .{ .hole = hole };
    if (c.table.list.type_spellings.any()) if (v) |x| if (try aliasOf(c, x, at, options, ty)) |a| return .{ .text = a, .imports = &.{} };
    if (c.table.list.type_spellings.any()) if (v) |x| if (x.kind == .func and x.type == ty) {
        var s: Speller = .{ .c = c, .signature = c.table.sigAt(x.kind.func.func).* };
        if (try s.spell(ty)) |text| {
            if (s.used_alias and s.imports.items.len == 0 and try namesBack(c, text, at, options, ty))
                return .{ .text = text, .imports = &.{} };
        }
    };
    var s: Speller = .{ .c = c, .hole = hole != null };
    const text = (try s.spell(ty)) orelse return null;
    if (s.imports.items.len > 2) return null;
    if (s.imports.items.len == 0 and !try namesBack(c, text, at, options, ty)) return null;
    return .{ .text = text, .imports = s.imports.items };
}

/// The written type of a writable `let`. `maybe` means absence of the place itself,
/// not absence of the value held in it.
pub fn placeSpelling(c: *Checker, ty: Type, value: ?*const C.Expr, at: u32, maybe: bool) !?Spelling {
    const s = (try spelling(c, if (maybe) ty.item() else ty, if (maybe) null else value, at, null)) orelse return null;
    return try s.asPlace(c, maybe);
}

/// Spells a type as the file being checked writes types: a type of its own module bare,
/// another module's through the name the file imports it by, `[_]` for the length of an
/// array literal. A module the file doesn't import is added to `imports`.
const Speller = struct {
    c: *Checker,
    /// The value is an array literal, whose length the outermost `[_]` stands for.
    hole: bool = false,
    signature: ?tables.Signature = null,
    used_alias: bool = false,
    imports: std.ArrayList([]const u8) = .empty,

    fn spell(s: *Speller, t: Type) error{OutOfMemory}!?[]const u8 {
        const a = s.c.arena;
        if (t == .err) return null;
        const b = t.base();
        const name = if (b.isUnion()) name: {
            const v = b.unionValue();
            const value = (try s.spell(v)) orelse return null;
            const err = (try s.declared(b.unionError().namedIndex() orelse return null)) orelse return null;
            const result = try resultSpelling(a, v, value, err);
            break :name if (t.isOptional()) try std.fmt.allocPrint(a, "({s})", .{result}) else result;
        } else if (b.namedIndex()) |i| (try s.named(t, i)) orelse return null else if (b == .string) "String" else @tagName(b);
        if (!t.isOptional() or b.namedIndex() != null and s.cPointer(b.namedIndex().?)) return name;
        var out: std.ArrayList(u8) = .empty;
        try out.appendNTimes(a, '?', t.depth());
        try out.appendSlice(a, name);
        return out.items;
    }

    /// Whether type `i` is a raw pointer to a C function or record, which the file writes
    /// as C names it, by its typedef, `?` included.
    fn cPointer(s: *Speller, i: u32) bool {
        const types = s.c.table.types();
        const info = infoAt(types, i).*;
        if (!info.pointer or info.generic == i) return false;
        const k = info.args[0].namedIndex() orelse return false;
        return infoAt(types, k).c_record != null;
    }

    fn named(s: *Speller, t: Type, i: u32) !?[]const u8 {
        const a = s.c.arena;
        const types = s.c.table.types();
        const info = infoAt(types, i).*;
        const hole = s.hole;
        s.hole = false;
        if (info.param) return info.name;
        // C's types as C names them; the check of the spelling confirms them.
        if (info.c_record != null or s.cPointer(i)) return try typeNameIn(a, types, if (s.cPointer(i)) t else Type.ofNamed(i), s.c.src);
        const g = info.generic orelse return s.declared(i);
        if (info.func) |f| {
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(a, "fn(");
            const sig = s.signature;
            s.signature = null;
            for (f.modes, 0..) |m, k| {
                const spelling_at = if (sig) |d| d.params[k].start else null;
                const part = (try s.functionPart(info.args[k], sig, spelling_at)) orelse return null;
                try out.print(a, "{s}{s}{s}", .{ if (k > 0) ", " else "", modeWord(m), part });
            }
            try out.append(a, ')');
            if (f.ret) {
                const part = (try s.functionPart(info.args[f.modes.len], sig, if (sig) |d| d.ret_at else null)) orelse return null;
                try out.print(a, " {s}", .{part});
            }
            return out.items;
        }
        if (g == i and (info.pointer or info.array != null)) return null;
        if (info.pointer) return if (info.args[0] == .void) "AnyPtr" else try std.fmt.allocPrint(a, "Ptr<{s}>", .{(try s.spell(info.args[0])) orelse return null});
        if (std.mem.eql(u8, infoAt(types, g).name, slice_decl)) return try std.fmt.allocPrint(a, "[]{s}", .{(try s.spell(info.args[0])) orelse return null});
        if (info.array) |n| {
            const item = (try s.spell(info.args[0])) orelse return null;
            return if (hole) try std.fmt.allocPrint(a, "[_]{s}", .{item}) else try std.fmt.allocPrint(a, "[{d}]{s}", .{ n, item });
        }
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "{s}<", .{(try s.declared(g)) orelse return null});
        for (info.args, 0..) |arg, k| try out.print(a, "{s}{s}", .{ if (k > 0) ", " else "", (try s.spell(arg)) orelse return null });
        try out.append(a, '>');
        return out.items;
    }

    fn functionPart(s: *Speller, ty: Type, sig: ?tables.Signature, at: ?u32) !?[]const u8 {
        if (sig) |d| if (written_types.aliasSpelling(s.c, d.src, at)) |w| if (try repeatAlias(s.c, w, ty)) |text| {
            s.used_alias = true;
            return text;
        };
        return s.spell(ty);
    }

    /// The name of struct or enum `i`, as the file writes it, adding the import it needs.
    fn declared(s: *Speller, i: u32) !?[]const u8 {
        const c = s.c;
        const info = c.table.typeAt(i).*;
        if (isBuiltinName(info.name)) return info.name;
        if (Type.fromName(info.name) != null) return info.name;
        if (!seesType(c.src, info)) return null;
        if (info.in_test_file and !c.file.is_test_file) return null;
        const short = lastName(info.name);
        if (sameModule(c.src, info.src)) return short;
        // A package's root module is no other module's to import.
        if (info.src.root and !info.src.in_std) return null;
        const modules = c.file.modules;
        const m: u32 = for (modules.paths, 0..) |p, k| {
            if (std.mem.eql(u8, p, info.src.module)) break @intCast(k);
        } else return null;
        if (c.file.binds[m]) |bind| if (c.file.imported(m)) return try c.print("{s}::{s}", .{ bind, short });
        if (!canImport(c.src, modules, m) or (modules.stdOnly(m) and !c.src.in_std)) return null;
        // The import binds the module's last name, which nothing the file imports takes.
        const last = modules.last(m);
        for (c.file.binds, 0..) |b, k| if (b) |x| if (std.mem.eql(u8, x, last) and c.file.imported(@intCast(k))) return null;
        const path = modules.path(m);
        const known = for (s.imports.items) |x| {
            if (std.mem.eql(u8, x, path)) break true;
        } else false;
        if (!known) try s.imports.append(c.arena, path);
        return try c.print("{s}::{s}", .{ last, short });
    }
};

/// Report a repair whose binding types the producer has already accounted for.
/// Only the remaining producers need the legacy scan in `typeFixes`.
pub fn reportRepair(c: *Checker, offset: u32, name: []const u8, message: []const u8, fix: Checker.Fix) !void {
    var f = fix;
    f.typed = true;
    try c.reportFix(offset, name, message, f);
}

/// Each `let` and `var` a fix writes shows its type by the rule a file's do (design/tooling.md, Typed locals): in the fix's words, in each piece of its edit, in the
/// lines it shows, and in the edit an existing one whose value it changes, where the words
/// show that `let` with its type. Each untyped one is checked as a statement where the fix
/// was given, after the statement it was reported in, in a trial that is then undone
/// (`trial`), and gets the type a check would write (`missing`). One whose value doesn't
/// check there, as one with a part left to the writer (`…`) or naming what the fix declares
/// elsewhere, whose place's narrowing ended before (`narrowingEnded`), or whose type names a
/// module the file doesn't import and the fix doesn't say to, stays as written. `from`: the
/// first item of `c.diags` and of `c.warnings` to look at; one already typed is left as it
/// is. `body_end`: after the body's checks, which may give a fix its words again
/// (`moves.outlivesFixes`), where a local of a block that has ended is seen too, if no other
/// local has its name.
pub fn typeFixes(c: *Checker, from: [2]usize, body_end: bool) !void {
    if (c.diags.trial) return;
    for ([2]*diag.List{ c.diags, c.warnings }, from) |list, start| {
        var k = start;
        while (k < list.items.items.len) : (k += 1) try typeFix(c, list, k, body_end);
    }
}

/// An untyped `let` or `var` a fix writes (see `typeFixes`).
const Site = struct {
    /// The text it is in: the fix's words, the lines it shows, piece `piece` of its edit, or
    /// the file (`file_name_end`).
    in: enum { words, detail, piece, file },
    piece: usize = 0,
    /// Where its `let` or `var` is in that text, and where its name ends.
    at: usize,
    name_end: usize,
    /// The statement, from its `let` or `var`; what follows it is not read.
    text: []const u8,
    /// Of a `let` of the file whose value the edit changes: where its name ends in the file,
    /// where the type goes in a piece of its own.
    file_name_end: ?u32 = null,
};

fn typeFix(c: *Checker, list: *diag.List, k: usize, body_end: bool) !void {
    const d = list.items.items[k];
    if (d.typed_fix or !std.mem.eql(u8, d.file, c.src.name) or std.mem.eql(u8, d.name, "untyped-local")) return;
    var sites: std.ArrayList(Site) = .empty;
    if (d.fix) |f| {
        // Code in words is between backticks.
        var i: usize = 0;
        while (std.mem.indexOfScalarPos(u8, f, i, '`')) |open| {
            const close = std.mem.indexOfScalarPos(u8, f, open + 1, '`') orelse break;
            try findLets(c.arena, &sites, .{ .in = .words, .at = 0, .name_end = 0, .text = "" }, f, open + 1, close, false);
            i = close + 1;
        }
    }
    if (d.detail) |t| try findLets(c.arena, &sites, .{ .in = .detail, .at = 0, .name_end = 0, .text = "" }, t, 0, t.len, true);
    for (d.edit, 0..) |p, i| try findLets(c.arena, &sites, .{ .in = .piece, .piece = i, .at = 0, .name_end = 0, .text = "" }, p.text, 0, p.text.len, true);
    // A `let` of the file the edit changes gets its type only where the words show it with
    // one, so without a `let` in the words its line isn't read: each error along one long
    // line would read the whole line again.
    const in_words = for (sites.items) |s| {
        if (s.in == .words) break true;
    } else false;
    if (in_words) try changedLets(c, &sites, d.edit);
    if (sites.items.len == 0) return;
    const types = try trial(c, sites.items, body_end);
    var words: std.ArrayList(diag.Piece) = .empty;
    var detail: std.ArrayList(diag.Piece) = .empty;
    const pieces = try c.arena.alloc(std.ArrayList(diag.Piece), d.edit.len);
    @memset(pieces, .empty);
    var added: std.ArrayList(diag.Piece) = .empty;
    for (sites.items, types) |s, typing| {
        const t = typing orelse continue;
        // A module the type names is imported where the fix says to import it.
        const imported = for (t.imports) |m| {
            if (std.mem.indexOf(u8, d.fix orelse "", try c.print("import {s}", .{m})) == null) break false;
        } else true;
        if (!imported) continue;
        const text = try c.print(": {s}", .{t.text});
        if (s.file_name_end) |at| {
            // Where the words show it with this type.
            const shown = for (sites.items, types) |w, wt| {
                if (w.in == .words and std.mem.eql(u8, w.text[0 .. w.name_end - w.at], s.text[0 .. s.name_end - s.at]) and wt != null and std.mem.eql(u8, wt.?.text, t.text)) break true;
            } else false;
            if (shown and t.bytes == null) try added.append(c.arena, .{ .start = at, .end = at, .text = text });
            continue;
        }
        const into = switch (s.in) {
            .words => &words,
            .detail => &detail,
            .piece => &pieces[s.piece],
            .file => unreachable,
        };
        try into.append(c.arena, .{ .start = @intCast(s.name_end), .end = @intCast(s.name_end), .text = text });
        if (t.bytes) |b| try into.append(c.arena, .{ .start = @intCast(s.at + b.start), .end = @intCast(s.at + b.end), .text = b.text });
    }
    const x = &list.items.items[k];
    if (words.items.len > 0) x.fix = try diag.applyEdit(c.arena, x.fix.?, words.items);
    if (detail.items.len > 0) x.detail = try diag.applyEdit(c.arena, x.detail.?, detail.items);
    const changed = added.items.len > 0 or for (pieces) |p| {
        if (p.items.len > 0) break true;
    } else false;
    if (!changed) return;
    var edit: std.ArrayList(diag.Piece) = .empty;
    for (d.edit, pieces) |p, more| {
        var q = p;
        if (more.items.len > 0) q.text = try diag.applyEdit(c.arena, p.text, more.items);
        try edit.append(c.arena, q);
    }
    try edit.appendSlice(c.arena, added.items);
    x.edit = edit.items;
}

/// Adds to `sites` each untyped `let` and `var` of `text[from..to]`, as `like` but where it
/// is: in code, `lines`, one that starts a line, its statement the rest of the line; in
/// code in words, any, its statement the rest of the code. The name of `for let`'s, a
/// loop's item, shows no type. Read as tokens, so a string's or a comment's text holds none.
fn findLets(arena: Allocator, sites: *std.ArrayList(Site), like: Site, text: []const u8, from: usize, to: usize, lines: bool) !void {
    // Code without the words isn't read as tokens: a fix's code is often long, as the
    // code of a value nested in its own error, so this is its cost once per error.
    if (!holds(text[from..to], "let") and !holds(text[from..to], "var")) return;
    const tokens = (try lexer.tokenize(arena, text[from..to])).tokens;
    for (tokens, 0..) |t, k| {
        if (t.tag != .kw_let and t.tag != .kw_var) continue;
        if (k + 2 >= tokens.len or tokens[k + 1].tag != .ident or tokens[k + 2].tag != .equal) continue;
        const pull = k > 0 and tokens[k - 1].tag == .kw_for;
        if (pull and t.tag == .kw_let) continue;
        // In code, first on its line, or after a `for` that is.
        const first = if (pull) k - 1 else k;
        if (lines and first > 0 and tokens[first - 1].tag != .newline) continue;
        const i = from + t.start;
        const n = from + tokens[k + 1].end;
        const end = if (lines) std.mem.indexOfScalarPos(u8, text[0..to], n, '\n') orelse to else to;
        var s = like;
        s.at = i;
        s.name_end = n;
        s.text = text[i..end];
        try sites.append(arena, s);
    }
}

/// Whether `code` holds `word`, found by its first byte (`std.mem.indexOf` compares at each).
pub fn holds(code: []const u8, word: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, code, i, word[0])) |at| : (i = at + 1) {
        if (std.mem.startsWith(u8, code[at..], word)) return true;
    }
    return false;
}

/// Adds to `sites` each untyped `let` or `var` of the file, alone on its line, whose value
/// `edit` changes, every piece of the statement after its name: the statement the edit
/// leaves, which gets its type in the edit where the words show it with one. A piece before
/// its `let` or `var`, as a line written above it, is no part of it.
fn changedLets(c: *Checker, sites: *std.ArrayList(Site), edit: []const diag.Piece) !void {
    const text = c.src.text;
    const none: Site = .{ .in = .words, .at = 0, .name_end = 0, .text = "" };
    var seen: std.ArrayList(usize) = .empty;
    for (edit) |p| {
        // A piece of another file (`diag.Piece.file`) changes none of this one's.
        if (p.file != null or p.start > text.len) continue;
        const start = if (std.mem.lastIndexOfScalar(u8, text[0..p.start], '\n')) |n| n + 1 else 0;
        if (std.mem.indexOfScalar(usize, seen.items, start) != null) continue;
        try seen.append(c.arena, start);
        const end = std.mem.indexOfScalarPos(u8, text, p.start, '\n') orelse text.len;
        var found: std.ArrayList(Site) = .empty;
        try findLets(c.arena, &found, none, text, start, end, true);
        if (found.items.len != 1) continue;
        const local = found.items[0];
        var changes: std.ArrayList(diag.Piece) = .empty;
        const whole = for (edit) |q| {
            if (q.file != null or q.end <= local.at or q.start > end) continue;
            if (q.start <= local.name_end or q.end > end) break false;
            try changes.append(c.arena, .{ .start = q.start - @as(u32, @intCast(start)), .end = q.end - @as(u32, @intCast(start)), .text = q.text });
        } else true;
        if (!whole or changes.items.len == 0) continue;
        const changed = try diag.applyEdit(c.arena, text[start..end], changes.items);
        var after: std.ArrayList(Site) = .empty;
        try findLets(c.arena, &after, none, changed, 0, changed.len, true);
        if (after.items.len != 1) continue;
        var s = after.items[0];
        s.in = .file;
        s.file_name_end = @intCast(local.name_end);
        try sites.append(c.arena, s);
    }
}

/// The type a fix's `let` lacks, the modules it names that the file doesn't import, and
/// `s` in place of its `s.bytes()`, relative to its statement's text.
const Typing = struct { text: []const u8, imports: []const []const u8, bytes: ?diag.Piece };

/// A reusable source prefix for synthetic checks in the same file. Appending
/// only the replacement preserves offsets of original local declarations and
/// adds line starts without scanning the original source again.
pub const RepairSource = struct {
    original: ?*const diag.Source = null,
    text: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(u32) = .empty,
    scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator),

    pub fn deinit(r: *RepairSource, allocator: std.mem.Allocator) void {
        r.text.deinit(allocator);
        r.lines.deinit(allocator);
        r.scratch.deinit();
    }

    fn append(r: *RepairSource, allocator: std.mem.Allocator, src: *const diag.Source, suffix: []const u8) !diag.Source {
        if (r.original != src) {
            r.text.clearRetainingCapacity();
            r.lines.clearRetainingCapacity();
            try r.text.appendSlice(allocator, src.text);
            try r.lines.appendSlice(allocator, src.line_starts);
            r.original = src;
        }
        r.text.shrinkRetainingCapacity(src.text.len);
        r.lines.shrinkRetainingCapacity(src.line_starts.len);
        try r.text.appendSlice(allocator, suffix);
        for (suffix, src.text.len..) |byte, at| if (byte == '\n') try r.lines.append(allocator, @intCast(at + 1));
        var out = src.*;
        out.text = r.text.items;
        out.line_starts = r.lines.items;
        return out;
    }
};

/// Copy only a bounded amount of surrounding state per site. Recovery can
/// accumulate locals, flow facts and diagnostics in one body; don't repeatedly
/// walk ever larger prefixes just to produce optional edits.
pub fn canCheckRepair(c: *const Checker) bool {
    const job = c.table.list.job orelse return false;
    return job.workspace != null and c.statement.enclosing == null and
        c.src.text.len <= 256 * 1024 and c.statement.text.len <= 64 * 1024 and
        c.diags.items.items.len + c.warnings.items.items.len <= 1024 and
        c.locals.items.len + c.flow.notes.items.len + c.loop.pending_uses.items.len + c.loop.flows.items.len <= 256 and
        c.table.types().len + c.table.list.endless.items.len + c.table.list.c_fns.items.len + c.table.list.fn_entries.items.len <= 8192;
}

pub const RepairFailure = struct {
    code: []const u8,
    at: ?u32 = null,
};

/// Check the replacement statements at the original statement's entry, but
/// discard all speculative body state, type instances and diagnostics.
pub fn checkRepair(c: *Checker, text: []const u8, edit: Checker.Edit) !?RepairFailure {
    std.debug.assert(canCheckRepair(c));
    const workspace = c.table.list.job.?.workspace.?;
    const storage = &workspace.repair.scratch;
    defer _ = storage.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });
    const scratch = storage.allocator();
    const code = try std.fmt.allocPrint(scratch, "\n{{\n{s}\n}}", .{text});
    const base: u32 = @intCast(c.src.text.len);
    const lexed = try lexer.tokenize(scratch, code[1..]);
    for (lexed.tokens) |*t| {
        // Exits can write into an enclosing loop's shared branch lists.
        if (c.loop.flows.items.len != 0 and (t.tag == .kw_break or t.tag == .kw_continue)) return .{ .code = "unchecked" };
        t.start += base + 1;
        t.end += base + 1;
    }
    const src = try workspace.repair.append(workspace.allocator, c.src, code);
    var ds: diag.List = .{ .arena = scratch, .trial = true };
    var warnings: diag.List = .{ .arena = scratch, .trial = true };
    var type_diags: diag.List = .{ .arena = scratch, .trial = true };
    var p: parser.Parser = .{ .arena = scratch, .src = &src, .tokens = lexed.tokens, .diags = &ds, .std_source = src.in_std };
    const block = p.parseBlock(lexed.tokens[0], "replacement", "replacement") catch |err| switch (err) {
        error.Syntax => return .{ .code = "syntax" },
        else => |e| return e,
    };
    if (ds.items.items.len != 0) return .{ .code = "syntax" };
    var file = c.file.*;
    file.range_draws = p.found.range_draws.items;
    file.drain_ranges = p.found.drain_ranges.items;
    file.powers = p.found.powers.items;
    file.counters = p.found.counters.items;
    const paths = [_]?[]const u8{ edit.import, edit.import_also };
    if (paths[0] != null or paths[1] != null) {
        const binds = try scratch.dupe(?[]const u8, file.binds);
        const offsets = try scratch.dupe(?u32, file.imports);
        // As `fixOf` binds them. A name it would write in place of the last one, which
        // `text` still writes, fails the check.
        for (paths) |path| if (path) |name| {
            const m = file.modules.find(name).?;
            binds[m] = (try c.file.fixModule(scratch, m)).name;
            offsets[m] = base;
        };
        file.binds = binds;
        file.imports = offsets;
    }
    var job: jobs.Job = undefined;
    var types: Types = undefined;
    const table = try jobs.discard(c.table, scratch, &types, &job, &type_diags);
    types.arena = scratch;
    // Some locals carry indices of earlier diagnostics that a later use updates.
    try ds.items.appendSlice(scratch, c.diags.items.items);
    try warnings.items.appendSlice(scratch, c.warnings.items.items);
    const before = try loops.snapshotIn(c, null, scratch);
    const was = .{ c.src, c.file, c.diags, c.warnings, c.table, c.statement.after };
    defer {
        c.src, c.file, c.diags, c.warnings, c.table, c.statement.after = was;
        // The original lists still have room for all original entries.
        loops.rollback(c, before, null) catch unreachable;
    }
    c.src = &src;
    c.file = &file;
    c.diags = &ds;
    c.warnings = &warnings;
    c.table = &table;
    c.ownership.met_err = false;
    var failure: ?RepairFailure = null;
    checking: for (block.stmts, 0..) |s, i| {
        c.statement.after = if (i + 1 < block.stmts.len) block.stmts[i + 1 ..] else was[5];
        _ = try c.stmt(s);
        for (ds.items.items[before.saved.diags..]) |d| {
            if (d.warning) continue;
            const at = if (std.mem.eql(u8, src.name, d.file) and d.line <= src.line_starts.len)
                src.line_starts[d.line - 1] + d.col - 1
            else
                0;
            failure = .{ .code = d.name, .at = if (at >= base + 3) at - (base + 3) else null };
            break :checking;
        }
        if (type_diags.items.items.len != 0 or c.ownership.met_err) return .{ .code = "unchecked" };
        if (warnings.items.items.len > before.saved.warnings) return .{ .code = "unchecked" };
        if (file.typed != null and s == .local and try missing(c, s.local, null) != .shown)
            return .{ .code = "untyped-local" };
    }
    // The input prefix is already subject to the package layout check. Only
    // new or changed type slots could introduce a layout error with the edit.
    if (types.typeSlice().len > job.prefix or job.edits.items.len != 0) {
        const decls = try @import("../checker.zig").layoutDecls(scratch, &table);
        // layoutDecls already recorded the full input scan. Layout now reads
        // only this private copy, including indices local to the trial, not
        // the module declarations that containment tracks after freezing.
        const reads = C.Reads.current;
        C.Reads.current = null;
        defer C.Reads.current = reads;
        C.layOut(decls);
        for (job.prefix..decls.len) |i| {
            if (C.tooBig(decls, Type.ofNamed(@intCast(i)))) return .{ .code = "type-too-big" };
        }
        for (job.edits.items) |i| {
            if (C.tooBig(decls, Type.ofNamed(i))) return .{ .code = "type-too-big" };
        }
    }
    return failure;
}

/// The type each of `sites` lacks, by `missing`, each checked as a statement where the
/// checker is, in order, so that one sees the names those before it declare; then every
/// change the checks made is undone (`loops.snapshot`), what they reported dropped. The
/// statements are checked as text after the file's own, so no offset of the file's moves.
/// Null for one that doesn't parse, shows its type, or has an error.
fn trial(c: *Checker, sites: []const Site, body_end: bool) ![]?Typing {
    const out = try c.arena.alloc(?Typing, sites.len);
    @memset(out, null);
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(c.arena, c.src.text);
    const bases = try c.arena.alloc(u32, sites.len);
    for (sites, bases) |s, *b| {
        try text.append(c.arena, '\n');
        b.* = @intCast(text.items.len);
        try text.appendSlice(c.arena, s.text);
    }
    const lined: diag.Source = try .init(c.arena, c.src.name, text.items);
    const src = try c.arena.create(diag.Source);
    src.* = c.src.*;
    src.text = lined.text;
    src.line_starts = lined.line_starts;
    // Copies of the lists, not empty ones: a local holds the index of an error or a
    // warning it may change (`unset_error`, `views.taken_over`), and the checks change
    // the copy.
    var diags: diag.List = .{ .arena = c.arena, .trial = true };
    try diags.items.appendSlice(c.arena, c.diags.items.items);
    var warnings: diag.List = .{ .arena = c.arena, .trial = true };
    try warnings.items.appendSlice(c.arena, c.warnings.items.items);
    const before = try loops.snapshot(c, null);
    var storage: std.heap.ArenaAllocator = .init(arena_backing.allocator);
    defer storage.deinit();
    const scratch = storage.allocator();
    var job: jobs.Job = undefined;
    var types: @import("types.zig").Types = undefined;
    const was = .{ c.src, c.diags, c.warnings, c.table };
    var type_diags: diag.List = .{ .arena = c.arena, .trial = true };
    const table = try jobs.discard(c.table, scratch, &types, &job, &type_diags);
    defer c.table = was[3];
    c.table = &table;
    c.src = src;
    c.diags = &diags;
    c.warnings = &warnings;
    if (body_end) for (c.locals.items, 0..) |*l, i| if (l.hidden) {
        l.hidden = for (c.locals.items, 0..) |o, j| {
            if (j != i and std.mem.eql(u8, o.name, l.name)) break true;
        } else false;
    };
    for (sites, bases, out) |s, b, *o| {
        const lexed = try lexer.tokenize(c.arena, s.text);
        for (lexed.tokens) |*t| {
            t.start += b;
            t.end += b;
        }
        const l = (try parser.parseLocalAlone(c.arena, src, lexed.tokens, &diags)) orelse continue;
        _ = try c.stmt(.{ .local = l });
        if (try narrowingEnded(c, l.value.?)) continue;
        // `try` where the function can't pass an error up has its error, which the fix
        // that writes it says how to mend: its value has the type, and the local has it
        // for the statements after it.
        const as: ?Type = as: {
            const local = localOf(c, l) orelse break :as null;
            const bound = local.bound orelse break :as null;
            if (local.type != .err or bound.value.kind != .@"try") break :as null;
            const t = bound.value.kind.@"try".operand.type;
            if (!t.isUnion()) break :as null;
            local.type = t.unionValue();
            break :as local.type;
        };
        switch (try missing(c, l, as)) {
            .type => |m| o.* = .{ .text = m.text, .imports = m.imports, .bytes = if (m.bytes) |p| .{ .start = p.start - b, .end = p.end - b, .text = p.text } else null },
            else => {},
        }
    }
    c.src = was[0];
    c.diags = was[1];
    c.warnings = was[2];
    c.table = was[3];
    try loops.rollback(c, before, null);
    return out;
}

/// Whether `v`'s place, taken, borrowed or copied, was narrowed by a test whose narrowing
/// ended before here: where a fix binds it, before the end, its type isn't the one it has
/// here.
fn narrowingEnded(c: *Checker, v: *const ast.Expr) !bool {
    var e = v.stripParens();
    while (true) e = switch (e.kind) {
        .give, .borrow_mut, .@"try" => |x| x.stripParens(),
        .method_call => |m| if (m.args.len == 0 and (std.mem.eql(u8, m.name.text, "clone") or std.mem.eql(u8, m.name.text, "copy"))) m.object.stripParens() else break,
        else => break,
    };
    const p = (try c.pathOf(e)).narrowable();
    if (p.local == null) return false;
    for (c.flow.notes.items) |n| if (n.ended != null and n.path.eql(p)) return true;
    return false;
}

/// `name` with type `ty` written after it, as the file writes it at `at`, for a fix's `let`
/// whose value is `value`, where the type is the value's at another place than the fix's,
/// as before a narrowing ended, which `typeFixes` doesn't see: `name` alone where the value
/// starts with the type, or the type needs an import or can't be written.
pub fn typedName(c: *Checker, name: []const u8, ty: Type, value: []const u8, at: u32) ![]const u8 {
    const s = (try bindingType(c, ty, value, null, at)) orelse return name;
    return if (s.imports.len > 0) name else c.print("{s}: {s}", .{ name, s.text });
}

/// A `let` or `var` a repair writes, typed where the repair is built, from the type its
/// producer knows the value has, by the rule a file's locals follow: one text for the
/// fix's words and its edit, with the modules the type names that the file doesn't import.
pub const Binding = struct {
    /// As `let y: f64 = half(x)`, or untyped where the value shows its type or the type
    /// can't be written.
    text: []const u8,
    imports: []const []const u8 = &.{},

    /// The edit that writes it in place of `start..end`, with the imports its type needs.
    pub fn edit(b: Binding, start: u32, end: u32) Checker.Edit {
        return (Spelling{ .text = "", .imports = b.imports }).forEdit(.{ .start = start, .end = end, .text = b.text, .typed = true });
    }

    /// Adds the imports its type needs to `e`'s, where `e` has room for them: whether it had.
    pub fn importInto(b: Binding, e: *Checker.Edit) bool {
        var have: [2]?[]const u8 = .{ e.import, e.import_also };
        for (b.imports) |m| {
            if (std.mem.eql(u8, have[0] orelse "", m) or std.mem.eql(u8, have[1] orelse "", m)) continue;
            const slot = for (&have) |*h| {
                if (h.* == null) break h;
            } else return false;
            slot.* = m;
        }
        e.import, e.import_also = have;
        return true;
    }
};

/// `keyword name = value`, `value` (after `try`, as written) of type `ty`, typed as a
/// local written at `at` would be: by the alias `checked`, the value checked, is declared
/// with, where it is known (see `spelling`).
pub fn binding(c: *Checker, keyword: []const u8, name: []const u8, ty: Type, value: []const u8, checked: ?*const C.Expr, at: u32) !Binding {
    const s = (try bindingType(c, ty, value, checked, at)) orelse return .{ .text = try c.print("{s} {s} = {s}", .{ keyword, name, value }) };
    return .{ .text = try c.print("{s} {s}: {s} = {s}", .{ keyword, name, s.text, value }), .imports = s.imports };
}

/// The type a local of value `value`, of type `ty`, shows after its name, as the file
/// writes it at `at`, by the alias of `checked`, the value checked, where it has one; null
/// where the value shows it (see `missing`) or it can't be written.
pub fn bindingType(c: *Checker, ty: Type, value: []const u8, checked: ?*const C.Expr, at: u32) !?Spelling {
    if (ty == .err) return null;
    const v = if (std.mem.startsWith(u8, value, "try ")) value["try ".len..] else value;
    if (ty == .string and v.len > 0 and v[0] == '"') return null;
    if (ty == .bool and (std.mem.eql(u8, v, "true") or std.mem.eql(u8, v, "false"))) return null;
    if (try shows(c, v, at, ty, false)) return null;
    return spelling(c, ty, checked, at, null);
}

test findLets {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    const none: Site = .{ .in = .words, .at = 0, .name_end = 0, .text = "" };
    // In words: any untyped one, but `for let`'s item and a comparison.
    var sites: std.ArrayList(Site) = .empty;
    const words = "let y = f(x), then for let x = g() {, var i = n, then for i > 0, let z: u32 = 1, let w == v, outlet q = 1";
    try findLets(a, &sites, none, words, 0, words.len, false);
    try std.testing.expectEqual(2, sites.items.len);
    try std.testing.expectEqualStrings("let y = f(x), then for let x = g() {, var i = n, then for i > 0, let z: u32 = 1, let w == v, outlet q = 1", sites.items[0].text);
    try std.testing.expectEqualStrings("let y", words[sites.items[0].at..sites.items[0].name_end]);
    try std.testing.expectEqualStrings("var i", words[sites.items[1].at..sites.items[1].name_end]);
    // None in a string.
    sites.clearRetainingCapacity();
    const quoted = "let y = shout(\"let q = k\")";
    try findLets(a, &sites, none, quoted, 0, quoted.len, false);
    try std.testing.expectEqual(1, sites.items.len);
    // In code: one that starts a line, its statement the rest of the line.
    sites.clearRetainingCapacity();
    const code = "    let y = half(x)\n    f(let_go = 1)\n    return y * y\n";
    try findLets(a, &sites, none, code, 0, code.len, true);
    try std.testing.expectEqual(1, sites.items.len);
    try std.testing.expectEqualStrings("let y = half(x)", sites.items[0].text);
}

test declares {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    // "let a = 1\nlet b = 2\n" with a line written above the second: its name is in the
    // piece's text, the second's isn't.
    const edit = [_]diag.Piece{.{ .start = 10, .end = 10, .text = "let n = 0\n" }};
    try std.testing.expect(try declares(a, 14, &edit));
    try std.testing.expect(!try declares(a, 24, &edit));
    try std.testing.expect(!try declares(a, 4, &edit));
}

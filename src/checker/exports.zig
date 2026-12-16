//! Check C exports: function signatures, struct fields, constants and their C names.
//! The checked records supply the native ABI and the public C header. The parser has reported
//! `export` where it can't go: on a function attached to a type, a generic function or
//! struct, a test, an enum or an interface.
//!
//! One of our types that isn't an `export struct` crosses as a handle: C holds the address
//! of a value on the heap, which a result of the library's put there, as an opaque struct.

const Infos = @import("tables.zig").Infos;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const Unit = @import("../checker.zig").Unit;
const report = @import("../checker.zig").report;
const isTestFile = @import("declarations.zig").isTestFile;
const Signature = @import("tables.zig").Signature;
const ofDep = @import("tables.zig").ofDep;
const sameModule = @import("tables.zig").sameModule;
const Types = @import("types.zig").Types;
const TypeInfo = @import("types.zig").TypeInfo;
const typeNameIn = @import("types.zig").typeNameIn;
const spelledIn = @import("written_types.zig").spelledIn;
const lastName = @import("tables.zig").lastName;
const inExport = @import("c_names.zig").inExport;
const Consts = @import("tables.zig").Consts;

/// An `export fn` of the package being built, by index in `sigs`, and what C sees of it.
pub const Exported = struct { sig: u32, info: C.Export };

/// A C entry that supplies real I/O. Every package checks its own entries, even
/// when built as a dependency, where none of them is a root of this image.
pub const IoExport = struct {
    src: *const diag.Source,
    sig: u32,

    pub fn belongsTo(x: IoExport, src: *const diag.Source) bool {
        return !src.in_std and x.src.package == src.package;
    }
};

/// Checks the signature and the names of each `export fn`, and gives those of the package
/// being built: each is a root of what is reached, as `main` is (design/build.md,
/// Compilation). `sigs` are in the order of the units' functions.
pub fn exports(arena: Allocator, diags: *diag.List, types: *const Types, units: []const Unit, sigs: []const Signature, first_fn: u32) !struct { roots: []const Exported, io: []const IoExport } {
    var io_exports: std.ArrayList(IoExport) = .empty;
    var list: std.ArrayList(Exported) = .empty;
    // The first `export fn` of each name in each package, by index in `sigs`: C has one name
    // space, and a dependency's are its own library's, not this one's.
    var names: std.StringHashMapUnmanaged(u32) = .empty;
    // The type each name in the header stands for: of its types too.
    var header_types: std.StringHashMapUnmanaged(u32) = .empty;
    try structs(arena, diags, types, &header_types);
    var k = first_fn;
    for (units) |unit| for (unit.file.decls) |decl| if (decl == .func) {
        const i = k;
        k += 1;
        const f = decl.func;
        const at = f.exported orelse continue;
        const sig = sigs[i - first_fn];
        const src = unit.src;
        // One of a test file is its tests' own, and one of `std` `std`'s, which C reaches only
        // through a pointer: no header names it, and it is no symbol (design/c-abi.md, Being called from C), so it takes no name of the package's or the C library's.
        const testing = isTestFile(src) or src.in_std;
        const pkg = types.packages.get(src.package);
        const header = !testing and ownHeader(src, pkg);
        var ok = testing or try namesOk(diags, src, pkg, f, header);
        const key = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ if (src.isProgram()) src.module else if (pkg) |p| p.name else "", f.name.text });
        if (testing) {} else if (names.get(key)) |first| {
            const other = sigs[first - first_fn];
            try report(diags, src, f.name.start, "export-name", try diags.print("C calls an `export fn` by its name, and `{s}` is already one, at {s}:{d}", .{ f.name.text, other.src.name, other.line }), "rename one of them: the package's `export fn`s share C's one name space");
            ok = false;
        } else try names.put(arena, key, i);
        // The `io` its last parameter declares is C's call's to give, not C's to pass.
        const io = sig.params.len > 0 and types.isIo(sig.params[sig.params.len - 1].type);
        if (io and !try ioOk(diags, src, pkg, f, header)) ok = false;
        const passed = sig.params.len - @intFromBool(io);
        const params = try arena.alloc(C.Export.Param, passed);
        for (f.params[0..passed], sig.params[0..passed], params) |p, sp, *out| {
            out.* = try paramKind(arena, diags, types, src, p, sp) orelse {
                ok = false;
                continue;
            };
            const lc = src.lineCol(p.name.start);
            out.at = .{ .file = src.name, .line = lc.line, .col = lc.col };
            if (header and !try shown(diags, types, src, p.type_name.start, sp.type, &header_types)) ok = false;
        }
        const ret = try resultKind(arena, diags, types, src, f, sig);
        if (ret == null) ok = false;
        if (header and sig.ret != null and !try shown(diags, types, src, f.ret.?.start, sig.ret.?, &header_types)) ok = false;
        if (!ok) continue;
        if (io and header) try io_exports.append(arena, .{ .src = src, .sig = i });
        if (ofDep(src)) continue;
        var doc = try docOf(arena, src.text, at);
        // A mark may sit between the function and its documentation, as in `kova doc`.
        var mark = f.marks.len;
        while (doc.len == 0 and mark > 0) {
            mark -= 1;
            doc = try docOf(arena, src.text, f.marks[mark].start);
        }
        const name_at = src.lineCol(f.name.start);
        try list.append(arena, .{ .sig = i, .info = .{
            .doc = doc,
            .at = .{ .file = src.name, .line = name_at.line, .col = name_at.col },
            .line_text = src.lineText(name_at.line),
            .header = header,
            .params = params,
            .io = io,
            .ret = ret.?,
        } });
    };
    return .{ .roots = list.items, .io = io_exports.items };
}

/// Checks each `export const` (design/c-abi.md, Being called from C) and gives those of the
/// package being built's public modules, which its header defines, in the order declared:
/// an integer of a fixed width, in a public module and no test file, whose name starts with
/// the package's in capitals and `_` and is no macro of C's or POSIX's headers, and whose
/// value and type are of no `c::` name. `library` names a directory with no `kova.toml`.
/// A name not spelled as a constant's has had its error (`checkConstName`).
pub fn constants(arena: Allocator, diags: *diag.List, types: *const Types, consts: *const Consts, library: []const u8) ![]const C.ExportConst {
    var list: std.ArrayList(C.ExportConst) = .empty;
    // The first `export const` of each name in each package's header, by index in `consts`.
    var names: std.StringHashMapUnmanaged(u32) = .empty;
    for (consts.local(), consts.frozen.len..) |ct, k| {
        const at = ct.decl.exported orelse continue;
        const src = ct.src;
        const name = ct.decl.name;
        if (ct.decl.name_reported or !ast.isConstantName(name.text)) continue;
        if (isTestFile(src)) {
            try report(diags, src, at, "export-place", "a test file's constants are its tests' own, and no header is built from them", "move the constant to a file that isn't a test file, or remove `export`");
            continue;
        }
        const pkg = types.packages.get(src.package);
        const package = if (pkg) |p| p.name else library;
        const header = try diags.print("{s}.h", .{package});
        if (!ownHeader(src, pkg)) {
            try report(diags, src, at, "export-place", try diags.print("an `export const` is a line of the library's header, {s}, which holds only what the public modules declare, and `{s}` isn't one of them", .{ header, src.module }), "list its module in `public` in `kova.toml`, or remove `export`");
            continue;
        }
        var ok = true;
        const written = ct.decl.type_name;
        const t = ct.type;
        if (written != null and std.mem.startsWith(u8, written.?.text, "c::")) {
            try inExport(diags, src, types, written.?, t, try diags.print("`{s}` is an `export const` {s} defines, of type `{s}`", .{ name.text, header, written.?.text }), header, false);
            ok = false;
        } else if (t != .err and (!t.isInt() or t == .usize or t == .isize)) {
            const tn = try typeNameIn(arena, types.typeSlice(), t, src);
            const message = try diags.print("an `export const` is an integer of a fixed width, `i8` to `i64` or `u8` to `u64`, which the header defines in its C type, and `{s}` is {f}{s}", .{ name.text, diag.an(tn), if (t == .usize or t == .isize) ", whose width is the target's: C's `#if` reads no `size_t`" else "" });
            const fix = switch (t) {
                .usize, .isize => try diags.print("declare it `{s}`, and convert it where a `{s}` is wanted, `{s}({s})`", .{ if (t == .usize) "u64" else "i64", tn, tn, name.text }),
                .bool => try diags.print("declare it an integer, as `export const {s}: u8 = {d}`, or remove `export`", .{ name.text, @intFromBool(if (ct.value) |v| v.type != .bool or v.kind.bool else true) }),
                .string => "remove `export`, and give C the text from an `export fn` that fills its buffer, `out: mut []u8`, and returns the length",
                else => "remove `export`, and give C the value from an `export fn` that returns it",
            };
            try report(diags, src, written.?.start, "export-type", message, fix);
            ok = false;
        }
        if (ct.c_from) |from| {
            const through = if (from.through) |n| try diags.print(" through `{s}`", .{n}) else "";
            try report(diags, src, ct.decl.value.start, "c-in-export", try diags.print("`{s}` is an `export const`, and its value reads `c::{s}`{s}, a name of this package's `c.h`, whose value may differ by target, and {s} is one file for every target", .{ name.text, from.name, through, header }), try diags.print("remove `export`: C's callers read `{s}` from the C header that defines it; or write the number itself, where it is the same on every target", .{from.name}));
            ok = false;
        }
        // A macro has no scope: one of another header's of the same name is a second
        // definition of it.
        const prefix = try std.fmt.allocPrint(arena, "{s}_", .{package});
        for (prefix) |*ch| ch.* = if (std.ascii.isAlphanumeric(ch.*)) std.ascii.toUpper(ch.*) else '_';
        if (std.mem.eql(u8, name.text, prefix)) {
            try report(diags, src, name.start, "export-name", try diags.print("an `export const` is a macro in {s}, and a macro has no scope, so its name is the package's, `{s}`, then a word, and `{s}` has no word after it", .{ header, prefix, name.text }), try diags.print("add a word after `{s}` that says what it is, as `{s}OK`, and to each use of it", .{ prefix, prefix }));
            ok = false;
        } else if (!std.mem.startsWith(u8, name.text, prefix)) {
            try report(diags, src, name.start, "export-name", try diags.print("an `export const` is a macro in {s}, and a macro has no scope, so its name starts with the package's, `{s}`, and `{s}` doesn't", .{ header, prefix, name.text }), try diags.print("rename it `{s}{s}`, and each use of it", .{ prefix, name.text }));
            ok = false;
        } else if (cMacro(name.text)) {
            try report(diags, src, name.start, "export-name", try diags.print("`{s}` is a macro of C's or POSIX's headers, and an `export const` is a macro in {s}: a C file that includes both would define it twice", .{ name.text, header }), "rename it, and each use of it, to a name no C header defines");
            ok = false;
        }
        const key = try diags.print("{s}\x00{s}", .{ package, name.text });
        if (names.get(key)) |first| {
            const other = consts.at(first).*;
            // One of its module has had its error (`duplicate-constant`).
            if (sameModule(src, other.src)) continue;
            try report(diags, src, name.start, "export-name", try diags.print("{s} would define `{s}` twice: an `export const` of this name is at {s}:{d}, and C has one name space for macros", .{ header, name.text, other.src.name, other.line }), "rename one of them");
            ok = false;
        } else try names.put(arena, key, @intCast(k));
        if (!ok or ofDep(src)) continue;
        const value = ct.value orelse continue;
        if (value.type == .err) continue;
        // A mask written in hex reads as one in the header too.
        const literal = ct.decl.value.stripParens();
        const hex = literal.kind == .int and std.mem.startsWith(u8, src.text[literal.start..], "0x");
        try list.append(arena, .{ .name = name.text, .type = t, .value = value.kind.int, .hex = hex, .doc = try docOf(arena, src.text, at) });
    }
    return list.items;
}

/// Whether `name` is a macro of C's or POSIX's headers (`c_macros.txt`).
fn cMacro(name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, c_macros, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, line, name)) return true;
    return false;
}

const c_macros = @embedFile("c_macros.txt");

test cMacro {
    for ([_][]const u8{ "EOF", "TIME_UTC", "INT_MAX", "EAGAIN", "O_RDONLY" }) |n| try std.testing.expect(cMacro(n));
    for ([_][]const u8{ "RING_OK", "TIME_ZONE_UTC", "INT" }) |n| try std.testing.expect(!cMacro(n));
}

/// Whether the names C sees of `f`, its own and its parameters', are names in C: none that C
/// or C++ reserves (`cReserved`), which the header couldn't declare, no `main`, and no
/// parameter named as the length C passes beside another; and, for `f` of a public module,
/// whose entry is a global symbol of its name, no name of the C library's (`CLibrary`). Each
/// that isn't is reported.
fn namesOk(diags: *diag.List, src: *const diag.Source, pkg: ?*const @import("tables.zig").Package, f: ast.Fn, global: bool) !bool {
    var ok = true;
    if (std.mem.eql(u8, f.name.text, "main")) {
        try report(diags, src, f.name.start, "export-name", "`main` is where a C program starts, so no library gives C a `main`", "rename it");
        ok = false;
    } else if (cReserved(f.name.text)) |why| {
        try report(diags, src, f.name.start, "export-name", try diags.print("C calls an `export fn` by its name, and `{s}` is {s}, so the header can't declare it", .{ f.name.text, why }), "rename it");
        ok = false;
    } else if (if (global) CLibrary.of(f.name.text) else null) |why| {
        const prefix = if (pkg) |p| p.name else if (std.mem.lastIndexOfScalar(u8, src.module, ':')) |k| src.module[k + 1 ..] else src.module;
        const renamed = try diags.print("{s}_{s}", .{ prefix, f.name.text });
        const fix = if (prefix.len > 0 and CLibrary.of(renamed) == null)
            try diags.print("rename it with the library's own prefix, as `{s}`", .{renamed})
        else
            "rename it with a different library prefix; avoid C library names and the prefixes `posix_` and `pthread_`";
        try report(diags, src, f.name.start, "export-name", try diags.print("`{s}` {f}", .{ f.name.text, why }), fix);
        ok = false;
    }
    for (f.params) |p| {
        if (cReserved(p.name.text)) |why| {
            try report(diags, src, p.name.start, "export-name", try diags.print("the header names each parameter of an `export fn`, and `{s}` is {s}", .{ p.name.text, why }), "rename it");
            ok = false;
        }
        if (!std.mem.endsWith(u8, p.name.text, "_len")) continue;
        const stem = p.name.text[0 .. p.name.text.len - "_len".len];
        for (f.params) |q| if (std.mem.eql(u8, q.name.text, stem) and lengthTaken(q)) {
            try report(diags, src, p.name.start, "export-name", try diags.print("C passes `{s}` as a pointer and its length, `{s}`, which is this parameter's name", .{ stem, p.name.text }), "rename this parameter");
            ok = false;
        };
    }
    return ok;
}

/// Whether C may pass parameter `q` with its length: by its type as written, `String` or a
/// slice, which the types confirm later.
fn lengthTaken(q: ast.Param) bool {
    return std.mem.eql(u8, q.type_name.text, "String") or std.mem.startsWith(u8, q.type_name.text, "[]");
}

/// What crosses to C by value: a number or a `bool`.
pub fn scalar(t: Type) bool {
    return switch (t) {
        .u8, .u16, .u32, .u64, .usize, .i8, .i16, .i32, .i64, .isize, .f32, .f64, .bool => true,
        else => false,
    };
}

/// Whether `t` is an `export struct`, or a C struct, which cross by value with C's layout.
pub fn exportStruct(types: *const Types, t: Type) bool {
    const i = t.namedIndex() orelse return false;
    return types.typeAt(i).exported or types.typeAt(i).c_record != null;
}

/// The struct or enum C holds a handle to where a value of type `t` crosses, by index: one a
/// package declares, with no type parameters, not an `export struct`, which crosses by value.
/// Null for any other type.
fn handleOf(types: Infos, t: Type) ?u32 {
    const i = t.namedIndex() orelse return null;
    const info = infoAt(types, i).*;
    if (info.src.in_std or info.generic != null or info.param or info.iface != null or info.exported or info.c_record != null) return null;
    return i;
}

/// Of `t`, a handle's type or an optional of one, its index (see `handleOf`).
pub fn optionalHandle(types: Infos, t: Type) ?u32 {
    if (t.isOptional()) return if (t.depth() == 1) handleOf(types, t.item()) else null;
    return handleOf(types, t);
}

/// The fix where C can't pass a type: what it can.
pub const what_c_passes = "take numbers, `bool`, `String`, slices of numbers, an `export struct`, or a struct or an enum of this package, which C holds as a handle; each but `String` may be borrowed with `mut` to change";

/// How C passes `p`, or null when it can't, which is reported. Its place is left to set.
fn paramKind(arena: Allocator, diags: *diag.List, types: *const Types, src: *const diag.Source, p: ast.Param, sp: Signature.Param) !?C.Export.Param {
    const t = sp.type;
    if (t == .err) return null;
    const own = if (p.mode) |m| m.kind == .own else false;
    if (optionalHandle(types.typeSlice(), t) != null) {
        const optional = t.isOptional();
        if (optional and sp.mut) {
            const plain = p.type_name.text[std.mem.indexOfScalar(u8, p.type_name.text, '?').? + 1 ..];
            try report(diags, src, p.mode.?.start, "export-type", try diags.print("the body borrows a handle from C with `mut` to change the value it points to, and C keeps the pointer itself, so the body can't make `{s}` null", .{p.name.text}), try diags.print("take `{s}: mut {s}`, which panics at the entry on NULL, or `{s}: {s}` to read one that may be NULL; to give C a new handle or none, return `{s}`", .{ p.name.text, plain, p.name.text, p.type_name.text, p.type_name.text }));
            return null;
        }
        return .{ .at = undefined, .kind = .handle, .mode = if (own) .own else if (sp.mut) .mut else .borrow, .optional = optional };
    }
    if (own) {
        // `own` on plain data has had its error, `own-plain`.
        if (!sp.own) return null;
        try report(diags, src, p.mode.?.start, "export-type", try diags.print("C gives up only a handle, one of our structs or enums, and `{s}` isn't one", .{p.type_name.text}), try diags.print("take it borrowed, `{s}: {s}`, and copy what the body keeps", .{ p.name.text, p.type_name.text }));
        return null;
    }
    // A raw pointer crosses as it is: a context the function hands back, or what it keeps.
    if (types.pointee(if (t.isOptional() and t.depth() == 1) t.item() else t) != null) {
        if (!sp.mut) return .{ .at = undefined, .kind = .raw, .optional = t.isOptional() };
        try report(diags, src, p.mode.?.start, "export-type", try diags.print("C passes a raw pointer as it is, and `mut` would pass the address of `{s}`", .{p.name.text}), try diags.print("take `{s}: {s}`", .{ p.name.text, p.type_name.text }));
        return null;
    }
    if (scalar(t) or exportStruct(types, t)) return .{ .at = undefined, .kind = if (sp.mut) .pointer else .value };
    if (t == .string) {
        if (!sp.mut) return .{ .at = undefined, .kind = .string };
        try report(diags, src, p.name.start, "export-type", "an `export fn` can't borrow a `String` from C to change it: what it borrows from C to write is a buffer", try diags.print("take `{s}: mut []u8` to fill C's buffer, or `{s}: String` to read", .{ p.name.text, p.name.text }));
        return null;
    }
    if (types.sliceItem(t)) |item| {
        if (scalar(item)) return .{ .at = undefined, .kind = if (sp.mut) .mut_slice else .slice, .item = item };
        try report(diags, src, p.type_name.start, "export-type", try diags.print("C passes a slice of numbers or `bool` only, and `{s}` holds `{s}`", .{ p.type_name.text, try typeNameIn(arena, types.typeSlice(), item, src) }), what_c_passes);
        return null;
    }
    if (!sp.mut and t.isOptional() and types.sliceItem(t.item()) == .u8) {
        // This changes the types in the body and at Kova call sites too, so give the
        // migration in words rather than editing the signature alone.
        const name = p.name.text;
        const fix = try diags.print("write `{s}: ?Ptr<u8>, {s}_len: usize` for a C buffer that may be NULL; use `import std::ptr`, test `{s}` for `null`, then copy the bytes with `ptr::read_bytes({s}, {s}_len)`", .{ name, name, name, name, name });
        try report(diags, src, p.type_name.start, "not-built", "an `export fn` cannot take `?[]u8`: the C entry point does not turn a nullable buffer into an optional slice", fix);
        return null;
    }
    try unsupported(arena, diags, types, src, p.type_name.start, t, .{ .name = p.name.text, .mut = sp.mut });
    return null;
}

/// How C is given what `f` returns, or null when it can't be, which is reported.
fn resultKind(arena: Allocator, diags: *diag.List, types: *const Types, src: *const diag.Source, f: ast.Fn, sig: Signature) !?C.Export.Ret {
    const t = sig.ret orelse return .value;
    if (t == .err or scalar(t) or exportStruct(types, t)) return .value;
    if (sig.view == null) if (optionalHandle(types.typeSlice(), t) != null) return if (t.isOptional()) .optional else .handle;
    const at = f.ret.?.start;
    if (t.isUnion()) {
        const v = t.unionValue();
        const fix = if (v == .void) "return a status C reads, as `i32`, 0 for success" else try diags.print("return a status C reads, as `i32`, 0 for success, and give the value through a `mut` parameter, as `out: mut {s}`", .{try typeNameIn(arena, types.typeSlice(), v, src)});
        try report(diags, src, at, "export-type", try diags.print("an `export fn` can't return `{s}`: C has no error union, so the function turns the error into what its C API promises", .{try typeNameIn(arena, types.typeSlice(), t, src)}), fix);
        return null;
    }
    // A `String` or a slice, as a view or not: the caller's buffer, filled (design/c-abi.md, Building and linking).
    const item: ?Type = if (t == .string) .u8 else types.sliceItem(t);
    if (sig.view != null or item != null) {
        const message = if (sig.view != null)
            "an `export fn` doesn't return a view: C would hold a pointer into what the function borrowed from it"
        else
            try diags.print("an `export fn` doesn't return `{s}`: C would hold a pointer into this library's memory, and have to give it back", .{try typeNameIn(arena, types.typeSlice(), t, src)});
        const fix = if (item) |x| fix: {
            var sig_text: std.ArrayList(u8) = .empty;
            try sig_text.print(arena, "export fn {s}(", .{f.name.text});
            for (f.params) |p| try sig_text.print(arena, "{f}, ", .{p});
            const each = if (x == .u8) "bytes" else "items";
            break :fix try diags.print("fill the caller's buffer and return the count of {s} the whole needs, which C compares with its buffer's length: `{s}out: mut []{s}) usize`", .{ each, sig_text.items, try typeNameIn(arena, types.typeSlice(), x, src) });
        } else "return a number, or write into a `mut []u8` C passes";
        try report(diags, src, at, "export-type", message, fix);
        return null;
    }
    try unsupported(arena, diags, types, src, at, t, null);
    return null;
}

/// The fix where C can't be given a type: what it can.
const what_returns = "return a number, a `bool`, an `export struct`, a struct or an enum of this package, which C gets a handle to, or nothing; give C the rest through a `mut` parameter it passes";

/// Reports `t`, which no `export fn` takes, as its parameter `param`, or returns (null), at
/// `at`.
fn unsupported(arena: Allocator, diags: *diag.List, types: *const Types, src: *const diag.Source, at: u32, t: Type, param: ?struct { name: []const u8, mut: bool }) !void {
    const name = try typeNameIn(arena, types.typeSlice(), t, src);
    const verb = if (param == null) "returns" else "takes";
    const fix = if (param == null) what_returns else what_c_passes;
    // A function C passes: a C function pointer, of an `export fn` type.
    if (types.funcOf(if (t.isOptional() and t.depth() == 1) t.item() else t) != null) if (param) |q| {
        const bare = if (t.isOptional()) name[1..] else name;
        return report(diags, src, at, "export-type", try diags.print("C passes a function as a pointer, which an `export fn` type says, and `{s}` is a function value of this language, which C can't call", .{name}), try diags.print("take `{s}: ?export {s}`, the type of an `export fn` C can call, and call it with `ptr::call({s}, …)`", .{ q.name, bare, q.name }));
    };
    if (t.isOptional()) {
        return report(diags, src, at, "not-built", try diags.print("an `export fn` that {s} `{s}`, which C sees as a pointer that may be NULL, is not built yet", .{ verb, name }), fix);
    }
    // A raw pointer, an `export fn` type's included, as a result.
    if (types.pointee(t) != null) return report(diags, src, at, "not-built", try diags.print("an `export fn` that {s} `{s}`, which C sees as a pointer, is not built yet", .{ verb, name }), fix);
    if (types.listOf(t)) |l| {
        const item = try typeNameIn(arena, types.typeSlice(), l.item, src);
        const message = try diags.print("C has no `List`: a list's items cross as a slice, a pointer and a length, and this `export fn` {s} `{s}`", .{ verb, name });
        const p = if (param) |q| q.name else return report(diags, src, at, "export-type", message, try diags.print("take a `mut []{s}` C fills, and return the count of items written", .{item}));
        // A list C hands back to a callback, as its `void *` context, is held in a struct.
        var holder: std.ArrayList(u8) = .empty;
        var words = std.mem.tokenizeScalar(u8, p, '_');
        while (words.next()) |w| try holder.print(arena, "{c}{s}", .{ std.ascii.toUpper(w[0]), w[1..] });
        return report(diags, src, at, "export-type", message, try diags.print("take `{s}: []{s}` for its items, or `{s}: mut []{s}` to change them; for a context C hands back to a callback, a struct that holds the list, `struct {s} {{ items: {s} }}`, taken as `{s}: {s}{s}`", .{ p, item, p, item, holder.items, name, p, if (param.?.mut) "mut " else "", holder.items }));
    }
    if (types.capability(t)) |k| {
        const q = param orelse return report(diags, src, at, "export-type", try diags.print("an `export fn` can't return `{s}`: C holds no capability", .{name}), what_returns);
        // An `io` before the last parameter has had its error (`parameter-order`, or
        // `second-capability` before a `cpu`).
        if (k == .io) return;
        return report(diags, src, at, "export-type", try diags.print("C's call of an `export fn` gives it only the `io` it declares last, and `{s}` is `{s}`", .{ q.name, name }), try diags.print("take `io: std::Io` last in its place, and derive `let {s} = io.cpu()` in the body", .{q.name}));
    }
    const i = t.namedIndex() orelse return report(diags, src, at, "export-type", try diags.print("C can't be given `{s}`", .{name}), fix);
    const info = types.typeAt(i).*;
    if (info.func != null) {
        return report(diags, src, at, "export-type", try diags.print("a function pointer given to C is not in the first version, and this `export fn` {s} `{s}`", .{ verb, name }), "call the function in the body, and take or return what it works on");
    }
    if (types.mapOf(t) != null or types.setOf(t) != null) {
        return report(diags, src, at, "export-type", try diags.print("a `{s}` crossing to C is not in the first version", .{name}), fix);
    }
    if (info.array != null) {
        return report(diags, src, at, "export-type", try diags.print("C passes an array as a pointer and a length, and `{s}` is a fixed size", .{name}), "take a slice, `[]T`, or `mut []T` to change the items");
    }
    const holder = if (param == null) "return that struct" else "take that struct";
    if (info.generic != null and !info.src.in_std) {
        return report(diags, src, at, "export-type", try diags.print("the header names the type of a handle once, and `{s}` is an instance of a generic type", .{name}), try diags.print("hold it in a field of a struct with no type parameters, and {s}", .{holder}));
    }
    try report(diags, src, at, "export-type", try diags.print("C holds a handle to a struct or an enum of this package, and `{s}` is `std`'s", .{name}), try diags.print("hold it in a field of a struct of this package, and {s}", .{holder}));
}

pub const finiteLayoutFix = "keep the `export struct` finite, with numbers, `bool` or other finite `export struct`s; if C needs the recursive value, keep it in a separate Kova type and name that type directly in `export fn` signatures: C sees an opaque pointer";

/// Checks each `export struct`'s fields, which C reads by value, and records the name the
/// header gives each of a public module of the package being built in `names`; a
/// dependency's of a public module, which its own header defines, has its `c::` names
/// reported (`c-in-export`).
fn structs(arena: Allocator, diags: *diag.List, types: *const Types, names: *std.StringHashMapUnmanaged(u32)) !void {
    for (types.allTypes().local, types.frozen.len..) |info, i| {
        if (!info.exported) continue;
        const src = info.src;
        // GNU C (and Kova) gives an empty struct no bytes, C++ one: no layout agrees.
        if (info.fields.len == 0) {
            try report(diags, src, info.decl_start, "export-type", try diags.print("an `export struct` crosses to C by value, and C has no empty struct: GNU C gives one 0 bytes and C++ 1, so `{s}` has no layout both agree on", .{lastName(info.name)}), "add the fields C reads, or remove `export`: C then holds it as a handle");
        }
        if (implementsCleanup(types, Type.ofNamed(@intCast(i)))) {
            try report(diags, src, info.decl_start, "export-type", try diags.print("an `export struct` crosses to C by value, which copies it, and `{s}` implements `std::Cleanup`, which would run once for each copy", .{spelledIn(src, info.src, info.name)}), "remove `export`: C then holds it as a handle, which it gives up once, through an `own` parameter");
        }
        for (info.fields) |field| {
            if (scalar(field.type) or (exportStruct(types, field.type) and !field.indirect)) {
                if (cReserved(field.name)) |why| try report(diags, src, field.start, "export-name", try diags.print("the header names each field of an `export struct`, and `{s}` is {s}", .{ field.name, why }), "rename it");
                continue;
            }
            if (field.type == .err) continue;
            if (@import("fn_pointers.zig").ours(types.typeSlice(), field.type) != null) {
                try report(diags, src, field.start, "not-built", try diags.print("an `export struct` holding a function pointer, `{s}: {s}`, is not built yet", .{ field.name, try typeNameIn(arena, types.typeSlice(), field.type, src) }), "hold the struct C reads to numbers, and take the callback as a parameter of an `export fn`");
                continue;
            }
            const what = if (field.indirect) "an `indirect` field, held on the heap" else try diags.print("{f}", .{diag.an(try typeNameIn(arena, types.typeSlice(), field.type, src))});
            const holder = "remove `export`: C then holds the struct as a handle, and reads it through `export fn`s";
            // A struct of the package with no type parameters may be one C reads too.
            const fix = if (handleOf(types.typeSlice(), field.type)) |k| if (!field.indirect and types.typeAt(k).variants == null)
                try diags.print("write `export struct {s}`, at {s}:{d}, if C reads its fields; or {s}", .{ lastName(types.typeAt(k).name), types.typeAt(k).src.name, types.typeAt(k).line, holder })
            else
                holder else holder;
            try report(diags, src, field.start, "export-type", try diags.print("an `export struct` crosses to C by value, with C's layout, so its fields are numbers, `bool` and other `export struct`s, and `{s}` is {s}", .{ field.name, what }), fix);
        }
        if (!ownHeader(src, types.packages.get(src.package))) continue;
        // A dependency's header is its own, which defines it all the same.
        if (ofDep(src)) {
            try cFields(diags, types, @intCast(i));
            continue;
        }
        if (try headerName(diags, src, info.name_start, types, @intCast(i), names)) try nestedNames(diags, types, @intCast(i), names);
    }
}

/// Records in `names` the name of each `export struct` that `export struct` `i` holds, at
/// any depth, which the header defines before it, wherever it is declared.
fn nestedNames(diags: *diag.List, types: *const Types, i: u32, names: *std.StringHashMapUnmanaged(u32)) !void {
    const info = types.typeAt(i).*;
    for (info.fields) |field| {
        if (field.indirect or !exportStruct(types, field.type)) continue;
        const k = field.type.namedIndex().?;
        // Recorded before, it had its own walked then: walked again at each path to it, a
        // struct that holds two of one, each of which holds two of the next, takes 2^depth.
        if (names.get(lastName(types.typeAt(k).name)) == k) continue;
        if (try headerName(diags, info.src, field.start, types, k, names)) try nestedNames(diags, types, k, names);
    }
}

/// Records the name the header gives type `i`, named at `at`, in `names`: whether no other
/// type has it, which is reported. The first time, an `export struct`'s fields, which the
/// header defines, are checked for a `c::` name (`c-in-export`).
fn headerName(diags: *diag.List, src: *const diag.Source, at: u32, types: *const Types, i: u32, names: *std.StringHashMapUnmanaged(u32)) !bool {
    const info = types.typeAt(i).*;
    const name = lastName(info.name);
    const entry = try names.getOrPut(diags.arena, name);
    if (!entry.found_existing) {
        entry.value_ptr.* = i;
        // One of a public module's is checked as such, a dependency's too.
        if (info.exported and !(ofDep(info.src) and ownHeader(info.src, types.packages.get(info.src.package)))) try cFields(diags, types, i);
        return true;
    }
    const first = types.typeAt(entry.value_ptr.*).*;
    if (entry.value_ptr.* == i) return true;
    try report(diags, src, at, "export-name", try diags.print("the header would name two types `{s}`, of `{s}`, at {s}:{d}, and of `{s}`, at {s}:{d}, and C has one name space for types", .{ name, first.src.module, first.src.name, first.line, info.src.module, info.src.name, info.line }), "rename one of them");
    return false;
}

/// Whether `src` is of a public module, whose `export struct`s its package's header defines.
/// Whether `f`, whose last parameter is `std::Io`, may declare it: C's call by name gives it,
/// so `f` is one C calls by name, of the package's header (`header`). One no header shows is
/// only a callback, which gets no `io`: were it one, any function could get a real `io` by
/// handing it to C. Else reported.
fn ioOk(diags: *diag.List, src: *const diag.Source, pkg: ?*const @import("tables.zig").Package, f: ast.Fn, header: bool) !bool {
    if (header) return true;
    const p = f.params[f.params.len - 1];
    const callback = "a callback that needs I/O records what it needs into its context, and its caller does the I/O after C returns";
    if (isTestFile(src)) {
        try report(diags, src, p.name.start, "export-io", try diags.print("`{s}` is an `export fn` of a test file, which C calls only through a function pointer, and only C's call of an `export fn` by name gives it the `io` it declares", .{f.name.text}), try diags.print("remove `{s}: {s}`: {s}", .{ p.name.text, p.type_name.text, callback }));
    } else {
        // `public` names a module by its path below the package's.
        const listed = if (pkg) |k| if (std.mem.startsWith(u8, src.module, k.name) and std.mem.startsWith(u8, src.module[k.name.len..], "::")) src.module[k.name.len + 2 ..] else src.module else src.module;
        try report(diags, src, p.name.start, "export-io", try diags.print("`{s}` is an `export fn` of `{s}`, a module the header doesn't show, so C calls it only through a function pointer, and only C's call of an `export fn` by name gives it the `io` it declares", .{ f.name.text, src.module }), try diags.print("list `\"{s}\"` in `public` in `kova.toml`, so C calls `{s}` by name; or remove `{s}: {s}`: {s}", .{ listed, f.name.text, p.name.text, p.type_name.text, callback }));
    }
    return false;
}

fn ownHeader(src: *const diag.Source, pkg: ?*const @import("tables.zig").Package) bool {
    return if (pkg) |p| p.exports(src.module) else true;
}

/// Reports each field of `export struct` `i`, which a library's header defines, whose type
/// is written as a `c::` name (`c-in-export`).
fn cFields(diags: *diag.List, types: *const Types, i: u32) !void {
    const info = types.typeAt(i).*;
    const header = if (types.packages.get(info.src.package)) |p| try diags.print("{s}.h", .{p.name}) else "the library's header";
    for (info.fields) |field| if (field.c_name) |c| {
        try inExport(diags, info.src, types, c, field.type, try diags.print("`{s}` is an `export struct` {s} defines, and its field `{s}` is a `{s}`", .{ lastName(info.name), header, field.name, c.text }), header, true);
    };
}

/// Whether type `t`, which an `export fn` of a public module names at `at`, can be in the
/// library's header, which is reported when it can't: no other type in the header has the
/// name of a handle's type or an `export struct`, nor of one the struct holds, which the
/// header defines too. Neither needs `pub`, nor a public module: `export` and `pub` are
/// independent (provisional).
fn shown(diags: *diag.List, types: *const Types, src: *const diag.Source, at: u32, t: Type, names: *std.StringHashMapUnmanaged(u32)) !bool {
    const i = optionalHandle(types.typeSlice(), t) orelse if (exportStruct(types, t)) t.namedIndex().? else return true;
    if (!try headerName(diags, src, at, types, i, names)) return false;
    if (types.typeAt(i).exported) try nestedNames(diags, types, i, names);
    return true;
}

/// Whether `t` implements `std::Cleanup`.
fn implementsCleanup(types: *const Types, t: Type) bool {
    const i = t.namedIndex() orelse return false;
    return types.typeAt(i).drops;
}

/// The comment lines directly above the declaration whose first word is at `at`, each from
/// its `//`: its documentation.
fn docOf(arena: Allocator, text: []const u8, at: u32) ![]const []const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var end: usize = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |n| n else return &.{};
    while (true) {
        const start = if (std.mem.lastIndexOfScalar(u8, text[0..end], '\n')) |n| n + 1 else 0;
        const line = std.mem.trim(u8, text[start..end], " \t\r");
        if (!std.mem.startsWith(u8, line, "//")) break;
        try lines.insert(arena, 0, line);
        if (start == 0) break;
        end = start - 1;
    }
    return lines.items;
}

test docOf {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "import std\n\n// One.\n  // Two.\nexport fn f() {}\n";
    const doc = try docOf(arena, text, @intCast(std.mem.indexOf(u8, text, "export").?));
    try std.testing.expectEqual(2, doc.len);
    try std.testing.expectEqualStrings("// One.", doc[0]);
    try std.testing.expectEqualStrings("// Two.", doc[1]);
    try std.testing.expectEqual(0, (try docOf(arena, "export fn f() {}", 0)).len);
}

/// Why the header, read by C or C++, can't name something `name`, or null: a reserved word
/// of either (C23's included), as `int` or `delete`; a type's name, as `size_t`, which a
/// parameter of that name would hide from the ones after it; or a lowercase macro of C's
/// standard headers, which a C file may include before the header, as `errno`.
fn cReserved(name: []const u8) ?[]const u8 {
    const words = [_][]const u8{
        "alignas",  "alignof",  "and",       "and_eq",        "asm",          "auto",       "bitand",       "bitor",         "bool",
        "break",    "case",     "catch",     "char",          "char8_t",      "char16_t",   "char32_t",     "class",         "compl",
        "concept",  "const",    "consteval", "constexpr",     "constinit",    "const_cast", "continue",     "co_await",      "co_return",
        "co_yield", "decltype", "default",   "delete",        "do",           "double",     "dynamic_cast", "else",          "enum",
        "explicit", "export",   "extern",    "false",         "float",        "for",        "friend",       "goto",          "if",
        "inline",   "int",      "long",      "mutable",       "namespace",    "new",        "noexcept",     "not",           "not_eq",
        "nullptr",  "operator", "or",        "or_eq",         "private",      "protected",  "public",       "register",      "reinterpret_cast",
        "requires", "restrict", "return",    "short",         "signed",       "sizeof",     "static",       "static_assert", "static_cast",
        "struct",   "switch",   "template",  "this",          "thread_local", "throw",      "true",         "try",           "typedef",
        "typeid",   "typename", "typeof",    "typeof_unqual", "union",        "unsigned",   "using",        "virtual",       "void",
        "volatile", "wchar_t",  "while",     "xor",           "xor_eq",
    };
    for (words) |w| if (std.mem.eql(u8, w, name)) return "a reserved word in C or C++";
    if (std.mem.endsWith(u8, name, "_t")) return "a type's name in C, whose headers keep the names ending in `_t` for their types";
    const macros = [_][]const u8{ "errno", "stdin", "stdout", "stderr", "assert", "offsetof", "complex", "imaginary", "noreturn", "setjmp", "va_arg", "va_start", "va_end", "va_copy" };
    for (macros) |m| if (std.mem.eql(u8, m, name)) return "a macro of C's standard headers, which a C file may include before this one";
    return null;
}

/// Why `name` is the C library's, so an `export fn` of a public module can't be a global
/// symbol of that name: an exact POSIX or ISO C function name, or a name
/// that starts with `posix_` or `pthread_`. Null for any other.
const CLibrary = struct {
    /// What `name` starts with, or empty for a function the C library has.
    prefix: []const u8 = "",

    fn of(name: []const u8) ?CLibrary {
        var lines = std.mem.splitScalar(u8, c_library, '\n');
        while (lines.next()) |line| {
            if (line.len > 0 and line[0] != '#' and std.mem.eql(u8, line, name)) return .{};
        }
        for ([_][]const u8{ "posix_", "pthread_" }) |p| {
            if (std.mem.startsWith(u8, name, p)) return .{ .prefix = p };
        }
        return null;
    }

    /// Why, after the name: `is a function of the C library, …`.
    pub fn format(r: CLibrary, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (r.prefix.len == 0) return w.writeAll("is a standard C library name and can't be used for a public `export fn`");
        try w.print("starts with `{s}`, a prefix POSIX reserves for its library", .{r.prefix});
    }
};

/// The functions POSIX.1-2024 and C23 name, one a line, except those covered by the two prefixes.
const c_library = @embedFile("c_library.txt");

test CLibrary {
    for ([_][]const u8{ "malloc", "write", "printf", "strlen", "memcpy", "tolower", "wcslen", "isatty", "thrd_join", "memset_explicit", "pthread_x", "posix_x", "abs", "_exit" }) |n| {
        try std.testing.expect(CLibrary.of(n) != null);
    }
    for ([_][]const u8{ "calc_eval", "is_empty", "to_text", "cache_new", "str", "mem", "writer", "Strip", "string_len", "memo", "total", "isolate", "atomic_add" }) |n| {
        try std.testing.expect(CLibrary.of(n) == null);
    }
}

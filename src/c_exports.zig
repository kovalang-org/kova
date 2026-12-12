//! The public C declaration of a Kova library.

const allDecls = @import("checked.zig").allDecls;
const declAt = @import("checked.zig").declAt;
const std = @import("std");
const Writer = std.Io.Writer;
const C = @import("checked.zig");
const primitiveCType = @import("c_type_spelling.zig").primitiveCType;

/// The name of type `t` as an error at the entry says it, and the header: a number's, or a
/// struct's or an enum's own, without its module's.
pub fn typeName(types: []const C.TypeDecl, t: C.Type) []const u8 {
    const i = t.base().namedIndex() orelse return @tagName(t);
    const name = declAt(types, i).name;
    return if (std.mem.lastIndexOf(u8, name, "::")) |k| name[k + 2 ..] else name;
}

/// The raw pointer type `t` as an error at the entry says it: `AnyPtr`, `Ptr<?Ptr<u8>>`, an
/// `export fn` type as written, a `c.h` function pointer type by its typedef's name, which may
/// be null with no `?`. Read from declarations alone: the signature an `export fn` type points
/// to is never compiled, so it has no layout.
pub fn rawTypeName(a: std.mem.Allocator, types: []const C.TypeDecl, t: C.Type) ![]const u8 {
    const to = declAt(types, t.base().namedIndex().?).pointee.?;
    if (to.namedIndex()) |k| if (declAt(types, k).c_signature != null) return declAt(types, k).name;
    if (to == .void) return "AnyPtr";
    const pointer = if (to.base().namedIndex()) |k| declAt(types, k).pointee else null;
    const typedef = if (pointer) |p| if (p.namedIndex()) |k| declAt(types, k).c_signature != null and declAt(types, k).export_fn == null else false else false;
    const inner = if (pointer != null) try rawTypeName(a, types, to) else typeName(types, to);
    return std.fmt.allocPrint(a, "Ptr<{s}{s}>", .{ if (to.isOptional() and !typedef) "?" else "", inner });
}

/// What the raw pointer `t`, `Ptr<T>` or `?Ptr<T>`, points to, as the header writes it, then the
/// space before its `*`: `uint32_t `, `void `, `uint8_t *` of a `?Ptr<?Ptr<u8>>`.
fn pointee(w: *Writer, types: []const C.TypeDecl, t: C.Type) Writer.Error!void {
    const p = if (t.isOptional()) t.item() else t;
    const to = declAt(types, p.namedIndex().?).pointee.?;
    if (to == .void) return w.writeAll("void ");
    if ((if (to.isOptional()) to.item() else to).namedIndex()) |k| if (declAt(types, k).pointee != null) {
        try pointee(w, types, to);
        return w.writeAll("*");
    };
    try w.print("{s} ", .{if (to.namedIndex() == null) primitiveCType(to) else typeName(types, to)});
}

/// Of `t`, `*` or `?*` to an `export fn` type, the pointer as the header writes it (see
/// `C.TypeDecl.export_fn`); null for any other type.
pub fn fnHeader(types: []const C.TypeDecl, t: C.Type) ?[]const u8 {
    return if (fnOf(types, t)) |x| x.header else null;
}

/// The `export fn` type `t` is `*` or `?*` to; null for any other raw pointer.
pub fn fnOf(types: []const C.TypeDecl, t: C.Type) ?*const C.ExportFn {
    const p = if (t.isOptional()) t.item() else t;
    const to = declAt(types, p.namedIndex().?).pointee.?;
    return declAt(types, to.namedIndex() orelse return null).export_fn;
}

/// The types of ours that `x`, an `export fn` type, and each one it takes, name in the
/// header: with `any`, each handle declared (see `opaqueStruct`); without, each `export
/// struct` defined.
fn fnTypes(w: *Writer, types: []const C.TypeDecl, declared: []bool, x: *const C.ExportFn, any: ?*bool) !void {
    for (x.params, x.kinds) |p, k| switch (k.kind) {
        .handle => if (any) |a| try opaqueStruct(w, types, declared, p.type.base(), a),
        .value, .pointer => if (any == null) try exportStruct(w, types, declared, p.type),
        .raw => if (fnOf(types, p.type)) |y| try fnTypes(w, types, declared, y, any),
        .string, .slice, .mut_slice => {},
    };
    const r = x.ret orelse return;
    switch (x.ret_kind) {
        .value => if (any == null) try exportStruct(w, types, declared, r),
        .handle, .optional => if (any) |a| try opaqueStruct(w, types, declared, r.base(), a),
    }
}

pub fn sep(i: usize) []const u8 {
    return if (i == 0) "" else ", ";
}

const Param = struct {
    name: []const u8,

    fn unnamed(p: Param) bool {
        return std.mem.eql(u8, p.name, "_");
    }

    pub fn format(p: Param, w: *Writer) Writer.Error!void {
        if (!p.unnamed()) try w.writeAll(p.name);
    }

    fn declared(p: Param, w: *Writer, ty: anytype, pointer: bool) Writer.Error!void {
        try w.print(if (@TypeOf(ty) == Ty) "{f}" else "{s}", .{ty});
        if (p.unnamed()) return if (pointer) w.writeAll(" *") else {};
        try w.print(" {s}{f}", .{ if (pointer) "*" else "", p });
    }

    fn length(p: Param, w: *Writer) Writer.Error!void {
        try w.writeAll(", size_t");
        if (!p.unnamed()) try w.print(" {f}_len", .{p});
    }
};

const Proto = struct {
    f: C.Function,
    x: C.Export,
    types: []const C.TypeDecl,

    pub fn format(p: Proto, w: *Writer) Writer.Error!void {
        if (p.f.ret) |r| switch (p.x.ret) {
            .value => try w.print("{f} ", .{Ty{ .t = r, .types = p.types }}),
            .handle, .optional => try w.print("{f} *", .{Ty{ .t = r.base(), .types = p.types }}),
        } else try w.writeAll("void ");
        try w.print("{s}(", .{p.f.name});
        if (p.x.params.len == 0) try w.writeAll("void");
        for (p.x.params, p.f.body.locals[0..p.x.params.len], 0..) |x, l, i| {
            const name: Param = .{ .name = l.name };
            try w.writeAll(sep(i));
            switch (x.kind) {
                .value => try name.declared(w, Ty{ .t = l.type, .types = p.types }, false),
                .pointer => try name.declared(w, Ty{ .t = l.type, .types = p.types }, true),
                .string => {
                    try name.declared(w, "const char", true);
                    try name.length(w);
                },
                .slice, .mut_slice => {
                    try w.writeAll(if (x.kind == .slice) "const " else "");
                    try name.declared(w, primitiveCType(x.item), true);
                    try name.length(w);
                },
                .handle => try name.declared(w, Ty{ .t = l.type.base(), .types = p.types, .read_only = x.mode == .borrow }, true),
                .raw => if (fnHeader(p.types, l.type)) |spelled| {
                    const k = std.mem.indexOf(u8, spelled, "(*)").?;
                    try w.print("{s}(*{f}){s}", .{ spelled[0..k], name, spelled[k + 3 ..] });
                } else {
                    try pointee(w, p.types, l.type);
                    if (!name.unnamed()) try w.print("*{f}", .{name}) else try w.writeAll("*");
                },
            }
        }
        try w.writeAll(")");
    }
};

const Ty = struct {
    t: C.Type,
    types: []const C.TypeDecl,
    read_only: bool = false,

    pub fn format(t: Ty, w: *Writer) Writer.Error!void {
        if (t.read_only) try w.writeAll("const ");
        try w.writeAll(if (t.t.namedIndex() == null) primitiveCType(t.t) else typeName(t.types, t.t));
    }
};

/// Writes the header of the library `name` (design/c-abi.md): each `export const` of a public
/// module, a `#define` with its documentation, then an opaque struct for each type
/// C holds a handle to, of any module, each `export struct` of a public module, one a
/// function names, of any module or a dependency, or one of those holds, with its fields,
/// then each `export fn` of a public module, with its documentation and what may be NULL,
/// in the order of their declarations. `shared` names the shared library beside the `.a`
/// (`lib<name>.so`, or `lib<name>.dylib` on macOS). `libs` are the C libraries the package's
/// `[c]` and its dependencies' list, which a program that links the `.a` links too.
pub fn header(arena: std.mem.Allocator, w: *Writer, module: C.Module, name: []const u8, shared: []const u8, libs: []const []const u8) !void {
    const types = module.typeDecls();
    try w.print("// {s}.h: the C API of `{s}`, written by `kova build` with lib{s}.a and {s}.\n", .{ name, name, name, shared });
    // libm for the runtime's `fmod`; no `-pthread`: threads are libc's own on every target the
    // runtime is built for (glibc 2.34 or later, musl, macOS), where the flag adds nothing.
    try w.print("// Link lib{s}.a with -lm", .{name});
    for (libs) |l| try w.print(" -l{s}", .{l});
    try w.print(", or {s}.\n", .{shared});
    try w.writeAll("#ifndef LIB");
    for (name) |c| try w.writeByte(if (std.ascii.isAlphanumeric(c)) std.ascii.toUpper(c) else '_');
    try w.writeAll("_H\n#define LIB");
    for (name) |c| try w.writeByte(if (std.ascii.isAlphanumeric(c)) std.ascii.toUpper(c) else '_');
    try w.writeAll(
        \\_H
        \\
        \\#include <stdbool.h>
        \\#include <stddef.h>
        \\#include <stdint.h>
        \\
        \\#ifdef __cplusplus
        \\extern "C" {
        \\#endif
        \\
    );
    // Each `export const`, with its documentation: a macro, which `#if` reads, of its C type.
    for (module.constants, 0..) |k, i| {
        if (i == 0 or k.doc.len > 0) try w.writeAll("\n");
        try docLines(w, k.doc);
        try w.print("#define {s} {f}\n", .{ k.name, IntMacro{ .t = k.type, .value = k.value, .hex = k.hex } });
    }
    // Each type the header has declared.
    const declared = try arena.alloc(bool, types.len);
    @memset(declared, false);
    var opaque_ = false;
    for (module.allFunctions()) |f| {
        const x = f.exported orelse continue;
        if (!x.header) continue;
        for (x.params, f.body.locals[0..x.params.len]) |p, l| switch (p.kind) {
            .handle => try opaqueStruct(w, types, declared, l.type.base(), &opaque_),
            // Those an `export fn` type's parameters name.
            .raw => if (fnOf(types, l.type)) |y| try fnTypes(w, types, declared, y, &opaque_),
            else => {},
        };
        if (x.ret != .value) try opaqueStruct(w, types, declared, f.ret.?.base(), &opaque_);
    }
    for (allDecls(types), 0..) |d, i| if (d.header) try structDef(w, types, declared, @intCast(i));
    // An `export struct` a function names of a module that isn't public, or a dependency's,
    // which its own header would define.
    for (module.allFunctions()) |f| {
        const x = f.exported orelse continue;
        if (!x.header) continue;
        for (x.params, f.body.locals[0..x.params.len]) |p, l| switch (p.kind) {
            .value, .pointer => try exportStruct(w, types, declared, l.type),
            .raw => if (fnOf(types, l.type)) |y| try fnTypes(w, types, declared, y, null),
            else => {},
        };
        if (x.ret == .value) if (f.ret) |r| try exportStruct(w, types, declared, r);
    }
    for (module.allFunctions()) |f| {
        const x = f.exported orelse continue;
        if (!x.header) continue;
        try w.writeAll("\n");
        try docLines(w, x.doc);
        try w.print("{f};", .{Proto{ .f = f, .x = x, .types = types }});
        // What C may be given or pass as NULL.
        var said = false;
        if (x.ret == .optional) {
            try w.writeAll(" /* NULL if there is none");
            said = true;
        }
        for (x.params, f.body.locals[0..x.params.len]) |p, l| if (p.optional) {
            try w.print("{s}{s} may be NULL", .{ if (said) "; " else " /* ", l.name });
            said = true;
        };
        try w.writeAll(if (said) " */\n" else "\n");
    }
    try w.writeAll(
        \\
        \\#ifdef __cplusplus
        \\}
        \\#endif
        \\
        \\#endif
        \\
    );
}

/// Writes the comment lines of a declaration's documentation, each on its own line. A `\` at
/// the end of a line, or `??/`, its trigraph, would carry the comment onto the next line,
/// the declaration: an empty comment after it ends the line instead.
fn docLines(w: *Writer, doc: []const []const u8) !void {
    for (doc) |line| {
        const carries = std.mem.endsWith(u8, line, "\\") or std.mem.endsWith(u8, line, "??/");
        try w.print("{s}{s}\n", .{ line, if (carries) " //" else "" });
    }
}

/// An integer of a fixed width as C's `<stdint.h>` types it, `INT32_C(5)`: negated in
/// parentheses, `(-INT32_C(1))`, and the lowest of a signed type, which `INT64_C` can't
/// hold, one less than the negated highest, `(-INT64_C(9223372036854775807) - 1)`. With
/// `hex`, a value of 0 or more is in hex, `UINT64_C(0xFFFF000000000000)`.
const IntMacro = struct {
    t: C.Type,
    value: i128,
    hex: bool = false,

    pub fn format(m: IntMacro, w: *Writer) Writer.Error!void {
        const u = if (m.t.isSigned()) "" else "U";
        const bits = m.t.bits();
        if (m.value >= 0 and m.hex) return w.print("{s}INT{d}_C(0x{X})", .{ u, bits, m.value });
        if (m.value >= 0) return w.print("{s}INT{d}_C({d})", .{ u, bits, m.value });
        if (m.value == m.t.min()) return w.print("(-INT{d}_C({d}) - 1)", .{ bits, m.t.max() });
        try w.print("(-INT{d}_C({d}))", .{ bits, -m.value });
    }
};

test IntMacro {
    var buf: [64]u8 = undefined;
    const cases = .{
        .{ C.Type.i32, 0, "INT32_C(0)" },
        .{ C.Type.i32, -1, "(-INT32_C(1))" },
        .{ C.Type.u64, 18446744073709551615, "UINT64_C(18446744073709551615)" },
        .{ C.Type.i64, -9223372036854775808, "(-INT64_C(9223372036854775807) - 1)" },
        .{ C.Type.i8, -128, "(-INT8_C(127) - 1)" },
        .{ C.Type.u8, 255, "UINT8_C(255)" },
    };
    inline for (cases) |c| try std.testing.expectEqualStrings(c[2], try std.fmt.bufPrint(&buf, "{f}", .{IntMacro{ .t = c[0], .value = c[1] }}));
    try std.testing.expectEqualStrings("UINT64_C(0xFFFF000000000000)", try std.fmt.bufPrint(&buf, "{f}", .{IntMacro{ .t = .u64, .value = 0xFFFF000000000000, .hex = true }}));
}

/// Declares the struct or enum `t`, which C holds a handle to, as an opaque struct, once:
/// `typedef struct Cache Cache;`, after a blank line before the first.
fn opaqueStruct(w: *Writer, types: []const C.TypeDecl, declared: []bool, t: C.Type, any: *bool) !void {
    const i = t.namedIndex().?;
    if (declared[i]) return;
    declared[i] = true;
    if (!any.*) try w.writeAll("\n");
    any.* = true;
    try w.print("typedef struct {s} {s};\n", .{ typeName(types, t), typeName(types, t) });
}

/// Defines `t`, once, if it is an `export struct` (see `structDef`).
fn exportStruct(w: *Writer, types: []const C.TypeDecl, declared: []bool, t: C.Type) !void {
    const i = t.namedIndex() orelse return;
    if (declAt(types, i).exported) try structDef(w, types, declared, i);
}

/// Defines `export struct` `i`, once, after those its fields hold: its fields in order,
/// which is C's layout of it.
fn structDef(w: *Writer, types: []const C.TypeDecl, declared: []bool, i: u32) !void {
    if (declared[i]) return;
    declared[i] = true;
    const d = declAt(types, i).*;
    for (d.fields) |f| if (f.type.namedIndex()) |k| try structDef(w, types, declared, k);
    const n = typeName(types, .ofNamed(i));
    try w.print("\ntypedef struct {s} {{\n", .{n});
    for (d.fields) |f| try w.print("    {f} {s};\n", .{ Ty{ .t = f.type, .types = types }, f.name });
    try w.print("}} {s};\n", .{n});
}

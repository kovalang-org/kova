//! A fix for passing a whole-document error up through a serde reader.

const std = @import("std");
const ast = @import("../ast.zig");
const C = @import("../checked.zig");
const Checker = @import("../checker.zig").Checker;
const diag = @import("../diag.zig");
const pastOwn = @import("helpers.zig").pastOwn;
const stmtStart = @import("match.zig").stmtStart;

const serde = "std::serde";

/// Called only for different error types. This doesn't decide whether `try` compiles.
pub fn tryFix(c: *Checker, e: *const ast.Expr, operand: *const ast.Expr, value: *const C.Expr, to: C.Type) !bool {
    const from = value.type.unionError();
    if (!c.isStdType(from, "serde::DocumentError") or !c.isStdType(to, "serde::DeserializeError")) return false;
    const message = try c.print("a separate document's `{s}` has its own path and byte; `try` cannot pass it up as `{s}`", .{ try c.tn(from), try c.tn(to) });
    const m = c.file.modules.find(serde).?;
    const alias = c.file.binds[m];
    if (alias != null or c.nameFree("serde", &.{})) {
        if (try replacement(c, e, operand.stripParens(), value.kind.call, alias orelse "serde")) |edit| {
            var fix = edit;
            if (!c.file.imported(m)) fix.import = serde;
            try c.reportEdit(e.start, "try-wrap", message, fix);
            return true;
        }
    }
    const helper = if (alias) |a| try c.print("`{s}::read_embedded`", .{a}) else "`read_embedded` from `std::serde`";
    const invalid = if (alias) |a| try c.print("`{s}::invalid(…)`", .{a}) else "`invalid` from `std::serde`";
    try c.report(e.start, "try-wrap", message, try c.print("for a document stored as text, use {s} to read and decode it together; otherwise test the decode's error and return {s} with its details at the outer location", .{ helper, invalid }));
    return true;
}

/// Only replace a decode of text taken right here from a reader. For a preceding `let`,
/// keep evaluation order by requiring that its sole use is the entire `try`'s argument.
fn replacement(c: *Checker, e: *const ast.Expr, operand: *const ast.Expr, call: C.Call, alias: []const u8) !?Checker.Edit {
    if (call.args.len != 1 or call.args[0].type != .string) return null;
    if (call.through) |v| {
        if (operand.kind != .call or v.kind != .local or c.table.list.funcOf(v.type).?.modes[0] != .own) return null;
    } else {
        const sig = c.table.sigAt(call.func).*;
        if (sig.on_value or sig.params.len != 1 or !sig.params[0].own or sig.view != null) return null;
    }
    const name, const type_args, const args = switch (operand.kind) {
        .call => |x| .{ x.callee, x.type_args, x.args },
        .path_call => |x| .{ x.name, x.type_args, x.args },
        .method_call => |x| .{ x.name, x.type_args, x.args },
        else => return null,
    };
    if (args.len != 1 or (type_args == null and call.type_args.len != 0)) return null;
    if (std.mem.indexOf(u8, c.source(e), "//") != null) return null;
    const end = if (type_args) |ts| ts.end else name.start + @as(u32, @intCast(name.text.len));
    const decode = c.src.text[operand.start..end];
    const arg = pastOwn(args[0]).stripParens();
    var also: []const diag.Piece = &.{};
    var note: []const u8 = "";
    const reader = inline_read: {
        if (textReader(c, call.args[0])) |d| break :inline_read d;
        if (arg.kind != .name or (c.statement.value orelse return null).stripParens() != e) return null;
        const before = c.statement.before orelse return null;
        const current = c.statement.current orelse return null;
        if (current != .local and current != .ret) return null;
        if (before != .local or before.local.mutable or !std.mem.eql(u8, before.local.name.text, arg.kind.name)) return null;
        if (before.local.type_name) |ty| if (!std.mem.eql(u8, ty.text, "String")) return null;
        const local = c.locals.items[c.findLocal(arg.kind.name) orelse return null];
        const bound = local.bound orelse return null;
        if (bound.decl.start != before.local.start) return null;
        const d = textReader(c, bound.value) orelse return null;
        const start = before.local.start;
        const stop = stmtStart(current);
        var uses: OtherUse = .{ .name = local.name, .arg = arg };
        ast.walk(c.statement.body, &uses);
        if (uses.found or std.mem.indexOf(u8, c.src.text[start..stop], "//") != null) return null;
        also = try c.arena.dupe(diag.Piece, &.{.{ .start = start, .end = stop, .text = "" }});
        note = ", and remove the preceding `let` that reads the text";
        break :inline_read d;
    };
    return .{
        .start = e.start,
        .end = e.end,
        .text = try c.print("try {s}::read_embedded(mut {s}, {s})", .{ alias, reader, decode }),
        .note = note,
        .also = also,
    };
}

const OtherUse = struct {
    name: []const u8,
    arg: *const ast.Expr,
    found: bool = false,

    pub fn expr(u: *OtherUse, e: *const ast.Expr) void {
        if (e != u.arg and e.kind == .name and std.mem.eql(u8, e.kind.name, u.name)) u.found = true;
        if (!u.found) e.children(u);
    }
};

/// `try d->read_text()` or `try String.deserialize(mut d)`, resolved to std's reader.
fn textReader(c: *Checker, value: *const C.Expr) ?[]const u8 {
    if (value.kind != .@"try") return null;
    const call = value.kind.@"try".operand.kind.call;
    if (call.through != null or call.args.len != 1 or call.args[0].kind != .ref) return null;
    const sig = c.table.sigAt(call.func).*;
    if (!sig.src.in_std) return null;
    const format_read = sig.on_value and std.mem.eql(u8, sig.src.module, serde) and std.mem.eql(u8, sig.short, "read_text");
    const typed_read = sig.builtin() == .string and std.mem.eql(u8, sig.short, "deserialize");
    if (!format_read and !typed_read) return null;
    const ref = call.args[0].kind.ref;
    const local = c.locals.items[ref.local];
    if (ref.path.len != 0 or !local.mut_param) return null;
    return local.name;
}

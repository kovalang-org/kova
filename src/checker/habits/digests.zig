//! One-shot digest instead of a streaming value used in a single straight-line block.
const std = @import("std");
const ast = @import("../../ast.zig");
const diag = @import("../../diag.zig");
const Checker = @import("../../checker.zig").Checker;
const eq = std.mem.eql;

const Digest = struct { constructor: []const u8, module: []const u8, one_shot: []const u8 };
const digests = [_]Digest{
    .{ .constructor = "checksum::Crc32.new", .module = "std::checksum", .one_shot = "crc32" },
    .{ .constructor = "checksum::Crc32c.new", .module = "std::checksum", .one_shot = "crc32c" },
    .{ .constructor = "crypto::Sha256.new", .module = "std::crypto", .one_shot = "sha256" },
    .{ .constructor = "crypto::Sha384.new", .module = "std::crypto", .one_shot = "sha384" },
    .{ .constructor = "crypto::Sha512.new", .module = "std::crypto", .one_shot = "sha512" },
    .{ .constructor = "crypto::Sha1.new", .module = "std::crypto", .one_shot = "sha1" },
    .{ .constructor = "crypto::Md5.new", .module = "std::crypto", .one_shot = "md5" },
};

pub fn check(c: *Checker, body: []const ast.Stmt, errors: usize) !void {
    if (c.src.in_std or c.ownership.met_err or c.diags.items.items.len != errors) return;
    var candidates: std.AutoHashMapUnmanaged(u32, Digest) = .empty;
    for (c.locals.items) |l| {
        const bound = l.bound orelse continue;
        if (l.anon.capture or l.in_unreachable_code or l.reads == 0 or bound.value.kind != .call) continue;
        const call = bound.value.kind.call;
        if (call.through != null or call.args.len != 0) continue;
        const sig = c.table.sigAt(call.func).*;
        if (!sig.src.in_std) continue;
        for (digests) |d| if (eq(u8, sig.name, d.constructor)) {
            try candidates.put(c.arena, bound.decl.start, d);
            break;
        };
    }
    if (candidates.count() != 0) try block(c, body, &candidates);
}

fn block(c: *Checker, stmts: []const ast.Stmt, candidates: *const std.AutoHashMapUnmanaged(u32, Digest)) !void {
    for (stmts, 0..) |stmt, i| switch (stmt) {
        .local => |decl| {
            const d = candidates.get(decl.start) orelse continue;
            var uses: Uses = .{ .name = decl.name.text };
            for (stmts[i + 1 ..]) |next| {
                uses.whole = if (next == .expr) next.expr else null;
                // Uses inside a nested statement block are not in this block.
                uses.straight = switch (next) {
                    .@"for", .taskgroup, .lock, .hold, .unsafe => false,
                    else => true,
                };
                ast.walk(next, &uses);
                if (uses.other) break;
            }
            if (!uses.other and uses.digest != null) try report(c, decl, d, uses);
        },
        .taskgroup => |s| try block(c, s.body.stmts, candidates),
        .lock => |s| try block(c, s.body.stmts, candidates),
        .hold => |s| try block(c, s.body.stmts, candidates),
        else => {}, // A branch or loop is not straight-line code.
    };
}

const Uses = struct {
    name: []const u8,
    whole: ?*const ast.Expr = null,
    straight: bool = true,
    update: ?struct { input: *const ast.Expr, stmt: *const ast.Expr } = null,
    digest: ?*const ast.Expr = null,
    digest_whole: ?*const ast.Expr = null,
    other: bool = false,

    pub fn expr(v: *Uses, e: *const ast.Expr) void {
        if (v.other) return;
        const straight = v.straight;
        defer v.straight = straight;
        switch (e.kind) {
            .name => |n| if (eq(u8, n, v.name)) {
                v.other = true;
                return;
            },
            .method_call => |m| if (straight and m.object.stripParens().kind == .name and eq(u8, m.object.stripParens().kind.name, v.name)) {
                if (!m.arrow and m.args.len == 0 and eq(u8, m.name.text, "digest") and v.digest == null) {
                    v.digest = e;
                    if (v.whole) |whole| if (e == whole.stripParens()) {
                        v.digest_whole = whole;
                    };
                    return;
                }
                if (m.arrow and m.args.len == 1 and eq(u8, m.name.text, "update") and v.whole != null and e == v.whole.?.stripParens() and v.digest == null and v.update == null) {
                    v.update = .{ .input = m.args[0], .stmt = v.whole.? };
                    // Any reference to the state in the update's input disqualifies it.
                    v.straight = false;
                    ast.walk(m.args, v);
                    return;
                }
            },
            .@"if" => |x| {
                v.expr(x.branches[0].cond);
                v.straight = false;
                ast.walk(x.branches[0].block, v);
                ast.walk(x.branches[1..], v);
                ast.walk(x.else_block, v);
                return;
            },
            .match => |x| {
                v.expr(x.subject);
                v.straight = false;
                ast.walk(x.arms, v);
                return;
            },
            .binary => |x| switch (x.op) {
                .@"and", .@"or", .default => {
                    v.expr(x.lhs);
                    v.straight = false;
                    v.expr(x.rhs);
                    return;
                },
                else => {},
            },
            .anon, .spawn => v.straight = false,
            else => {},
        }
        e.children(v);
    }
};

fn report(c: *Checker, decl: ast.Local, d: Digest, uses: Uses) !void {
    const digest = uses.digest.?;
    const module = c.file.modules.find(d.module).?;
    const qualifier = c.file.binds[module] orelse c.file.modules.last(module);
    const ctor = c.source(decl.value.?);
    const input = if (uses.update) |u| c.source(u.input) else "\"\"";
    const one_shot = try c.print("{s}::{s}({s})", .{ qualifier, d.one_shot, input });
    // Evaluate the input at the old update, not at the digest: they may be separated
    // by a change to the bytes, an effect or an early exit.
    var pieces: [3]diag.Piece = undefined;
    pieces[0] = removeStatement(c, decl.start, decl.value.?.end);
    const fix = if (uses.update) |u| blk: {
        const line = if (uses.digest_whole != null) one_shot else try c.print("let {s} = {s}", .{ decl.name.text, one_shot });
        // Include parentheses around a whole update statement, if written.
        pieces[1] = .{ .start = u.stmt.start, .end = u.stmt.end, .text = line };
        if (uses.digest_whole) |stmt| {
            pieces[2] = removeStatement(c, stmt.start, stmt.end);
            break :blk try c.print("remove the `{s}` declaration and `{s}`, and write `{s}` at the update", .{ ctor, c.source(digest), line });
        }
        pieces[2] = .{ .start = digest.start, .end = digest.end, .text = decl.name.text };
        break :blk try c.print("remove the `{s}` declaration, write `{s}` at the update, and replace `{s}` with `{s}`", .{ ctor, line, c.source(digest), decl.name.text });
    } else blk: {
        pieces[1] = .{ .start = digest.start, .end = digest.end, .text = one_shot };
        break :blk try c.print("remove the `{s}` declaration and write `{s}` in place of `{s}`", .{ ctor, one_shot, c.source(digest) });
    };
    const count: usize = if (uses.update != null) 3 else 2;
    const when = if (uses.update != null) "after only one update" else "without any update";
    const msg = try c.print("`{s}` is made with `{s}` and digested {s}: use the one-shot for bytes already whole", .{ decl.name.text, ctor, when });
    try c.reportFix(digest.kind.method_call.name.start, "digest-one-shot", msg, .{ .text = fix, .edit = try c.arena.dupe(diag.Piece, pieces[0..count]) });
}

/// Remove the line, keeping a trailing comment, or just the statement if inline.
fn removeStatement(c: *Checker, start: u32, end: u32) diag.Piece {
    const text = c.src.text;
    const line = c.src.line_starts[c.src.lineCol(start).line - 1];
    const nl = std.mem.indexOfScalarPos(u8, text, end, '\n') orelse text.len;
    if (std.mem.trim(u8, text[line..start], " \t").len == 0) {
        const rest = std.mem.trimStart(u8, text[end..nl], " \t");
        if (rest.len == 0) return .{ .start = line, .end = @intCast(@min(nl + 1, text.len)), .text = "" };
        if (std.mem.startsWith(u8, rest, "//")) return .{ .start = start, .end = @intCast(nl - rest.len), .text = "" };
    }
    return .{ .start = start, .end = end, .text = "" };
}

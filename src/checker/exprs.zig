//! Expressions: `expr` and `exprAny`, visibility, constants and folding, uses of optionals and
//! results.

const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const written_types = @import("written_types.zig");
const declared = @import("declared_operators.zig");
const literal_uses = @import("literal_uses.zig");
const ast = @import("../ast.zig");
const parse_radix = @import("habits/parse_radix.zig");
const math_habits = @import("habits/math.zig");
const crypto_habits = @import("habits/crypto.zig");
const diag = @import("../diag.zig");
const C = @import("../checked.zig");
const lexer = @import("../lexer.zig");
const parser = @import("../parser.zig");
const c_callbacks = @import("c_callbacks.zig");
const floats = @import("floats.zig");
const fresh_stack = @import("../host/fresh_stack.zig");
const held = @import("held.zig");
const numeric = @import("numeric.zig");
const literalValue = @import("loops.zig").literalValue;
const Type = C.Type;
const Checker = @import("../checker.zig").Checker;
const checkConstant = @import("declarations.zig").checkConstant;
const notConstType = @import("declarations.zig").notConstType;
const aggregateConstType = @import("declarations.zig").aggregateConstType;
const isContainer = @import("declarations.zig").isContainer;
const constFunctionFix = @import("declarations.zig").constFunctionFix;
const Path = @import("flow.zig").Path;
const string_made = @import("habits/types.zig").string_made;
const streamName = @import("habits/io.zig").streamName;
const exampleType = @import("helpers.zig").exampleType;
const fromC = @import("helpers.zig").fromC;
const floatDefault = @import("helpers.zig").floatDefault;
const literalType = @import("helpers.zig").literalType;
const isArrayType = @import("helpers.zig").isArrayType;
const isCall = @import("helpers.zig").isCall;
const isCopyWord = @import("helpers.zig").isCopyWord;
const needsContext = @import("helpers.zig").needsContext;
const stripParens = @import("helpers.zig").stripParens;
const pastOwn = @import("helpers.zig").pastOwn;
const ownMark = @import("helpers.zig").ownMark;
const takesType = @import("helpers.zig").takesType;
const typeLimit = @import("helpers.zig").typeLimit;
const convertVerb = @import("operators.zig").convertVerb;
const converts = @import("operators.zig").converts;
const enumNumberFix = @import("operators.zig").enumNumberFix;
const time_operators = @import("operators.zig").time_operators;
const unix_epoch_fix = @import("habits/time.zig").unix_epoch_fix;
const Modules = @import("tables.zig").Modules;
const Record = @import("tables.zig").Record;
const TypeInfo = @import("types.zig").TypeInfo;
const lastName = @import("tables.zig").lastName;
const editableSource = @import("tables.zig").editableSource;
const ofDep = @import("tables.zig").ofDep;
const sameModule = @import("tables.zig").sameModule;
const seesOwn = @import("tables.zig").seesOwn;
const moduleName = @import("written_types.zig").moduleName;

/// The comparison `op` is, for `std.math.compare`.
fn compareOp(op: ast.BinOp) std.math.CompareOperator {
    return switch (op) {
        .eq => .eq,
        .ne => .neq,
        .lt => .lt,
        .le => .lte,
        .gt => .gt,
        .ge => .gte,
        else => unreachable,
    };
}

/// `a op b`, an arithmetic operator on two floats of type `T`.
pub fn floatOp(comptime T: type, op: ast.BinOp, a: T, b: T) T {
    return switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
        // C's `fmod`: exact, with the sign of `a`.
        .rem => @rem(a, b),
        else => unreachable,
    };
}

/// `x` wrapped to the integer type `t`: its low bits, read as `t` reads them.
fn wrapTo(x: i256, t: Type) i128 {
    const span = @as(i256, 1) << @intCast(t.bits());
    const low = @mod(x, span);
    return @intCast(if (low > t.max()) low - span else low);
}

test wrapTo {
    try std.testing.expectEqual(@as(i128, 0), wrapTo(256, .u8));
    try std.testing.expectEqual(@as(i128, 255), wrapTo(-1, .u8));
    try std.testing.expectEqual(@as(i128, -128), wrapTo(128, .i8));
    try std.testing.expectEqual(@as(i128, -1), wrapTo(255, .i8));
    try std.testing.expectEqual(@as(i128, 1), wrapTo((@as(i256, 1) << 64) + 1, .u64));
}

/// The signed type a fix converts an unsigned value to before negating it: the narrowest
/// that holds every value, or the one of the same width where there is none.
fn signedFor(t: Type) Type {
    return switch (t) {
        .u8 => .i16,
        .u16 => .i32,
        .u32, .u64 => .i64,
        .usize => .isize,
        else => t,
    };
}

/// A type that holds `lo` to `hi`, at least as wide as `t`, for the fix of a literal, or of
/// an operation on its operands, that doesn't fit.
pub fn widerType(t: Type, lo: i128, hi: i128) ?Type {
    const signed = [_]Type{ .i8, .i16, .i32, .i64 };
    const unsigned = [_]Type{ .u8, .u16, .u32, .u64 };
    const first: []const Type, const second: []const Type = if (t.isSigned() or lo < 0) .{ &signed, &unsigned } else .{ &unsigned, &signed };
    for ([_][]const Type{ first, second }) |list| {
        for (list) |c| {
            if (c.bits() >= t.bits() and c.min() <= lo and hi <= c.max()) return c;
        }
    }
    return null;
}

/// Whether this body can call function `i`: nothing in an ordinary file can use what
/// a test file declares.
pub fn visible(c: *Checker, i: u32) bool {
    return c.file.is_test_file or !c.table.sigAt(i).in_test_file;
}

/// Whether this body can call function `i`: it sees it (see `visible`), and it is of
/// this body's module or `pub`, or of `std`, called from a module of `std`: a function of
/// `std` without `pub` is `std`'s own, as `std::IoError.of`, which every call through a
/// capability reads its stop with, and `net::ReadHalf`'s `socket`, which `std::http`
/// watches for its client to leave.
pub fn reaches(c: *Checker, i: u32) bool {
    const sig = c.table.sigAt(i).*;
    return visible(c, i) and (sig.public or sig.kind != .declared or seesOwn(c.src, sig.src) or (c.src.in_std and sig.src.in_std));
}

/// Whether this body sees field `k` of struct `s`: one it sees as its own (`seesOwn`), or `pub`.
pub fn seesField(c: *Checker, s: u32, k: u32) bool {
    const info = c.table.typeAt(s).*;
    return info.fields[k].public or seesOwn(c.src, info.src);
}

/// Reports a call of function `i`, which is of another module and not `pub`, at `at`.
pub fn privateFn(c: *Checker, at: u32, i: u32) !void {
    const sig = c.table.sigAt(i).*;
    const fix = if (sig.src.in_std or ofDep(sig.src)) fix: {
        if (sig.attachedTo()) |s| break :fix try c.attachedList(s, "", false);
        const list = try c.moduleFunctions(c.file.modules.find(sig.src.module).?);
        break :fix if (list.len == 0) try c.print("`{s}` marks no function `pub`", .{sig.src.module}) else try c.print("the functions of `{s}` are {s}", .{ sig.src.module, list });
    } else try c.print("write `pub` before its declaration, at {s}:{d}: `pub {s}{s}(…)`", .{ sig.src.name, sig.line, if (sig.exported) "export " else "", try c.table.head(c.arena, sig) });
    try c.report(at, "private", try c.print("`{s}` has no `pub`, so only its own module, `{s}`, can call it", .{ try c.named(sig), moduleName(sig.src) }), fix);
}

/// The constant `e` names, bare or with its module, as `scan::max_digits`, or that it lies
/// in, as `names` for `names[0]`: a local of the name hides one.
pub fn constOf(c: *Checker, e: *const ast.Expr) ?u32 {
    var root = stripParens(e);
    while (root.kind == .field or root.kind == .index) root = stripParens(if (root.kind == .field) root.kind.field.object else root.kind.index.object);
    return switch (root.kind) {
        .name => |n| if (c.findLocal(n) == null) findConst(c, n) else null,
        .path_call => |pc| if (!pc.value) null else if (c.file.lookup(pc.module.text)) |m| c.moduleConst(m, pc.name.text) else null,
        else => null,
    };
}

/// Reports `q::name`, a value of module `m` that has neither a function nor a constant of
/// the name, when `name` is a constant's, or one in lowercase, as `limits::max` for
/// `limits::MAX`. Returns whether it did.
fn unknownModuleConst(c: *Checker, call: @FieldType(ast.Expr.Kind, "path_call"), m: u32) !bool {
    const name = call.name.text;
    const path = c.file.modules.path(m);
    // Python's `math.inf`, C's `NAN`, read from `std::math`.
    if (std.mem.eql(u8, path, "std::math") and try math_habits.constantHabit(c, call.module.start, @intCast(call.name.start + name.len), call.name.start, call.module.text, name)) return true;
    // ring's `ECDSA_P256_SHA256_ASN1`, a signature's algorithm.
    if (std.mem.eql(u8, path, "std::crypto") and try crypto_habits.signatureConstant(c, call.module.start, @intCast(call.name.start + name.len), call.name.start, call.module.text, name)) return true;
    const spelled = try ast.toConstantName(c.arena, name);
    if (!std.mem.eql(u8, spelled, name) and c.moduleConst(m, spelled) != null) {
        try c.reportEdit(call.name.start, "unknown-name", try c.print("`{s}` has no `{s}`: a constant's name is in capitals, `{s}`", .{ path, name, spelled }), .{ .start = call.name.start, .end = @intCast(call.name.start + name.len), .text = spelled });
        return true;
    }
    if (!ast.isConstantName(name)) return false;
    // Rust's `UNIX_EPOCH`, where Unix time is counted from.
    if (std.mem.eql(u8, path, "std::time") and std.mem.eql(u8, name, "UNIX_EPOCH")) {
        try c.report(call.name.start, "unknown-name", "`std::time` has no constant `UNIX_EPOCH`: a timestamp counts Unix time itself", unix_epoch_fix);
        return true;
    }
    var list: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    for ([_][]const @import("tables.zig").Constant{ c.table.consts.frozen, c.table.consts.local() }, [_]usize{ 0, c.table.consts.frozen.len }) |rows, offset| for (rows, offset..) |ct, k| if (std.mem.eql(u8, ct.src.module, path) and ct.src.in_std == (m < c.file.modules.user) and (ct.public or seesOwn(c.src, ct.src)) and c.constVisible(@intCast(k))) {
        try list.print(c.arena, "{s}`{s}::{s}`", .{ if (count == 0) "" else ", ", call.module.text, ct.decl.name.text });
        count += 1;
    };
    const fix = if (count == 0) try c.print("`{s}` has no constant this file can use: declare one there, `pub const {s}: …`", .{ path, name }) else try c.print("the constants of `{s}` this file can use are {s}", .{ path, list.items });
    try c.report(call.name.start, "unknown-name", try c.print("`{s}` has no constant `{s}`", .{ path, name }), fix);
    return true;
}

/// Whether this body can use constant `k`, which it names at `name`: one of its own
/// module, or `pub`. Reports one it can't.
fn seesConst(c: *Checker, k: u32, name: ast.Name) !bool {
    const ct = c.table.consts.at(k).*;
    if (ct.public or seesOwn(c.src, ct.src)) return true;
    if (ofDep(ct.src)) {
        var list: std.ArrayList(u8) = .empty;
        var count: usize = 0;
        for (c.table.consts.local()) |other| if (other.public and sameModule(other.src, ct.src)) {
            try list.print(c.arena, "{s}`{s}::{s}`", .{ if (count == 0) "" else ", ", lastName(ct.src.module), other.decl.name.text });
            count += 1;
        };
        const fix = if (count == 0) try c.print("`{s}` marks no constant `pub`: write the value you need as a constant of your own", .{ct.src.module}) else try c.print("use a constant `{s}` marks `pub`: {s}", .{ ct.src.module, list.items });
        try c.report(name.start, "private", try c.print("`{s}` has no `pub`, so only its own module, `{s}`, can use it", .{ name.text, moduleName(ct.src) }), fix);
        return false;
    }
    try c.report(name.start, "private", try c.print("`{s}` has no `pub`, so only its own module, `{s}`, can use it", .{ name.text, moduleName(ct.src) }), try c.print("write `pub` before its declaration, at {s}:{d}: `pub const {s}: …`", .{ ct.src.name, ct.line, ct.decl.name.text }));
    return false;
}

/// The plain function named `name` of this body's module: `std`'s own source and the
/// module's files don't see each other's.
pub fn findFn(c: *Checker, name: []const u8) ?u32 {
    if (c.src.prefix().len == 0) return c.table.find(name);
    var buf: [256]u8 = undefined;
    return c.table.find(std.fmt.bufPrint(&buf, "{s}::{s}", .{ c.src.prefix(), name }) catch return null);
}

/// The constant named `name` of this body's module, found as a function is (see
/// `findFn`).
pub fn findConst(c: *Checker, name: []const u8) ?u32 {
    if (c.src.prefix().len == 0) return c.table.consts.by_name.get(name);
    var buf: [256]u8 = undefined;
    return c.table.consts.by_name.get(std.fmt.bufPrint(&buf, "{s}::{s}", .{ c.src.prefix(), name }) catch return null);
}

/// Whether this body can use constant `k`: nothing in an ordinary file can use what a
/// test file declares.
pub fn constVisible(c: *Checker, k: u32) bool {
    return c.file.is_test_file or !c.table.consts.at(k).in_test_file;
}

/// The value of constant `k`, read at `e`: the literal it stands for. A constant whose
/// value is being worked out is defined through itself.
pub fn constRead(c: *Checker, e: *const ast.Expr, k: u32) !*C.Expr {
    const consts = c.table.consts;
    const ct = consts.at(k).*;
    if (!constVisible(c, k)) {
        try c.report(e.start, "test-only", try c.print("`{s}` is declared in the test file {s}, and an ordinary file can't use what a test file declares", .{ ct.decl.name.text, ct.src.name }), try c.print("move `{s}` to an ordinary file of the module", .{ct.decl.name.text}));
        return c.err_expr;
    }
    if (c.table.resolving != null and aggregateConstType(c.table.list, ct.type)) {
        try c.report(e.start, "constant-value", "an array length must be computed without struct or enum values", "write an integer constant using only numbers and built-in operators");
        return c.err_expr;
    }
    // A use in another constant's value; a body's goes to `c.consts`.
    if (consts.stack.items.len > 0) consts.markUsed(k);
    // Only a constant's value meets one not yet worked out: every body is checked after.
    if (ct.state == .unchecked) {
        try checkConstant(c.arena, c.const_diags orelse c.diags, c.table, k);
    } else if (ct.state == .checking) {
        const from = std.mem.indexOfScalar(u32, consts.stack.items, k).?;
        const cycle = consts.stack.items[from..];
        var chain: std.ArrayList(u8) = .empty;
        for (cycle[1..]) |j| try chain.print(c.arena, "`{s}`, which uses ", .{consts.at(j).decl.name.text});
        const name = ct.decl.name.text;
        const message = try c.print("`{s}` is defined through itself: its value uses {s}`{s}`", .{ name, chain.items, name });
        try c.report(e.start, "constant-cycle", message, if (cycle.len == 1) "write its value with literals and other constants" else "write the value of one of them with literals alone");
        return c.err_expr;
    }
    try c.consts.append(c.arena, k);
    const v = consts.at(k).value.?;
    if (v.type == .err) return c.err_expr;
    const read = try c.new(v.type, v.kind);
    read.constant_array = v.kind == .array_lit;
    if (ct.decl.type_name) |written| {
        const ts = c.table.list;
        if (ts.type_spellings.get(.{ .src = ct.src, .start = written.start })) |name|
            try ts.constant_spellings.put(ts.arena, read, name);
    }
    return read;
}

/// Checks the value of a constant declared `d`, of type `t`, and gives the literal it
/// stands for. The body this checker checks is none: it has no locals.
pub fn constant(c: *Checker, d: ast.Const, t: Type) !*C.Expr {
    c.in_constant = true;
    defer c.in_constant = false;
    if (d.missing_type) {
        try missingType(c, d);
        return c.err_expr;
    }
    // A type with an error has had its error, which may be what the value's is.
    if (t == .err) return c.err_expr;
    // `[_]u32([1, 2])` types a literal where there is no name; a constant's is on its name.
    const x = stripParens(d.value);
    if (x.kind == .call and isArrayType(x.kind.call.callee.text) and x.kind.call.args.len == 1 and stripParens(x.kind.call.args[0]).kind == .array_lit) {
        try c.report(d.value.start, "constant-value", try c.print("a constant's value is a literal, or operators and number conversions applied to literals and other constants, and `{s}` converts an array: a constant's type is the one written on its name", .{try c.text(d.value)}), try c.print("write the literal alone: `const {s}: {s} = {s}`", .{ d.name.text, if (d.type_name) |w| w.text else x.kind.call.callee.text, try c.text(x.kind.call.args[0]) }));
        return c.err_expr;
    }
    // A container is a constant only empty: anything else in it was made by running code.
    // Another constant is empty too; `[]` and `List<T>.from([])` are, and their errors write
    // `.new()`.
    const passes = switch (x.kind) {
        .name => true,
        .path_call => |pc| pc.value,
        .array_lit => |items| items.len == 0,
        else => isNew(x) or emptyFrom(x) != null,
    };
    if (isContainer(c.table.list, t) and !passes) {
        const written = if (d.type_name) |w| w.text else try c.tn(t);
        try c.report(d.value.start, "constant-value", try c.print("a constant `List`, `Map` or `Set` is an empty one, `{s}.new()`, which allocates nothing, and `{s}` is not", .{ written, try c.text(d.value) }), try constFunctionFix(c.diags, d, written));
        return c.err_expr;
    }
    if (!try constForm(c, d.value, t, .decl)) return c.err_expr;
    const before = c.diags.items.items.len;
    const v = try expr(c, d.value, t);
    if (v.type == .err or c.erredSince(before)) return c.err_expr;
    const name = d.name.text;
    if (v.type != t) {
        const fix = if (converts(v.type, t))
            try c.print("{s}, as in `const {s}: {s} = {s}`, or declare `{s}: {s}`", .{ convertVerb(d.value, "the value"), name, try c.tn(t), try c.converted(t, d.value), name, try c.tn(v.type) })
        else
            try c.print("declare `{s}: {s}`", .{ name, try c.tn(v.type) });
        try c.report(d.value.start, "type-mismatch", try c.print("`{s}` is declared {f}, but its value is {f}", .{ name, try written_types.typeAt(c, t, c.src, if (d.type_name) |w| w.start else null), (try written_types.valueType(c, v)).withArticle() }), fix);
        return c.err_expr;
    }
    var check: ConstParts = .{ .checker = c, .outer_at = d.value.start };
    try check.expression(.{ .hooks = &check }, v);
    if (!check.valid) return c.err_expr;
    const errors = c.diags.items.items.len;
    if (try fold(c, v, .{})) |folded| return folded;
    if (c.diags.items.items.len == errors) {
        try c.report(d.value.start, "constant-value", try c.print("a constant's value is a literal, or operators and number conversions applied to literals and other constants, and `{s}` is not one", .{try c.text(d.value)}), "write the value itself; or compute it where it is needed, with a `let` in the function");
    }
    return c.err_expr;
}

pub const const_call_fix = "write a literal and pin it with a test that computes the value; or make it once, in `main` or in a constructor, and pass it to what needs it";

/// Check what the operands hold even when an operator won't evaluate them.
/// Folding can short-circuit arithmetic, but not the rules for what a constant names.
const ConstParts = struct {
    checker: *Checker,
    outer_at: u32,
    valid: bool = true,

    const Walk = @import("../checked_walk.zig").Walk(*ConstParts, false);

    fn at(s: *const ConstParts, loc: ?*const C.Loc) u32 {
        if (loc) |site| if (std.mem.eql(u8, site.file, s.checker.src.name)) return locOffset(s.checker, site.*);
        return s.outer_at;
    }

    pub fn expression(s: *ConstParts, w: Walk, v: *C.Expr) error{OutOfMemory}!void {
        if (!s.valid) return;
        const c = s.checker;
        const outer = s.outer_at;
        s.outer_at = s.at(v.location());
        defer s.outer_at = outer;
        switch (v.kind) {
            .struct_lit, .variant, .array_lit, .wrap, .null, .func => {
                if (try notConstType(c.diags, c.table.list, c.src, s.outer_at, null, v.type)) {
                    s.valid = false;
                    return;
                }
            },
            .call => if (emptyContainer(c, v)) return,
            else => {},
        }
        try w.of(v.*);
    }

    pub fn funcValue(_: *ConstParts, _: @FieldType(C.Expr.Kind, "func"), _: Type) error{OutOfMemory}!void {}

    pub fn call(s: *ConstParts, _: Walk, invoked: C.Call) error{OutOfMemory}!void {
        if (!s.valid) return;
        try s.checker.report(s.at(invoked.loc), "constant-value", "this expression calls a function, and nothing runs at compile time", const_call_fix);
        s.valid = false;
    }
};

/// Like a `const` initializer, with optional values allowed too.
pub fn fieldDefault(c: *Checker, field: TypeInfo.Field, d: *TypeInfo.FieldDefault, needed: *?Type) !*C.Expr {
    c.in_constant = true;
    defer c.in_constant = false;
    const e = d.expr;
    if (field.type == .err) return c.err_expr;
    if (field.indirect) {
        try c.report(e.start, "field-default", "an `indirect` field needs a heap allocation, which `..` never hides", "remove the default and give the field in the literal");
        return c.err_expr;
    }
    if (!try constForm(c, e, field.type, .field)) return c.err_expr;
    const before = c.diags.items.items.len;
    var v = try expr(c, e, field.type);
    if (v.type == .err or c.erredSince(before)) return c.err_expr;
    if (field.type.isOptional() and v.type == field.type.item()) v = try c.coerce(v, field.type);
    if (v.type != field.type) {
        const fix = if (converts(v.type, field.type))
            try c.print("{s}, as in `{s}`", .{ convertVerb(e, "the default"), try c.converted(field.type, e) })
        else
            try c.print("give a constant of type `{s}`, or remove the default and give the field in the literal", .{try c.tn(field.type)});
        try c.report(e.start, "type-mismatch", try c.print("`{s}` has type `{s}`, but its default has type `{s}`", .{ field.name, try c.tn(field.type), try c.tn(v.type) }), fix);
        return c.err_expr;
    }
    const value = try foldDefault(c, d, v, .{ .needed = needed });
    d.specialize = c.table.list.isOpen(value.type) or needed.* != null;
    return value;
}

pub fn foldDefault(c: *Checker, d: *const TypeInfo.FieldDefault, v: *const C.Expr, types: FoldTypes) !*C.Expr {
    const errors = c.diags.items.items.len;
    if (try fold(c, v, types)) |folded| return folded;
    if (!c.erredSince(errors)) try c.report(d.expr.start, "constant-value", "a field's default must be a constant value", "write a constant, or remove the default and give the field in the literal");
    return c.err_expr;
}

/// Reports constant `d`, written with no type: the fix writes the type of its value, which
/// its literals show (see `literalType`), or which it has, as another constant's. A value no
/// constant holds gets that error instead.
fn missingType(c: *Checker, d: ast.Const) !void {
    const typed = parser.typedLiteral(d.value);
    const value = if (typed) |call| call.args[0] else d.value;
    const ty = if (typed) |call| call.callee.text else if (try literalType(c.arena, value)) |lit| exported: {
        // An `export const` is of a fixed width (see `exports.constants`): a literal's
        // `usize` would be its next error.
        if (d.exported != null and std.mem.eql(u8, lit, "usize")) break :exported "u64";
        break :exported lit;
    } else checked: {
        // The value's own type, where it has one and no error; its errors come below. A
        // constant it reads first reports its own.
        const diags = c.diags;
        defer c.diags = diags;
        defer c.const_diags = null;
        var scratch: diag.List = .{ .arena = c.arena };
        c.diags = &scratch;
        c.const_diags = diags;
        const v = try expr(c, value, .err);
        c.diags = diags;
        c.const_diags = null;
        if (v.type == .err or scratch.items.items.len > 0) break :checked null;
        if (try notConstType(c.diags, c.table.list, c.src, value.start, d, v.type)) return;
        const root = stripParens(value);
        break :checked if (root.kind == .struct_lit) root.kind.struct_lit.type_name.text else try c.tn(v.type);
    };
    if (!try constForm(c, value, .err, .decl)) return;
    const name = d.name.text;
    const keyword = if (d.exported != null) "export const" else if (d.public) "pub const" else "const";
    const message = try c.print("`{s}` has no type: a constant's type is always written, because nothing is inferred outside a function body", .{name});
    const t = ty orelse return c.report(d.name.start, "missing-type", message, try c.print("write the type of its value after the name, as in `{s} {s}: … = {s}`", .{ keyword, name, try c.text(value) }));
    const from_c = if (fromC(value)) |k| (if (needsContext(value)) try c.print(" (C's type is `{s}`)", .{k.c_type}) else "") else "";
    // The edit starts after the name, which other errors may be at.
    const written = try c.print(": {s} = {s}", .{ t, try c.text(value) });
    const edit = try c.arena.dupe(diag.Piece, &.{.{ .start = d.name.start + @as(u32, @intCast(name.len)), .end = d.value.end, .text = written }});
    try c.reportFix(d.name.start, "missing-type", message, .{ .text = try c.print("write its type after the name: `{s} {s}{s}`{s}", .{ keyword, name, written, from_c }), .edit = edit });
}

/// Reports each part of `e`, the value of a constant, that is none of a constant's:
/// a literal, a constant, `T.MIN` or `T.MAX`, an operator, or a number conversion.
/// Returns whether there was none.
fn constForm(c: *Checker, e: *const ast.Expr, want: Type, context: enum { decl, field }) error{OutOfMemory}!bool {
    switch (e.kind) {
        .int, .float, .bool, .string, .char, .span, .bad => return true,
        .null => if (context == .field) return true,
        .paren => |inner| return constForm(c, inner, want, context),
        .array_lit => |items| {
            const item = if (c.table.list.arrayOf(want)) |a| a.item else .err;
            var ok = true;
            for (items) |x| ok = try constForm(c, x, item, context) and ok;
            return ok;
        },
        .unary => |u| return constForm(c, u.operand, if (u.op == .not) .bool else want, context),
        .binary => |b| if (b.op != .default) {
            // A comparison's operands are of a type the constant's doesn't tell.
            const operand: Type = if (b.op.isComparison() or b.op == .@"and" or b.op == .@"or") (if (b.op == .@"and" or b.op == .@"or") .bool else .err) else want;
            return try constForm(c, b.lhs, operand, context) and try constForm(c, b.rhs, operand, context);
        },
        .name => |n| if (findConst(c, n) != null) return true,
        // Another module's constant, as `scan::max_digits`: what else it names has its
        // error when the value is checked.
        .path_call => |pc| if (pc.value) {
            // An enum constant of `c.h`: what else it names has its error when checked.
            if (std.mem.eql(u8, pc.module.text, "c")) return true;
            if (c.file.lookup(pc.module.text)) |m| if (c.moduleConst(m, pc.name.text) != null) return true;
        },
        .call => |call| if (try written_types.primitiveNamed(c, &.{ .kind = .{ .name = call.callee.text }, .start = call.callee.start, .end = call.callee.start + @as(u32, @intCast(call.callee.text.len)) }) != null or
            (context == .field and numeric.paramNamed(c, call.callee.text) != null))
        {
            for (call.args) |a| if (!try constForm(c, a, .err, context)) return false;
            return true;
        },
        .field => |f| if (typeLimit(e) != null or try written_types.primitiveNamed(c, f.object) != null or
            (c.table.resolving == null and f.object.kind == .name and c.namesType(f.object.kind.name))) return true,
        // A struct or variant of constants, but not in an array length, which is worked
        // out before any struct's fields are.
        .struct_lit => |lit| if (c.table.resolving == null) {
            var ok = true;
            for (lit.fields) |f| ok = try constForm(c, f.value, .err, context) and ok;
            return ok;
        },
        // An empty container: what else it calls has its error when the value is checked.
        .method_call => if (isNew(e) and (isContainer(c.table.list, want) or containerCall(e, "new") != null)) return true,
        else => {},
    }
    const x = try c.text(e);
    // `List<T>.from([])`, the empty list another way.
    if (emptyFrom(e)) |written| {
        const empty = try c.print("{s}.new()", .{written});
        const of = if (context == .field) "a field's default" else "a constant's value";
        try c.reportEdit(e.start, "constant-value", try c.print("{s} calls no function, and `{s}` calls one: an empty list is `{s}`, which allocates nothing and is a constant", .{ of, x, empty }), .of(e, empty));
        return false;
    }
    const what = switch (e.kind) {
        .path_call => |pc| if (pc.value) try c.print("names no constant of `{s}`", .{pc.module.text}) else "calls a function, and nothing runs at compile time",
        .call, .method_call => if (isCall(e)) "calls a function, and nothing runs at compile time" else "is not one",
        .interp => "interpolates, which makes a new `String` when it runs",
        .null => "stands for no value, and a constant always has one",
        .name => |n| if (findFn(c, n) != null) try c.print("names the function `{s}`, which is no constant", .{n}) else try c.print("names no constant", .{}),
        else => "is not one",
    };
    if (context == .field) {
        try c.report(e.start, "constant-value", try c.print("a field's default must be constant: `{s}` {s}", .{ x, what }), "write a constant, or remove the default and give the field in the literal");
        return false;
    }
    const message = try c.print("a constant's value is a literal, or operators and number conversions applied to literals and other constants, and `{s}` {s}", .{ x, what });
    const fix = if (isCall(e))
        const_call_fix
    else if (e.kind == .name and findFn(c, e.kind.name) == null) fix: {
        // A constant's name is in capitals: `unknown_flag` is declared `UNKNOWN_FLAG`.
        const n = e.kind.name;
        const spelled = if (ast.isConstantName(n)) n else try ast.toConstantName(c.arena, n);
        const name = if (ast.isConstantName(spelled)) spelled else "VALUE";
        const here = if (std.mem.eql(u8, name, n)) "" else try c.print(", and write `{s}` here", .{name});
        if (want == .err) break :fix try c.print("declare it as `const {s}` with the type and value it needs{s}; or write the value itself", .{ name, here });
        break :fix try c.print("declare it, as in `const {s}: {s} = {s}`{s}; or write the value itself", .{ name, try c.tn(want), try valueExample(c, want), here });
    } else if (e.kind == .null)
        "write its value; a value that may be missing is a `?T` in the function that needs it"
    else
        "write the value itself; or compute it where it is needed, with a `let` in the function";
    try c.report(e.start, "constant-value", message, fix);
    return false;
}

/// A value a constant's value is worked out in: an integer of any type, a float, rounded
/// to an `f32` where it is one, a `bool`, the bytes of a string, or the nanoseconds of
/// a span. The operator table has made a span's operators operators on its nanoseconds
/// (`constSpanBinary`), so a span is worked out as an integer is; `span` only marks the
/// nanoseconds of one, for a message, and is wrapped again where the table makes a span.
const Folded = union(enum) { int: i128, float: f64, bool: bool, string: []const u8, span: i64, deferred: Type, overflow };

// A substitution is an interned chain of type arguments. Zero is the empty chain.
const Binding = struct { parent: usize, param: Type, member: Type };
const BoundExpr = struct { binding: usize, expr: *const C.Expr };

pub const BodyFolds = struct {
    plain: std.AutoHashMapUnmanaged(*const C.Expr, ?Folded) = .empty,
    bound: std.AutoHashMapUnmanaged(BoundExpr, ?Folded) = .empty,
    bindings: std.AutoArrayHashMapUnmanaged(Binding, void) = .empty,

    fn deinit(f: *BodyFolds) void {
        f.plain.deinit(std.heap.smp_allocator);
        f.bound.deinit(std.heap.smp_allocator);
        f.bindings.deinit(std.heap.smp_allocator);
    }
};

/// A probe substitutes only the bare number types needed to evaluate the
/// value. It doesn't create type instances. Declaration materialization (`fold`)
/// also substitutes the types of containers.
pub const FoldTypes = struct {
    body: ?*BodyFolds = null,
    binding: usize = 0,
    from: []const Type = &.{},
    to: []const Type = &.{},
    needed: ?*?Type = null,

    fn ty(s: FoldTypes, report: ?*Checker, t: Type) !Type {
        var id = s.binding;
        while (id != 0) {
            const b = s.body.?.bindings.keys()[id - 1];
            if (t == b.param) return b.member;
            id = b.parent;
        }
        if (s.needed != null) {
            for (s.from, s.to) |p, a| if (t == p) return a;
            return t;
        }
        if (s.from.len == 0) return t;
        return report.?.table.list.subst(t, s.from, s.to);
    }

    fn isOpen(s: FoldTypes, report: ?*Checker, t: Type) bool {
        // In a body only foldable numeric nodes can return `.deferred`. A local
        // or call remains unknown even when its type is a bound parameter.
        if (s.body != null) return t.namedIndex() != null;
        return s.needed != null and report.?.table.list.isOpen(t);
    }
};

/// The literal `v`, the checked value of a constant, stands for: its operators and
/// conversions worked out as the program would at run time. What would fail a check
/// there doesn't compile. Null after an error.
fn fold(c: *Checker, v: *const C.Expr, types: FoldTypes) error{OutOfMemory}!?*C.Expr {
    const t = try types.ty(c, v.type);
    if (t == .err) return null;
    switch (v.kind) {
        .call => |call| if (emptyContainer(c, v)) {
            if (try emptyValue(c, t, call.location() orelse c.loc(0))) |empty| return empty;
        },
        .ptr_null => return c.new(t, v.kind),
        .struct_lit => |record| if (!c.isStdType(t, "std::Duration")) {
            if (try heapField(c, c.table.typeAt(t.namedIndex().?).record(), record.loc, "struct", "remove the default and give the field in the literal")) return null;
            var folded = record;
            folded.fields = try foldItems(c, record.fields, types) orelse return null;
            return c.new(t, .{ .struct_lit = folded });
        },
        .null => return c.new(t, v.kind),
        .wrap => |inner| return c.new(t, .{ .wrap = try fold(c, inner, types) orelse return null }),
        .variant => |variant| {
            if (try heapField(c, c.table.typeAt(t.namedIndex().?).variantRecord(variant.index), variant.loc, "variant", "choose a variant with no allocation, or remove the default and give the field in the literal")) return null;
            var folded = variant;
            folded.fields = try foldItems(c, variant.fields, types) orelse return null;
            return c.new(t, .{ .variant = folded });
        },
        .array_lit => |items| return c.new(t, .{ .array_lit = try foldItems(c, items, types) orelse return null }),
        else => {},
    }
    const r = try foldValue(c, v, types) orelse return null;
    return switch (r) {
        .int => |n| try c.new(t, .{ .int = n }),
        .float => |x| try c.new(t, .{ .float = x }),
        .bool => |b| try c.new(.bool, .{ .bool = b }),
        .string => |s| try c.new(.string, .{ .string = s }),
        .span => |n| try c.spanOf(try c.new(.i64, .{ .int = n }), v.kind.struct_lit.loc),
        .overflow => unreachable, // Declaration folding reports before returning.
        .deferred => |param| blk: {
            const needed = types.needed.?;
            if (needed.* == null) needed.* = param;
            break :blk try c.new(t, v.kind);
        },
    };
}

/// Whether `v` is `List<T>.new()`, `Map<K, V>.new()` or `Set<T>.new()`: an empty container,
/// which allocates nothing and so is a constant, worked out by `emptyValue`.
fn emptyContainer(c: *Checker, v: *const C.Expr) bool {
    const call = v.kind.call;
    if (call.through != null or call.args.len != 0) return false;
    const sig = c.table.sigAt(call.func).*;
    return sig.src.in_std and std.mem.endsWith(u8, sig.name, ".new") and isContainer(c.table.list, v.type);
}

/// The value `std`'s `.new()` makes of `t`, an empty container: it allocates nothing, so
/// each of its pointers points nowhere, each of its numbers is 0, and each container in
/// it is empty. Each use of the literal is a new value, which owns nothing yet. Null where
/// `t` holds anything else. `std`'s `.new()` of each (and of the table a map and a set
/// hold) writes exactly this value, and must keep to it: nothing here reads its body. The
/// case `expressions/empty_container_std_new` compares the two, field by field.
fn emptyValue(c: *Checker, t: Type, at: C.Loc) !?*C.Expr {
    if (c.table.list.pointee(t) != null) return try c.new(t, .ptr_null);
    if (t.isInt()) return try c.new(t, .{ .int = 0 });
    const i = t.namedIndex() orelse return null;
    const info = c.table.typeAt(i).*;
    if (!info.src.in_std or info.variants != null or info.param) return null;
    const fields = try c.arena.alloc(*C.Expr, info.fields.len);
    for (info.fields, fields) |f, *x| x.* = try emptyValue(c, f.type, at) orelse return null;
    return try c.new(t, .{ .struct_lit = .{ .fields = fields, .loc = at } });
}

/// Whether `e` is `T.new()`, written on a name.
fn isNew(e: *const ast.Expr) bool {
    const inner = stripParens(e);
    if (inner.kind != .method_call) return false;
    const m = inner.kind.method_call;
    return !m.arrow and m.args.len == 0 and stripParens(m.object).kind == .name and std.mem.eql(u8, m.name.text, "new");
}

/// The type written in `e` when it is `List<T>.from([])`, an empty list made by a call.
fn emptyFrom(e: *const ast.Expr) ?[]const u8 {
    const written = containerCall(stripParens(e), "from") orelse return null;
    const args = stripParens(e).kind.method_call.args;
    if (args.len != 1) return null;
    const arg = stripParens(args[0]);
    return if (arg.kind == .array_lit and arg.kind.array_lit.len == 0) written else null;
}

/// The container type `e` names when it is a call of `name` on one written as a type, as
/// `List<Entry>.new()`: the type as written.
fn containerCall(e: *const ast.Expr, name: []const u8) ?[]const u8 {
    if (e.kind != .method_call) return null;
    const m = e.kind.method_call;
    const object = stripParens(m.object);
    if (m.arrow or object.kind != .name or !std.mem.eql(u8, m.name.text, name)) return null;
    const written = object.kind.name;
    const base = if (std.mem.startsWith(u8, written, "std::")) written["std::".len..] else written;
    for ([_][]const u8{ "List<", "Map<", "Set<" }) |prefix| if (std.mem.startsWith(u8, base, prefix)) return written;
    return null;
}

/// Reports the first `indirect` field of `r`, a struct or variant built at `at`: a
/// constant never allocates. A constant's own type is refused before (see
/// `notConstType`), so this is a field default's.
fn heapField(c: *Checker, r: Record, at: ?C.Loc, what: []const u8, fix: []const u8) !bool {
    for (r.fields) |f| if (f.indirect) {
        try c.report(locOffset(c, at.?), "field-default", try c.print("this {s}'s `indirect` field `{s}` needs a heap allocation, which `..` never hides", .{ what, f.name }), fix);
        return true;
    };
    return false;
}

fn foldItems(c: *Checker, values: []const *C.Expr, types: FoldTypes) !?[]*C.Expr {
    if (values.len == 0) return &.{};
    const items = try c.arena.alloc(*C.Expr, values.len);
    var ok = true;
    for (values, items) |v, *item| item.* = try fold(c, v, types) orelse blk: {
        ok = false;
        break :blk c.err_expr;
    };
    return if (ok) items else null;
}

fn foldValue(report: ?*Checker, v: *const C.Expr, types: FoldTypes) error{OutOfMemory}!?Folded {
    if (types.body) |values| switch (v.kind) {
        .binary, .neg, .bit_not, .not, .convert, .wrap_convert => {
            const key: BoundExpr = .{ .binding = types.binding, .expr = v };
            if (types.binding == 0) {
                if (values.plain.get(v)) |value| return value;
            } else if (values.bound.get(key)) |value| return value;
            if (fresh_stack.low()) return fresh_stack.call(foldValue, .{ report, v, types });
            const value = asOperand(try foldStep(null, v, types));
            if (types.binding == 0) {
                try values.plain.put(std.heap.smp_allocator, v, value);
            } else try values.bound.put(std.heap.smp_allocator, key, value);
            return value;
        },
        else => {},
    };
    return asOperand(try foldStep(report, v, types));
}

// A failure in an operand doesn't determine the result of the enclosing step.
fn asOperand(value: ?Folded) ?Folded {
    const x = value orelse return null;
    return if (x == .overflow) null else x;
}

/// Body checks report only the current step: operands have already been checked.
/// Declaration folding has no body cache and forwards the reporter to its operands.
fn foldStep(report: ?*Checker, v: *const C.Expr, types: FoldTypes) error{OutOfMemory}!?Folded {
    const operands = if (types.body == null) report else null;
    const t = try types.ty(report, v.type);
    const open = types.isOpen(report, t);
    switch (v.kind) {
        .int => |n| return if (open) .{ .deferred = t } else if (t.isFloat()) .{ .float = if (t == .f32) @as(f32, @floatFromInt(n)) else @floatFromInt(n) } else .{ .int = n },
        .param_float => |x| return if (open) .{ .deferred = t } else if (t.isFloat()) .{ .float = if (t == .f32) x.f32 else x.f64 } else null,
        .type_const => |k| {
            if (open) return .{ .deferred = t };
            if (!t.isNumber()) return null;
            const value = k.of(t);
            return if (t.isFloat()) .{ .float = value.float } else .{ .int = value.int };
        },
        .float => |x| return .{ .float = x },
        .bool => |b| return .{ .bool = b },
        .string => |s| return .{ .string = s },
        .not => |operand| {
            const x = try foldValue(operands, operand, types) orelse return null;
            return if (x == .deferred) x else .{ .bool = !x.bool };
        },
        .bit_not => |operand| {
            const x = try foldValue(operands, operand, types) orelse return null;
            if (x == .deferred) return x;
            if (!t.isInt()) return null;
            // Every bit flipped, in the type's width.
            return .{ .int = if (t.isSigned()) -x.int - 1 else t.max() - x.int };
        },
        .neg => |n| {
            const x = try foldValue(operands, n.operand, types) orelse return null;
            if (x == .deferred) return x;
            if (x == .float) return .{ .float = -x.float };
            if (x == .span) {
                const c = report orelse unreachable;
                return foldedSpan(c, -@as(i256, x.span), n.loc, try c.print("`-({s})`", .{try lexer.spanText(c.arena, x.span)}));
            }
            if (!t.isInt()) return null;
            const y = -@as(i256, x.int);
            if (intFits(y, t)) return .{ .int = @intCast(y) };
            if (report) |c| {
                try intRange(c, y, &.{x.int}, t, n.loc, if (x.int < 0) try c.print("`-({d})`", .{x.int}) else try c.print("`-{d}`", .{x.int}), null);
                return null;
            }
            return .overflow;
        },
        .convert => |cv| {
            const from = try types.ty(report, cv.operand.type);
            const x = try foldValue(operands, cv.operand, types) orelse return null;
            if (x == .deferred) return x;
            if (open) return .{ .deferred = t };
            if (!(t.isNumber() and from.isNumber()) and !(t.isInt() and from == .bool)) return null;
            if (t.isFloat()) {
                // A float conversion may take a non-finite name in either direction.
                // `floats.scan` checks the operand's spelling.
                if (x == .float and !std.math.isFinite(x.float)) return x;
                // Rounded once, to the type itself.
                const f: f64 = if (x == .float) x.float else if (t == .f32) @as(f32, @floatFromInt(x.int)) else @floatFromInt(x.int);
                if (t == .f32 and x == .float and std.math.isFinite(x.float) and std.math.isInf(@as(f32, @floatCast(x.float)))) {
                    if (report) |c| try f32Range(c, locOffset(c, cv.loc), x.float);
                    return null;
                }
                return foldedFloat(report, f, t, cv.loc);
            }
            return foldToInt(report, x, from, t, cv.loc);
        },
        .wrap_convert => |inner| {
            if (types.body == null) return null;
            const x = try foldValue(operands, inner, types) orelse return null;
            if (x == .deferred) return x;
            if (open) return .{ .deferred = t };
            return if (t.isInt() and x == .int) .{ .int = wrapTo(x.int, t) } else null;
        },
        .binary => |b| {
            const lt = try types.ty(report, b.lhs.type);
            if (report == null and !lt.isNumber() and lt != .bool and lt != .string and !types.isOpen(report, lt)) return null;
            const l = try foldValue(operands, b.lhs, types) orelse return null;
            // A deferred left operand only delays the right of a short-circuiting
            // operator. Check eager operands now even if the result depends on a type.
            const short_circuit = switch (b.op) {
                .@"and" => l == .deferred or !l.bool,
                .@"or" => l == .deferred or l.bool,
                else => false,
            };
            if (short_circuit) return l;
            const r = try foldValue(operands, b.rhs, types) orelse return null;
            if (l == .deferred) return l;
            if (r == .deferred) return r;
            return foldBinary(report, b.op, l, r, lt, b.loc, types.body != null);
        },
        // A span, of the nanoseconds a literal or an operator of the table gives.
        .struct_lit => |s| {
            if (report == null or !report.?.isStdType(t, "std::Duration")) return null;
            const x = try foldValue(report, s.fields[0], types) orelse return null;
            return if (x == .deferred) x else .{ .span = @intCast(x.int) };
        },
        // A span's nanoseconds, which the table works on: still marked as a span's.
        .field => |f| return if (report != null) foldValue(report, f.object, types) else null,
        // A container such as `Choice<T>.None` is fine on its own, but
        // evaluating an operation on it (e.g. `==`) may depend on an open
        // interface constraint. Refuse that at the default's declaration.
        else => {
            if (types.needed != null and open) for (report.?.field_scope) |p| {
                const ts = report.?.table.list;
                if (ts.mentions(t, p.type) and numeric.setOf(ts.typeSlice(), p.type).count() == 0)
                    return .{ .deferred = p.type };
            };
            return null;
        },
    }
}

/// Truncate before checking the range. MIN and MAX + 1 are exact in f64;
/// a 64-bit MAX is not (for example, `f64(i64.MAX)` rounds up to 2^63).
pub fn floatToInt(f: f64, t: Type) ?i128 {
    if (!t.isInt()) return null;
    const whole = @trunc(f);
    if (!(whole >= @as(f64, @floatFromInt(t.min())) and whole < @as(f64, @floatFromInt(t.max() + 1)))) return null;
    return @intFromFloat(whole);
}

test floatToInt {
    const expect = std.testing.expectEqual;
    try expect(@as(?i128, -128), floatToInt(-128.75, .i8));
    try expect(@as(?i128, null), floatToInt(-129.0, .i8));
    try expect(@as(?i128, 0), floatToInt(-0.5, .u64));
    try expect(@as(?i128, null), floatToInt(-1.0, .u64));
    try expect(@as(?i128, std.math.minInt(i64)), floatToInt(-0x1p63, .i64));
    try expect(@as(?i128, null), floatToInt(-0x1.0000000000001p63, .i64));
    try expect(@as(?i128, 9_223_372_036_854_774_784), floatToInt(0x1.fffffffffffffp62, .i64));
    try expect(@as(?i128, null), floatToInt(0x1p63, .i64));
    try expect(@as(?i128, 18_446_744_073_709_549_568), floatToInt(0x1.fffffffffffffp63, .u64));
    try expect(@as(?i128, null), floatToInt(0x1p64, .u64));
    try expect(@as(?i128, null), floatToInt(std.math.nan(f64), .i64));
    try expect(@as(?i128, null), floatToInt(std.math.inf(f64), .u64));
}

fn foldToInt(report: ?*Checker, x: Folded, from: Type, t: Type, site: C.Loc) !?Folded {
    switch (x) {
        .bool => |b| return .{ .int = @intFromBool(b) },
        .int => |n| {
            if (intFits(n, t)) return x;
            if (report) |c| try intRange(c, n, &.{}, t, site, try c.print("`{s}({d})`", .{ try c.tn(t), n }), null);
        },
        .float => |f| {
            if (floatToInt(f, t)) |n| return .{ .int = n };
            if (report) |c| {
                const fix = if (std.math.isFinite(f)) "correct the value, or use a type that holds it" else "use a finite value: no integer type holds NaN or infinity";
                try c.report(locOffset(c, site), "constant-range", try c.print("`{s}({s})`, of {f}, doesn't fit in `{s}`, which holds {d} to {d}", .{ try c.tn(t), try floatText(c, f), diag.an(try c.tn(from)), try c.tn(t), t.min(), t.max() }), fix);
            }
        },
        else => unreachable,
    }
    return null;
}

/// Checks a typed integer step in a body. Declarations and expressions of
/// literals alone have their own rules. A typed step in a generic body must
/// overflow under every substitution to be rejected here.
fn intOverflow(c: *Checker, e: *const ast.Expr, v: *const C.Expr) !bool {
    const values = c.body_folds orelse return false;
    const site, const wrapping: ?ast.BinOp = switch (e.kind) {
        .unary => |u| if (u.op == .neg and v.kind == .neg) .{ v.kind.neg.loc, null } else return false,
        .binary => |b| switch (b.op) {
            .add, .sub, .mul, .div => if (v.kind == .binary) .{ v.kind.binary.loc, wrappingOp(b.op) } else return false,
            else => return false,
        },
        else => return false,
    };
    if (!numeric.isInt(c.table.types(), v.type)) return false;
    const errors = c.diags.items.items.len;
    const types: FoldTypes = .{ .body = values };
    const step = try foldStep(c, v, types) orelse return c.erredSince(errors);
    if (step != .deferred) return false;
    // Leave the runtime check in place if a proof needs too many substitutions.
    var budget: usize = 256;
    if (!try allOverflow(c, v, types, step.deferred, &budget)) return false;
    const fix = if (wrapping) |op|
        try c.print("change the operands so the result fits, or use `{s}` if wrapping is intended", .{op.symbol()})
    else if (v.kind == .neg)
        "negate a value other than the minimum"
    else
        "use a dividend other than the minimum or a nonzero divisor other than `-1`";
    try c.report(locOffset(c, site), "constant-range", try c.print("`{s}` overflows for every type argument allowed by the bounds", .{try c.text(e)}), fix);
    return true;
}

/// Split only on parameters that evaluation actually needs. Unknown operands,
/// other failures, and in-range results all leave this step unproved.
fn allOverflow(c: *Checker, v: *const C.Expr, types: FoldTypes, param: Type, budget: *usize) error{OutOfMemory}!bool {
    if (fresh_stack.low()) return fresh_stack.call(allOverflow, .{ c, v, types, param, budget });
    const info = c.table.typeAt(param.namedIndex() orelse return false).*;
    if (!info.param or info.constraint_error or info.numeric.count() == 0) return false;
    var any = false;
    var probe = types;
    for (Type.integers ++ Type.floats) |member| {
        if (!numeric.admits(info.numeric, member)) continue;
        if (info.std_ifaces.contains(.hash) and c.table.list.unhashed(member) != null) continue;
        if (budget.* == 0) return false;
        budget.* -= 1;
        any = true;
        const binding = try types.body.?.bindings.getOrPut(std.heap.smp_allocator, .{ .parent = types.binding, .param = param, .member = member });
        probe.binding = binding.index + 1;
        const step = try foldStep(null, v, probe) orelse return false;
        switch (step) {
            .overflow => {},
            .deferred => |next| if (!try allOverflow(c, v, probe, next, budget)) return false,
            else => return false,
        }
    }
    return any;
}

/// A checked integer conversion in a body. Top-level `const`s already use `fold`.
pub fn intConversionFails(c: *Checker, t: Type, arg: *const ast.Expr, operand: *const C.Expr, site: C.Loc) !bool {
    const from = operand.type;
    if (!t.isInt() or !from.isNumber() or (from.isInt() and t.holdsAll(from)) or c.table.consts.stack.items.len != 0) return false;
    const x = try foldValue(null, operand, .{}) orelse return false;
    if (try foldToInt(null, x, from, t, site) != null) return false;
    // Returning an error here skips the outer float scan. Diagnose an invalid
    // float subexpression before diagnosing the conversion of its result.
    if (!try floats.scan(c, arg, operand)) _ = try foldToInt(c, x, from, t, site);
    return true;
}

/// A concrete integer operand's value, if known without evaluating a local or a call.
pub fn knownInt(c: *Checker, v: *const C.Expr) !?i128 {
    const x = try foldValue(null, v, .{ .body = c.body_folds }) orelse return null;
    return if (x == .int) x.int else null;
}

/// `l op r`, worked out on two values of type `t`, at `site`.
fn foldBinary(report: ?*Checker, op: ast.BinOp, l: Folded, r: Folded, t: Type, site: C.Loc, body: bool) error{OutOfMemory}!?Folded {
    if (l == .span or r == .span) return foldSpanBinary(report orelse unreachable, op, l, r, site);
    switch (l) {
        .span, .deferred, .overflow => unreachable,
        .bool => |a| {
            const b = r.bool;
            return .{ .bool = switch (op) {
                .@"and" => a and b,
                .@"or" => a or b,
                .eq => a == b,
                .ne => a != b,
                else => unreachable,
            } };
        },
        .string => |a| {
            const order = std.mem.order(u8, a, r.string);
            return .{ .bool = order.compare(compareOp(op)) };
        },
        .float => |a| {
            const b = r.float;
            if (op.isComparison()) return .{ .bool = std.math.compare(a, compareOp(op), b) };
            // An `f32` is worked out in `f32`, as C does.
            const x: f64 = if (t == .f32) @floatCast(floatOp(f32, op, @floatCast(a), @floatCast(b))) else floatOp(f64, op, a, b);
            return foldedFloat(report, x, t, site);
        },
        .int => |a| {
            const b = r.int;
            if (op.isComparison()) return .{ .bool = std.math.compare(a, compareOp(op), b) };
            const x: i256 = a;
            const y: i256 = b;
            const z: i256 = switch (op) {
                .add => x + y,
                .sub => x - y,
                .mul => x * y,
                .add_wrap => return .{ .int = wrapTo(x + y, t) },
                .sub_wrap => return .{ .int = wrapTo(x - y, t) },
                .mul_wrap => return .{ .int = wrapTo(x * y, t) },
                .div, .rem => blk: {
                    if (b == 0) {
                        if (report) |c| try c.report(locOffset(c, site), "constant-range", try c.print("`{d} {s} {d}` divides by zero", .{ a, op.symbol(), b }), "correct the value");
                        return null;
                    }
                    break :blk if (op == .div) @divTrunc(x, y) else @rem(x, y);
                },
                .bit_and => return .{ .int = a & b },
                .bit_or => return .{ .int = a | b },
                .bit_xor => return .{ .int = a ^ b },
                .shl, .shr => {
                    if (b < 0 or b >= t.bits()) {
                        if (report) |c| try c.report(locOffset(c, site), "constant-range", try c.print("`{d} {s} {d}` shifts by {d}, and {f} is shifted by 0 to {d}", .{ a, op.symbol(), b, b, diag.an(try c.tn(t)), t.bits() - 1 }), "correct the amount");
                        return null;
                    }
                    const k: u8 = @intCast(b);
                    // Bits shifted out are dropped, and `>>` keeps the sign.
                    return .{ .int = if (op == .shl) wrapTo(x << k, t) else a >> @intCast(k) };
                },
                else => unreachable,
            };
            if (intFits(z, t)) return .{ .int = @intCast(z) };
            if (report) |c| {
                try intRange(c, z, &.{ x, y }, t, site, try c.print("`{d} {s} {d}`", .{ a, op.symbol(), b }), if (body) wrappingOp(op) else null);
                return null;
            }
            return .overflow;
        },
    }
}

fn wrappingOp(op: ast.BinOp) ?ast.BinOp {
    return switch (op) {
        .add => .add_wrap,
        .sub => .sub_wrap,
        .mul => .mul_wrap,
        else => null,
    };
}

/// `l op r` where a side is a span's nanoseconds and the other a span's or a count, an
/// `i64`: a row of the operator table, which the checker chose (`constSpanBinary`). Its
/// result is nanoseconds or a count, an `i64` either way.
fn foldSpanBinary(c: *Checker, op: ast.BinOp, l: Folded, r: Folded, site: C.Loc) !?Folded {
    const a: i256 = if (l == .span) l.span else l.int;
    const b: i256 = if (r == .span) r.span else r.int;
    if (op.isComparison()) return .{ .bool = std.math.compare(a, compareOp(op), b) };
    const text_ = try c.print("`{s} {s} {s}`", .{ try foldedText(c, l), op.symbol(), try foldedText(c, r) });
    switch (op) {
        .add => return foldedSpan(c, a + b, site, text_),
        .sub => return foldedSpan(c, a - b, site, text_),
        .mul => return foldedSpan(c, a * b, site, text_),
        .div => {
            if (b == 0) {
                try c.report(locOffset(c, site), "constant-range", try c.print("{s} divides by zero", .{text_}), "correct the value");
                return null;
            }
            const x = @divTrunc(a, b);
            // `D / D` is a count, which only the shortest span over `-1ns` overflows.
            if (l == .span and r == .span and x > std.math.maxInt(i64)) {
                try c.report(locOffset(c, site), "constant-range", try c.print("{s} is {d}, past the largest count a span divided by a span gives, an `i64`", .{ text_, x }), "correct the value");
                return null;
            }
            return foldedSpan(c, x, site, text_);
        },
        else => unreachable,
    }
}

/// A value as it is written: a span as its literal.
fn foldedText(c: *Checker, x: Folded) ![]const u8 {
    return if (x == .span) lexer.spanText(c.arena, x.span) else c.print("{d}", .{x.int});
}

/// The nanoseconds `x` of a span, which `text_` gives at `site`, or its error.
fn foldedSpan(c: *Checker, x: i256, site: C.Loc, text_: []const u8) !?Folded {
    if (x >= std.math.minInt(i64) and x <= std.math.maxInt(i64)) return .{ .int = @intCast(x) };
    try c.report(locOffset(c, site), "constant-range", try c.print("{s} is longer than any span of time: a `std::Duration` holds up to about 292 years", .{text_}), "correct the value");
    return null;
}

fn intFits(x: i256, t: Type) bool {
    return x >= t.min() and x <= t.max();
}

/// The error of `x`, too large or small for `t`. The fix names a type that holds the operands too.
fn intRange(c: *Checker, x: i256, operands: []const i256, t: Type, site: C.Loc, text_: []const u8, wrapping: ?ast.BinOp) !void {
    var lo = x;
    var hi = x;
    for (operands) |o| {
        lo = @min(lo, o);
        hi = @max(hi, o);
    }
    const range_fix = if (widerType(t, std.math.lossyCast(i128, lo), std.math.lossyCast(i128, hi))) |w|
        try c.print("correct the value, or use a type that holds it, such as `{s}`", .{try c.tn(w)})
    else
        "correct the value: no integer type holds it and its operands";
    const fix = if (wrapping) |op| try c.print("{s}; if wrapping is intended, use `{s}`", .{ range_fix, op.symbol() }) else range_fix;
    try c.report(locOffset(c, site), "constant-range", try c.print("{s} is {d}, which doesn't fit in `{s}`, which holds {d} to {d}", .{ text_, x, try c.tn(t), t.min(), t.max() }), fix);
}

/// The float `x` as a value of type `t`, at `site`: one that a literal writes. An infinity
/// or a NaN an operation gives is written by its name, `f64.INF` (design/expressions.md, Literals, operators and expressions); its name read alone, or negated, is no operation's, and `fold` takes it.
/// `floats.scan` has reported an operation of the program's own constants, with an edit;
/// what is left here is of C's numbers, as `c::BIG * 10.0`.
fn foldedFloat(report: ?*Checker, x: f64, t: Type, site: C.Loc) !?Folded {
    const v: f64 = if (t == .f32) @floatCast(@as(f32, @floatCast(x))) else x;
    if (std.math.isFinite(v)) return .{ .float = v };
    if (report) |c| try c.report(locOffset(c, site), "not-finite", try nonFiniteMessage(c, v, t), try c.print("write `{s}`", .{try nonFiniteName(c, v, t)}));
    return null;
}

/// The name of `x`, a value of the float type `t` that isn't finite: `f64.INF`, `-f64.INF`
/// or `f64.NAN`, and `f32`'s.
pub fn nonFiniteName(c: *Checker, x: f64, t: Type) ![]const u8 {
    const name = if (std.math.isNan(x)) "NAN" else "INF";
    return c.print("{s}{s}.{s}", .{ if (!std.math.isNan(x) and x < 0) "-" else "", try c.tn(t), name });
}

/// The error of an operation whose value of the float type `t`, `x`, isn't finite.
pub fn nonFiniteMessage(c: *Checker, x: f64, t: Type) ![]const u8 {
    return c.print("this value of {f} is {s}, and a value that isn't finite is written by its name", .{ diag.an(try c.tn(t)), if (std.math.isNan(x)) "not a number" else "an infinity" });
}

/// Reports `f32(x)` at `at`, of a finite `f64` constant `x` an `f32` can't hold, which
/// fails its check.
pub fn f32Range(c: *Checker, at: u32, x: f64) !void {
    try c.report(at, "constant-range", try c.print("`f32({s})` doesn't fit in `f32`, which holds about -3.4e38 to 3.4e38", .{try floatText(c, x)}), "correct the value, or keep it an `f64`");
}

/// A float for a message: its digits, or past 15 of them before the point, with an
/// exponent.
fn floatText(c: *Checker, x: f64) ![]const u8 {
    return if (@abs(x) < 1e15) c.print("{d}", .{x}) else c.print("{e}", .{x});
}

/// The offset of `site`, a place in this body's file.
fn locOffset(c: *Checker, site: C.Loc) u32 {
    return c.src.line_starts[site.line - 1] + site.col - 1;
}

/// Whether a field of struct `s` is hidden from this body: it is of another module, and
/// has no `pub`. A literal of it then compiles only in its module, and a type of `std`,
/// none of whose fields has `pub`, is known by its functions; `std`'s own modules make
/// one another's, as `time::monotonic` an `std::Instant`.
pub fn hidden(c: *Checker, s: u32) bool {
    const info = c.table.typeAt(s).*;
    if (info.isEnum() or seesOwn(c.src, info.src) or (c.src.in_std and info.src.in_std)) return false;
    for (info.fields) |f| if (!f.public) return true;
    return false;
}

/// Whether struct `s` is a `std::Handle`, which only a handle map's `add` makes.
pub fn isHandle(c: *Checker, s: u32) bool {
    const types = c.table.types();
    return infoAt(types, s).src.in_std and std.mem.eql(u8, infoAt(types, infoAt(types, s).decl(s)).name, "std::Handle");
}

/// Checks an expression. `want` is the type the context asks for; it gives a number
/// literal its type and is otherwise only a hint: the caller compares the result. A
/// value or an error, `T!E`, is reported here: only the few places that take one whole
/// check with `exprAny`.
pub fn expr(c: *Checker, e: *const ast.Expr, want: ?Type) error{OutOfMemory}!*C.Expr {
    const v = try exprAny(c, e, want);
    if (!v.type.isUnion()) return v;
    // Where an interface its error type is borrowed as is wanted, as `std::Error`, its
    // error is passed, tested or not here: the fix holds either way.
    if (want) |w| if (c.borrowedAs(v.type.unionError(), w) != null and c.borrowedAs(v.type.unionValue(), w) == null) {
        const x = try c.text(e);
        const fix = if ((try c.pathOf(e)).local != null)
            try c.print("pass its error, `{s}.error`, where a test shows it holds one: inside `if {s}.error != null {{ … }}`, or after `if {s}.error == null {{ {s} }}`", .{ x, x, x, try c.guardLeave(x, .missing_error) })
        else blk: {
            const y = try c.freshName();
            break :blk try c.print("bind it first, as in `let {s} = {s}`, then pass `{s}.error` inside `if {s}.error != null {{ … }}`", .{ y, x, y, y });
        };
        try c.report(e.start, "result-value", try c.print("`{s}` is {f}, which may hold a value, and only its error, {f}, is {f}", .{ x, diag.an(try c.tn(v.type)), diag.an(try c.tn(v.type.unionError())), diag.an(try c.tn(w)) }), fix);
        return c.err_expr;
    };
    try resultUse(c, e, v.type);
    return c.err_expr;
}

/// Reports `e`, a call its literals alone type (`literalCall`), where nothing gives it a
/// type: as for a literal, the fix writes one where the value goes, on `decl`, as `let r`,
/// where it is a local's value.
pub fn untypedCall(c: *Checker, e: *const ast.Expr, decl: ?[]const u8) !void {
    const x = try c.text(e);
    const message = try c.print("`{s}` needs a type here: its type parameter takes the type of its literals, which take theirs from where the value goes, as a bare literal does", .{x});
    // `math::max(1, 2)`: of two whole numbers written out, the one it picks.
    const inner = stripParens(e);
    if (inner.kind == .path_call) if (c.file.lookup(inner.kind.path_call.module.text)) |m| if (std.mem.eql(u8, c.file.modules.path(m), "std::math")) {
        const pc = inner.kind.path_call;
        const max = std.mem.eql(u8, pc.name.text, "max");
        if ((max or std.mem.eql(u8, pc.name.text, "min")) and pc.args.len == 2) if (literalValue(pc.args[0])) |a| if (literalValue(pc.args[1])) |b| {
            const picked = c.source(pc.args[if ((a < b) == max) 1 else 0]);
            return c.report(e.start, "untyped-literal", message, try c.print("write the value, with its type, as in `{s}: {s} = {s}`: of two literals, the {s} is known as the program compiles", .{ decl orelse "let x", exampleType(e), picked, if (max) "larger" else "smaller" }));
        };
    };
    try c.report(e.start, "untyped-literal", message, try c.print("write the type, as in `{s}: {s} = {s}`", .{ decl orelse "let x", exampleType(e), x }));
}

/// Checks an expression that may be a `T!E` (see `expr`).
pub fn exprAny(c: *Checker, e: *const ast.Expr, want: ?Type) error{OutOfMemory}!*C.Expr {
    // An expression nests as deep as it is written, as the left side of a long `a + b + c`.
    if (fresh_stack.low()) return fresh_stack.call(exprAny, .{ c, e, want });
    var values: BodyFolds = .{};
    const outer_folds = c.body_folds;
    if (c.body_scratch != null and outer_folds == null) c.body_folds = &values;
    defer if (outer_folds == null) {
        c.body_folds = null;
        values.deinit();
    };
    // An operation on constants is scanned once, from the outermost of a nest: where
    // `exprOf` checks it again, as a number an optional wraps, from that check, whose
    // value isn't wrapped yet.
    const outer = c.floats.outermost;
    const operation = floats.isOperation(c, e);
    c.floats.outermost = if (operation) outer orelse e else null;
    defer c.floats.outermost = outer;
    const errors = c.diags.items.items.len;
    const typed = try exprOf(c, e, want);
    const v = if (try intOverflow(c, e, typed)) c.err_expr else typed;
    try @import("type_args.zig").unclaimed(c, e, errors);
    if (v.type == .err) c.ownership.met_err = true;
    try c.heldReadValue(e, v.type);
    if (operation and (outer == null or outer == e) and v.type != .err and try floats.scan(c, e, v)) return c.err_expr;
    if (v.type != .err and v.location() == null) v.origin = try c.loc(e.start).save(c.arena);
    try written_types.noteTypeQualifier(c, v, e);
    if (c.table.export_facts) try @import("facts.zig").note(c, v, e);
    return v;
}

/// The type `e` takes where nothing gives it one (`floatDefault`): an `f64`, and of an
/// array literal an array of its items' type, as `[2]f64` for `[10.0, 20.0]`. Null for
/// any other value, as integer literals alone, which have no default.
pub fn literalDefault(c: *Checker, e: *const ast.Expr) !?Type {
    if (!(takesType(e) or c.literalLike(e)) or !floatDefault(e)) return null;
    const x = stripParens(e);
    if (x.kind != .array_lit) return .f64;
    for (x.kind.array_lit) |item| if (try literalDefault(c, item)) |t| return try c.table.list.array(x.kind.array_lit.len, t);
    unreachable;
}

/// The fix where `e`, a local whose type is the one its float literals took with nothing to
/// give them one (`literalDefault`), an `f64` or an array of them, is used where `to` is
/// wanted, another type a float literal takes (an `f32`, a `T` under `std::Float`), an
/// array of as many or a slice of it: the type on its declaration, as `let scale: f32 =
/// 0.5` or `var acc: T = 0.0`, an edit. Null for any other value.
pub fn defaultedFix(c: *Checker, e: *const ast.Expr, to: Type) !?Checker.Fix {
    const x = stripParens(e);
    if (x.kind != .name) return null;
    const local = c.locals.items[c.findLocal(x.kind.name) orelse return null];
    const b = local.bound orelse return null;
    const value = b.decl.value orelse return null;
    if (b.decl.type_name != null or local.type != try literalDefault(c, value)) return null;
    // The same shape with items of another float type: one, or an array of as many, or
    // a slice the array is borrowed as.
    const item = if (local.type == .f64) to else if (c.table.list.sliceItem(to)) |s| s else blk: {
        const a = c.table.list.arrayOf(to) orelse return null;
        if (a.len != c.table.list.arrayOf(local.type).?.len) return null;
        break :blk a.item;
    };
    if (item == .f64 or !(item == .f32 or numeric.setOf(c.table.types(), item).contains(.float))) return null;
    const written = if (local.type == .f64) try c.tn(item) else try c.print("[_]{s}", .{try c.tn(item)});
    const keyword = if (b.decl.mutable) "var" else "let";
    return try c.fixOf(.{
        .start = b.decl.start,
        .end = value.end,
        .text = try c.print("{s} {s}: {s} = {s}", .{ keyword, b.decl.name.text, written, c.source(value) }),
        .lead = try c.print("`{s}` is {f}, the type {s} where nothing gives {s} one: write its type where it is declared, ", .{ b.decl.name.text, diag.an(try c.tn(local.type)), if (local.type == .f64) "a float literal takes" else "its float literals take", if (local.type == .f64) "it" else "them" }),
    });
}

/// A type to write around an integer literal expression, not a type it takes by default.
fn integerFor(c: *Checker, e: *const ast.Expr, k: u32) ?Type {
    if (fromC(e) != null) return null;
    const candidates: []const Type = if (@import("helpers.zig").hasMinus(e)) &.{ .i32, .i64 } else &.{ .u32, .u64, .i32, .i64 };
    for (candidates) |t| {
        if (c.table.list.satisfies(t, k) and @import("operators.zig").integerFits(e, t)) return t;
    }
    return null;
}

fn exprOf(c: *Checker, e: *const ast.Expr, want: ?Type) error{OutOfMemory}!*C.Expr {
    // A call a place to borrow stands in, checked already (see `places.standBorrowed`).
    if (isCall(e) or e.kind == .@"try") if (c.places.checked.get(e)) |v| return v;
    // A float literal nothing gives a type is an `f64`.
    if (want == null) if (try literalDefault(c, e)) |d| return exprOf(c, e, d);
    const outer_hint = c.type_hint;
    defer c.type_hint = outer_hint;
    c.type_hint = if (want) |w| if (w.isUnion()) w.unionValue().base() else w.base() else null;
    const outer_spot = c.table.list.spot;
    defer c.table.list.spot = outer_spot;
    c.table.list.spot = .{ .diags = c.diags, .src = c.src, .at = e.start };
    // A function named where C takes a function pointer.
    if (want) |w| if (try c_callbacks.value(c, e, w)) |v| return v;
    // An `if` or a `match` gives its blocks' literals their type itself.
    const stripped = stripParens(e);
    const literal_call = c.literalCall(e);
    // An attached call checks its receiver and its borrow before reporting an untyped call.
    if (stripped.kind != .method_call and c.literalLike(e) and ast.Choice.of(stripped) == null) {
        const w = want orelse {
            if (literal_call) {
                try untypedCall(c, e, null);
                return c.err_expr;
            }
            try c.untyped(e, if (e.kind == .int or e.kind == .float)
                try c.print("write the type, as in `let x: {s} = {s}`, or inline, as in `{s}({s})`", .{ exampleType(e), try c.text(e), exampleType(e), try c.text(e) })
            else
                try c.print("write the type, as in `let x: {s} = {s}`", .{ exampleType(e), try c.text(e) }));
            return c.err_expr;
        };
        if (w == .err) return c.err_expr;
        // A number takes the type of the value of a `T!E`.
        if (w.isUnion()) {
            if (w.unionValue() != .void) return c.coerce(try expr(c, e, w.unionValue()), w);
            try c.report(e.start, "type-mismatch", try c.print("expected {f}, found a number", .{diag.an(try c.tn(w))}), try c.print("{f} holds no value: give an error, {f}, or nothing", .{ diag.an(try c.tn(w)), diag.an(try c.tn(w.unionError())) }));
            return c.err_expr;
        }
        // A number takes the type an optional holds, and is wrapped: one level only.
        if (w.isOptional() and (w.item().isNumber() or numeric.setOf(c.table.types(), w.item()).count() != 0))
            return c.coerce(try expr(c, e, w.item()), w);
        if (w.isOptional()) {
            try c.report(e.start, "type-mismatch", try c.print("expected {f}, found a number", .{diag.an(try c.tn(w))}), try c.print("a number is wrapped in one optional only; name it as {f} first, as in `let {s}: {s} = {s}`", .{ diag.an(try c.tn(w.item())), try c.freshName(), try c.tn(w.item()), try c.text(e) }));
            return c.err_expr;
        }
        // An interface number types implement, `std::Format` (every type) or one a
        // built-in type's line names (`serde::Serialize`), gives the literal no type: a
        // float literal is the `f64` it is where nothing gives one, an integer is written
        // with its type.
        if (c.table.list.iface(w)) |it| {
            const k = w.namedIndex().?;
            if (try literalDefault(c, e)) |d| if (c.table.list.satisfies(d, k)) return exprOf(c, e, d);
            if (integerFor(c, e, k)) |n| {
                const lead = if (it.every)
                    try c.print("`{s}` takes a value of any type, so it gives a number none: write the type inline, ", .{try c.tn(w)})
                else
                    try c.print("`{s}` doesn't pick a number type: write the type inline, ", .{try c.tn(w)});
                try c.reportEdit(e.start, "untyped-literal", "a number literal needs a type here", .{ .start = e.start, .end = e.end, .text = try c.print("{s}({s})", .{ try c.tn(n), c.source(e) }), .lead = lead });
                return c.err_expr;
            }
            // Do not offer an edit around an expression whose steps we cannot show fit.
            if (it.every or (c.table.list.satisfies(.i64, k) and c.table.list.satisfies(.u64, k))) {
                const n: Type = if (@import("helpers.zig").hasMinus(e)) .i64 else .u64;
                if (try c.literalSteps(e, n)) return c.err_expr;
                if (stripped.kind == .int and stripped.kind.int.c == null) {
                    try c.report(stripped.start, "literal-range", try c.doesntFit(stripped, n), "correct the value: no integer type holds it");
                } else try c.untyped(e, try c.print("`{s}` gives it no type: name a concrete type that holds the value and implements it", .{try c.tn(w)}));
                return c.err_expr;
            }
        }
        // A number where a vector is wanted: in every lane.
        if (w.isVector() and (e.kind == .int or e.kind == .float)) {
            try c.reportEdit(e.start, "type-mismatch", try c.print("expected {f}, found a number", .{diag.an(@tagName(w))}), .{ .start = e.start, .end = e.end, .text = try c.print("{s}.filled({s})", .{ @tagName(w), c.source(e) }), .lead = "a number in every lane is a vector: write " });
            return c.err_expr;
        }
        if (!w.isNumber() and numeric.setOf(c.table.types(), w).count() == 0) {
            const fix = if (w == .bool)
                "write `true` or `false`"
            else if (c.isParam(w))
                (if (@import("helpers.zig").hasFloat(e))
                    try c.print("`{s}` is a type parameter, which may be any type: constrain it by `std::Float`, as in `{s}: std::Float`, whose types each hold a float literal; or pass a value of it from a parameter", .{ try c.tn(w), try c.tn(w) })
                else
                    try c.print("`{s}` is a type parameter, which may be any type: constrain it by `std::Number`, as in `{s}: std::Number`, whose types each hold 0 to 127; or pass a value of it from a parameter", .{ try c.tn(w), try c.tn(w) }))
            else if (c.isStdType(w, "std::Duration") and e.kind == .float)
                if (try lexer.spanFix(c.arena, try c.print("{s}s", .{std.mem.trimStart(u8, c.source(e), "-")}))) |lit| try c.print("a span of time is never a bare number, so its unit shows, and counts it whole: for {s} seconds write `{s}{s}`", .{ c.source(e), if (e.kind.float.negative) "-" else "", lit }) else "a span of time is never a bare number, so its unit shows, and counts it whole: write a whole number and its unit, as `1500ms`"
            else if (c.isStdType(w, "std::Duration"))
                try c.print("a span of time is never a bare number, so its unit shows: write `{s}s` for seconds, or `{s}ms` or the unit it counts", .{ try c.text(e), try c.text(e) })
            else if (c.isStop(w))
                try c.print("pass a `std::Stop`, as in `io.until(shutdown)` or `io.until(shutdown.after(1s))`; for a time limit, write `io.within({s}ms)`", .{try c.text(e)})
            else if (w.namedIndex() != null and isHandle(c, w.namedIndex().?))
                "a handle map's values are reached by the handles its `add` gives, never by position: keep the one `add` gives, as in `let h = m->add(x)`, and pass `h`"
            else if (try c.implementFix(.err, w)) |f|
                f
            else
                try c.print("write {f}, as in `{s}`", .{ diag.an(try c.tn(w)), try literalExample(c, w) });
            try c.report(e.start, "type-mismatch", try c.print("expected {f}, found a number", .{diag.an(try c.tn(w))}), fix);
            return c.err_expr;
        }
        // Integer arithmetic on literals alone is worked out in `w`, each step checked.
        if (try c.literalSteps(e, w)) return c.err_expr;
    }
    switch (e.kind) {
        .bad => {
            try c.powerHabit(e, want);
            return c.err_expr;
        },
        .span => return c.spanLiteral(e),
        .int => |lit| {
            const w = want.?;
            const s = numeric.setOf(c.table.types(), w);
            if (s.count() > 0) return numeric.literal(c, e, w, s);
            // Rounded once, to the type itself.
            if (w == .f32) return floatLiteral(c, e, w, @as(f32, @floatFromInt(lit.magnitude)), lit.negative);
            if (w == .f64) return floatLiteral(c, e, w, @floatFromInt(lit.magnitude), lit.negative);
            const v: i128 = if (lit.negative) -@as(i128, lit.magnitude) else lit.magnitude;
            if (v < w.min() or v > w.max()) {
                const fix = if (lit.c) |k|
                    try cFit(c, e, k, w, v)
                else if (widerType(w, v, v)) |t| try c.print("use a type that holds it, such as `{s}`", .{try c.tn(t)}) else null;
                try c.report(e.start, "literal-range", try c.doesntFit(e, w), fix);
                return c.err_expr;
            }
            return c.new(w, .{ .int = v });
        },
        .float => |lit| {
            const w = want.?;
            const s = numeric.setOf(c.table.types(), w);
            if (s.count() > 0) return numeric.literal(c, e, w, s);
            if (w.isInt()) {
                try floatForInt(c, e, w);
                return c.err_expr;
            }
            // `std.fmt.parseFloat` rounds to the nearest value of the type, and gives an
            // infinity for a value past its largest. Each type is read on its own, as a
            // value rounded to `f64` and then to `f32` can differ from one rounded once.
            const x: f64 = switch (w) {
                .f32 => std.fmt.parseFloat(f32, lit.digits) catch unreachable,
                else => std.fmt.parseFloat(f64, lit.digits) catch unreachable,
            };
            return floatLiteral(c, e, w, x, lit.negative);
        },
        .bool => |b| return c.new(.bool, .{ .bool = b }),
        .string => |bytes| {
            // `"a"` where a byte is wanted: a byte is written in single quotes.
            if (want) |w| if (w.isInt() and bytes.len == 1 and bytes[0] < 0x80) {
                const byte = try c.byteLiteral(bytes[0]);
                const fix = if (w == .u8)
                    try c.print("a byte is written in single quotes: `{s}`", .{byte})
                else
                    try c.print("a byte is written in single quotes, `{s}`, a `u8`; convert it, as in `{s}({s})`", .{ byte, try c.tn(w), byte });
                try c.report(e.start, "type-mismatch", try c.print("`{s}` is a `String`, and {f} is wanted here", .{ c.source(e), diag.an(try c.tn(w)) }), fix);
                return c.err_expr;
            };
            return c.new(.string, .{ .string = bytes });
        },
        .interp => |pieces| return c.interpolation(e, pieces, null),
        .char => |b| {
            // `'a'` where a string is wanted: a string is written in double quotes.
            if (want) |w| if (w.base() == .string) {
                const quoted = c.source(e)[1 .. e.end - e.start - 1];
                try c.report(e.start, "type-mismatch", try c.print("`{s}` is a character literal, a `u8`, and {f} is wanted here", .{ c.source(e), diag.an(try c.tn(w)) }), try c.print("a string is written in double quotes: `\"{s}\"`", .{quoted}));
                return c.err_expr;
            };
            return c.new(.u8, .{ .int = b });
        },
        .index => |x| {
            // Python's `os.environ[key]` and Node's `process.env[key]`, read.
            if (try c.environIndexHabit(e)) return c.err_expr;
            try c.enterInPlace(x.object);
            const v = c.indexRead(e);
            c.leaveInPlace();
            return c.handleInPlace(e, try v);
        },
        .slice => return c.sliceRead(e),
        .name => |name| {
            if (c.findLocal(name)) |i| {
                if (c.locals.items[i].tasks.group != null) {
                    try c.report(e.start, "taskgroup-form", try c.print("`{s}` cannot refer to a `taskgroup` block: the block produces no value to pass, bind, store or return", .{name}), "start its tasks with `spawn f(x)` in the block, each result written to a place declared above it; a function that needs tasks opens a block of its own");
                    return c.err_expr;
                }
                if (c.locals.items[i].anon.callback and !c.callback_ok) {
                    try c.callbackUse(e, i);
                    return c.err_expr;
                }
                c.ownRead(i);
                c.locals.items[i].reads += 1;
                const part = c.ownership.reading orelse &.{};
                c.ownership.reading = null;
                try c.usePart(i, e.start, part, false);
                // A place being borrowed is changed, not read: the change is the error.
                if (!c.inBorrowedPlace(e)) {
                    try c.heldRead(i, e.start, part);
                    const p: Path = .{ .local = i, .fields = part, .text = name };
                    _ = try c.borrowMet(p, e.start, null);
                    // A read in a loop meets what a task spawned later in it borrows with `mut`
                    // in the pass before (see `loopBorrows`).
                    if (c.loop.flows.items.len > 0 and !c.flow.dead) try c.spawn.change_log.append(c.arena, .{ .path = p, .at = e.start, .how = null, .write = c.atDest(p) });
                }
                const l = c.locals.items[i];
                if (l.type == .err) {
                    if (want) |w| try literal_uses.use(c, i, w);
                    return c.err_expr;
                }
                const v = try c.narrow(e, try c.new(l.type, .{ .local = i }));
                if (v.type == .void) {
                    try c.report(e.start, "void-value", try c.print("`{s}` holds no value here: it is {f}, and its error is null", .{ name, diag.an(try c.tn(l.type)) }), try c.print("use it only to test its error, as in `if {s}.error != null {{ … }}`", .{name}));
                    return c.err_expr;
                }
                return v;
            }
            if (findConst(c, name)) |k| return constRead(c, e, k);
            if (findFn(c, name)) |i| return c.funcValue(e, i, null);
            // A number type read as a value, as `f64` of `f64.pi`.
            if (Type.fromName(name)) |t| {
                const fix = if (t.isFloat())
                    "for a constant of a float type, write `f64.INF`, `f64.NAN`, `f64.MAX` or `f64.EPSILON`"
                else if (t == .bool)
                    "write `true` or `false`"
                else
                    try c.print("for its smallest or largest value, write `{s}.MIN` or `{s}.MAX`", .{ name, name });
                try c.report(e.start, "not-a-value", try c.print("`{s}` is a type, not a value", .{name}), fix);
                return c.err_expr;
            }
            // `String`, the compiler's, which no struct declares.
            if (std.mem.eql(u8, name, "String") and !c.namesType(name)) {
                try c.report(e.start, "not-a-value", "`String` is a type, not a value", string_made);
                return c.err_expr;
            }
            if (try c.typeNamed(e)) |ty| {
                if (ty == .err) return c.err_expr;
                const fix = if (ast.isConstantName(name))
                    // `ID{ v: 1 }`: the type's name breaks the rule, so `{` after it started no literal.
                    try c.print("rename the type `{s}`: a name in capitals is a constant's, after which `{{` starts no literal and `<` no type arguments", .{try ast.toTypeName(c.arena, name)})
                else if (c.isParam(ty))
                    try c.print("`{s}` is a type parameter: a value of it comes from a parameter, as `x` in `x: {s}`", .{ name, name })
                else if (ty.namedIndex() == null)
                    try c.print("give a value of `{s}`, not its type", .{try c.tn(ty)})
                else if (c.table.typeAt(ty.namedIndex().?).isEnum())
                    try c.print("a value of an enum is one of its variants, as in `{s}`", .{try literalExample(c, ty)})
                else if (c.table.list.arrayOf(ty) != null or hidden(c, ty.namedIndex().?))
                    // An array, or a type of `std`, is made by a call: `testing::World.new(seed)`.
                    try c.print("make a value with a call, as in `{s}`", .{try literalExample(c, ty)})
                else
                    try c.print("make a value with a literal, as in `{s}`", .{try literalExample(c, ty)});
                if (ty != .err) try c.report(e.start, "not-a-value", try c.print("`{s}` is a type, not a value", .{name}), fix);
                return c.err_expr;
            }
            for ([_][]const u8{ "None", "nil", "nullptr", "undefined" }) |word| {
                if (!std.mem.eql(u8, name, word)) continue;
                // An unrelated enum (as http::SameSite.None) doesn't displace
                // the null habit. The expected enum's own variant still does.
                if (want) |w| if (w.namedIndex()) |s| {
                    if (c.table.typeAt(s).variant(name) != null) break;
                };
                try nullWord(c, e, name, want);
                // Read as `null`, so the rest is still checked.
                if (want) |w| if (w.isOptional()) return c.new(w, .null);
                return c.err_expr;
            }
            // A failed declaration already explains the use. Don't search
            // unrelated enums for a spelling suggestion in that case.
            if (ast.isTypeShaped(name) and !c.file.erred(name)) if (try c.variantFix(name, want) != null) {
                try c.bareVariant(e, name, want);
                return c.err_expr;
            };
            if (try streamName(c, e, name)) return c.err_expr;
            // Go's `fallthrough` at the end of a `case`.
            if (std.mem.eql(u8, name, "fallthrough")) {
                try c.report(e.start, "fallthrough", "there is no `fallthrough`: an arm of a `match` ends at its end, and never runs into the next", "remove it, and give the values that share a body one arm, their patterns joined by `,`, as in `1, 2 => …`");
                return c.err_expr;
            }
            try c.unknownName(e.start, name, "let");
            return c.err_expr;
        },
        .paren => |inner| return exprAny(c, inner, want),
        .unary => |u| switch (u.op) {
            .deref, .deref_after => return c.dereference(e),
            .neg => {
                const operand = try expr(c, u.operand, want);
                if (operand.type == .err) return c.err_expr;
                if (operand.type.isOptional()) {
                    try optionalUse(c, u.operand, operand.type, "it can't be negated", .{ "write `-", "`" }, false);
                    return c.err_expr;
                }
                if (operand.type.isLanes()) return c.lanesUnary(e, .neg, u.op_start, operand, u.operand);
                if (c.in_constant and c.isStdType(operand.type, "std::Duration")) {
                    const nanos = try c.new(.i64, .{ .neg = .{ .operand = try c.nanosOf(operand), .loc = c.loc(u.op_start) } });
                    return written_types.operatorAlias(c, try c.spanOf(nanos, c.loc(u.op_start)), &.{operand});
                }
                if (c.table.operators.any()) {
                    if (try declared.expression(c, .neg, u.op_start, &.{u.operand}, &.{operand}, null)) |v| return v;
                }
                if (c.isParam(operand.type)) {
                    if (!try numeric.grantOk(c, .negate, "`-`", u.op_start, try c.text(u.operand), operand.type)) return c.err_expr;
                    return written_types.newOperator(c, operand.type, .{ .neg = .{ .operand = operand, .loc = c.loc(u.op_start) } });
                }
                if (c.isPoint(operand.type)) {
                    try c.report(u.op_start, "operand-type", try c.print("`-` doesn't negate a point in time, {f}", .{diag.an(try c.tn(operand.type))}), try c.print("negate the span since another point, as in `-({s} - origin)`; {s}", .{ c.source(u.operand), time_operators }));
                    return c.err_expr;
                }
                if (!operand.type.isNumber()) {
                    const is_enum = if (operand.type.namedIndex()) |s| c.table.typeAt(s).isEnum() else false;
                    const declaration = try declared.declarationFix(c, .neg, operand.type, .void);
                    const fix = declaration orelse if (is_enum)
                        try enumNumberFix(c, u.operand)
                    else if (operand.type == .bool)
                        try c.print("to negate a `bool`, write `!{s}`", .{try c.text(u.operand)})
                    else
                        "negate a number instead";
                    const message = if (declaration != null)
                        try c.print("unary `-` is not declared for `{s}`", .{try c.tn(operand.type)})
                    else
                        try c.print("`-` needs a number, not {f}", .{diag.an(try c.tn(operand.type))});
                    try c.report(u.operand.start, "operand-type", message, fix);
                    return c.err_expr;
                }
                if (!operand.type.isSigned() and !operand.type.isFloat()) {
                    const t = try c.tn(operand.type);
                    try c.report(u.op_start, "unsigned-negation", try c.print("`-` on {f} would be wrong for every value but zero, because {f} can't be negative", .{ diag.an(t), diag.an(t) }), try c.print("convert it to a signed type first, as in `-{s}({s})`", .{ try c.tn(signedFor(operand.type)), try c.text(u.operand) }));
                    return c.err_expr;
                }
                return written_types.newOperator(c, operand.type, .{ .neg = .{ .operand = operand, .loc = c.loc(u.op_start) } });
            },
            .not => {
                const saved = c.flow.test_root;
                c.flow.test_root = .{ .expr = e };
                defer c.flow.test_root = saved;
                return (try c.notOf(u.operand)).value;
            },
            .bit_not => {
                const operand = try expr(c, u.operand, want);
                if (operand.type == .err) return c.err_expr;
                if (operand.type.isOptional()) {
                    try optionalUse(c, u.operand, operand.type, "its bits can't be flipped", .{ "write `~", "`" }, false);
                    return c.err_expr;
                }
                if (operand.type.isInt()) return written_types.newOperator(c, operand.type, .{ .bit_not = operand });
                if (c.isParam(operand.type)) {
                    if (!try numeric.grantOk(c, .bits, "`~`", u.op_start, try c.text(u.operand), operand.type)) return c.err_expr;
                    return written_types.newOperator(c, operand.type, .{ .bit_not = operand });
                }
                if (operand.type.isLanes()) return c.lanesUnary(e, .bit_not, u.op_start, operand, u.operand);
                const x = try c.text(u.operand);
                if (operand.type.isFloat()) {
                    try floatBits(c, u.op_start, .bit_not, x, operand.type);
                } else if (operand.type == .bool) {
                    try c.report(u.op_start, "operand-type", try c.print("`~` flips the bits of an integer, and `{s}` is a `bool`", .{x}), try c.print("to negate a `bool`, write `!{s}`", .{x}));
                } else {
                    const fix = if (operand.type == .string)
                        try c.print("to flip the bits of a byte, write `~{s}[i]`, a `u8`", .{x})
                    else
                        "flip the bits of an integer computed from it";
                    try c.report(u.op_start, "operand-type", try c.print("`~` flips the bits of an integer, and `{s}` is {f}", .{ x, diag.an(try c.tn(operand.type)) }), fix);
                }
                return c.err_expr;
            },
        },
        .binary => |b| return c.binary(e, b.op, b.op_start, b.lhs, b.rhs, want),
        .call => |call| {
            // A variant called without its enum, as Rust's `Rect(1, 2)` after `use Shape::*`
            // where its enum is expected, or Swift's `.Rect(1, 2)`, which the `.` makes no
            // type's or function's call, of the one enum with the variant too.
            const dotted = c.src.text[e.start] == '.';
            if (ast.isTypeShaped(call.callee.text) and (dotted or !c.namesType(call.callee.text)) and findFn(c, call.callee.text) == null and c.findLocal(call.callee.text) == null) {
                const hint = if (want) |w| if (w.isOptional()) w.item() else w else null;
                const of = if (dotted) @import("match.zig").variantEnum(c, call.callee.text, hint) else if (hint) |h| if (h.namedIndex()) |s| if (c.table.typeAt(s).variant(call.callee.text) != null) s else null else null else null;
                if (of) |s| {
                    const r = c.table.typeAt(s).variantRecord(c.table.typeAt(s).variant(call.callee.text).?);
                    try variantCalled(c, e, call.callee.start, c.src.text[e.start .. call.callee.start + call.callee.text.len], try c.named(r), r, call.args);
                    return c.err_expr;
                }
                // Two enums or none have the variant.
                if (dotted) {
                    for (call.args) |a| try argAlone(c, a);
                    try c.bareVariant(e, call.callee.text, hint);
                    return c.err_expr;
                }
            }
            if (Type.fromName(call.callee.text) != null) return c.conversion(e, call.callee, call.args);
            if (isArrayType(call.callee.text)) return c.arrayConversion(call.callee, call.args);
            if (numeric.paramNamed(c, call.callee.text)) |t| return numeric.conversion(c, t, call.callee, call.args);
            if (c.namesType(call.callee.text)) return callType(c, e, call.callee, call.args);
            if (std.mem.eql(u8, call.callee.text, "Some") and findFn(c, "Some") == null and call.args.len == 1) {
                const arg = call.args[0];
                try c.report(call.callee.start, "some", "there is no `Some`: a value is wrapped where an optional is expected", try c.print("write `{s}`", .{c.source(arg)}));
                // Read as the value alone, so the rest is still checked.
                const item = if (want) |w| if (w.isOptional()) w.item() else w else null;
                return c.coerce(try expr(c, arg, item), want);
            }
            // A `T!E` holds its value or its error as it is.
            const ok = std.mem.eql(u8, call.callee.text, "Ok");
            if ((ok or std.mem.eql(u8, call.callee.text, "Err")) and findFn(c, call.callee.text) == null and call.args.len == 1) {
                const arg = call.args[0];
                const what = if (ok) "a value" else "an error";
                // Where another type is expected, as a `?u8`, a value is given as it is too.
                const expected = if (want) |w| if (ok and w != .err and !w.isUnion()) try c.print("{f}", .{diag.an(try c.tn(w))}) else "a `T!E`" else "a `T!E`";
                try c.report(call.callee.start, "result-wrap", try c.print("there is no `{s}`: {s} is given as it is where {s} is expected", .{ call.callee.text, what, expected }), try c.print("write `{s}`", .{c.source(arg)}));
                const inner = if (want) |w| if (w.isUnion()) (if (ok) w.unionValue() else w.unionError()) else w else null;
                return c.coerce(try expr(c, arg, inner), want);
            }
            // Taken as the call's check starts, and left to no other call.
            c.call.want = want;
            defer c.call.want = null;
            return callValue(c, e, try c.checkCall(e));
        },
        .method_call => |call| {
            if (isCopyWord(call.name.text)) return c.copyCall(e);
            c.call.want = want;
            defer c.call.want = null;
            return switch (try c.methodCall(e) orelse return c.err_expr) {
                .call => |checked| callValue(c, e, checked),
                .value => |v| if (v.type == .void) {
                    const message = if (v.kind == .format)
                        "`format` writes into the string it is given and returns nothing, so its call has no value"
                    else
                        "`String.append` returns nothing, so its call has no value";
                    try c.report(e.start, "no-value", message, "call it on a line of its own");
                    return c.err_expr;
                } else v,
            };
        },
        // The value a field is read from is read in place (see `pointers.inPlace`).
        .field => |f| {
            if (try spreadLength(c, e)) return c.err_expr;
            try c.enterInPlace(f.object);
            const v = c.fieldRead(e);
            c.leaveInPlace();
            return c.handleInPlace(e, try v);
        },
        .struct_lit => return c.structLit(e),
        .array_lit => return c.arrayLit(e, want),
        .path_call => |call| {
            if (std.mem.eql(u8, call.module.text, "c")) return c.cValue(e, want);
            if (!call.value) {
                const callee = try c.print("{s}::{s}", .{ call.module.text, call.name.text });
                if (c.table.findType(c.file, callee)) |i| if (c.table.typeAt(i).alias != null) {
                    return callType(c, e, .{ .text = callee, .start = call.module.start }, call.args);
                };
            }
            if (call.value and try @import("habits.zig").utf8.constant(c, e, call.module.text, call.name.text)) return c.err_expr;
            if (try parse_radix.hexDecode(c, e, want, false)) return c.err_expr;
            // Rust's `str::parse::<u32>(s)`, of a module that isn't one.
            if (call.type_args != null and c.file.lookup(call.module.text) == null and c.file.modules.find(call.module.text) == null) {
                if (try @import("type_args.zig").parseHabit(c, e, null, false)) return c.err_expr;
            }
            c.call.want = want;
            defer c.call.want = null;
            const m = try c.pathModule(e) orelse return c.err_expr;
            if (call.value) {
                if (m == Modules.ptr) {
                    try c.report(call.name.start, "function-value", try c.print("`ptr::{s}` is no function value: `ptr::` marks each line that follows a raw pointer, so its functions are only called", .{call.name.text}), try c.print("call it where the value is needed, as `ptr::{s}(…)`; where a function value is taken, write an anonymous function that calls it", .{call.name.text}));
                    return c.err_expr;
                }
                if (c.moduleConst(m, call.name.text)) |k| {
                    if (!try seesConst(c, k, .{ .text = c.source(e), .start = call.name.start })) return c.err_expr;
                    return constRead(c, e, k);
                }
                const i = c.moduleFn(m, call.name.text) orelse {
                    if (!try unknownModuleConst(c, call, m)) try c.moduleUnknown(e, m);
                    return c.err_expr;
                };
                return c.funcValue(e, i, null);
            }
            if (m == Modules.ptr) return c.ptrCall(e, want);
            // `path::ancestors(p)` after `in` is a loop form, not a function's call.
            c.call.want = want;
            return callValue(c, e, try c.moduleCall(e, m));
        },
        .typed_value => return @import("type_args.zig").value(c, e, want),
        .@"if", .match => return c.rejectChoiceValue(e),
        // A `mut` argument of a function's call is checked with its parameter (see
        // `checkArgs`). Anywhere else, as in a conversion, nothing can change it.
        // `own x` where a value is taken is checked there (`Checker.moveValue`); here
        // nothing takes it, and the word marks nothing; before a call's value, as in
        // `try own f()`, it marks a new value.
        .give => |inner| {
            const checked = try c.checkOwnCall(e, inner, want, true);
            if (checked.reported or checked.value.type == .err) {
                try c.judge(e);
                return checked.value;
            }
            if (checked.value.kind == .call) try c.ownNothing(e, .new) else try c.ownUntaken(e);
            return checked.value;
        },
        .borrow_mut => |place| {
            const v = try expr(c, place, want);
            if (v.type == .err) return c.err_expr;
            try c.report(e.start, "extra-mut", "`mut` marks an argument a function's `mut` parameter borrows, and this is not one: nothing here can change it", try c.print("write `{s}` without `mut`", .{c.source(place)}));
            return c.err_expr;
        },
        .null => return nullValue(c, e, want),
        .@"try" => |operand| {
            if (operand.kind == .spawn) {
                if (c.spawn.at != null and c.spawn.at.?.e == e) return c.spawnCall(operand, e);
                return c.misplacedSpawn(e);
            }
            if (try parse_radix.hexDecode(c, stripParens(operand), want, true)) return c.err_expr;
            const tried = c.call.tried;
            defer c.call.tried = tried;
            c.call.tried = if (want) |w| .{ .call = stripParens(operand), .want = w } else null;
            return c.tryValue(e, operand);
        },
        // Rust's `x?`, reported by the type of `x` (`statements.questionValue`).
        .question => |q| return c.tryValue(e, q.operand),
        .spawn => {
            if (c.spawn.at != null and c.spawn.at.?.e == e) return c.spawnCall(e, null);
            return c.misplacedSpawn(e);
        },
        .dot_variant => |n| {
            try c.bareVariant(e, n.text, want);
            return c.err_expr;
        },
        .spread => |operand| {
            try c.argAlone(operand);
            const x = c.source(operand);
            try c.report(e.start, "pack", try c.print("there are no packs and no spread, as `...{s}`: a callback gets no arguments passed beside it, and a function takes many values of one type as one slice, `[]T`", .{x}), try c.print("where the function takes a slice, pass `{s}` as it is; for a callback's arguments, {s}", .{ x, ast.pack_fix }));
            return c.err_expr;
        },
        .repeat => |r| {
            try repeatArray(c, e, r.item, r.count, want);
            return c.err_expr;
        },
        // Zig's `.{a, b}`, outside a print's habit, which takes its items as the values.
        .tuple => |items| {
            for (items) |x| try c.argAlone(x);
            try c.report(e.start, "tuple", "there is no `.{…}`: the language has no tuples or anonymous literals", "write an array literal, `[a, b]`, or a struct literal, which names its type, as in `Point{ x: 1, y: 2 }`; a value printed goes in the text, as in `\"n=${n}\\n\"`");
            return c.err_expr;
        },
        .positional => {
            try positionalBraces(c, e, want);
            return c.err_expr;
        },
        // Python's `x = 1` where no call places it by its name: in a call of a function
        // that `calls.keywordArgs` doesn't see, as a conversion's.
        .named_arg => |a| {
            try argAlone(c, a.value);
            // `expect(a = b)` with `a` a local is C's assignment, or a comparison mistyped.
            if (c.findLocal(a.name.text) != null) {
                const after: u32 = a.name.start + @as(u32, @intCast(a.name.text.len));
                const eq = after + @as(u32, @intCast(std.mem.indexOfScalar(u8, c.src.text[after..a.value.start], '=').?));
                try c.report(eq, "assignment-value", "an assignment is a statement, never a value", try c.print("write `{s}` on a line of its own; to compare, write `==`", .{c.source(e)}));
                return c.err_expr;
            }
            try c.report(e.start, "named-argument", try c.print("there are no keyword arguments, as `{s} = …`: a call passes each argument in the place of its parameter", .{a.name.text}), try c.print("write `{s}` alone, in the place of the parameter `{s}`", .{ c.source(a.value), a.name.text }));
            return c.err_expr;
        },
        // A call's argument is checked with its parameter (see `anonArg`).
        .anon => {
            try c.anonPlace(e);
            return c.err_expr;
        },
    }
}

/// Reports `e`, JavaScript's `[...x].length`, when it is one: of a `String`, its count of
/// code points, `utf8::count(x)`; of any other, its length. True when it did.
fn spreadLength(c: *Checker, e: *const ast.Expr) !bool {
    const f = e.kind.field;
    const object = stripParens(f.object);
    if (!std.mem.eql(u8, f.name.text, "length") or object.kind != .array_lit or object.kind.array_lit.len != 1) return false;
    const item = object.kind.array_lit[0];
    if (item.kind != .spread) return false;
    const x = item.kind.spread;
    const t = try c.argAloneType(x);
    if (t == .err) return true;
    const text = try c.defaultSide(x);
    if (t == .string) {
        var edit: Checker.Edit = .of(e, try c.print("utf8::count({s})", .{c.source(x)}));
        edit.import = "std::utf8";
        try c.reportEdit(e.start, "utf8-habit", try c.print("there is no `[...{s}].length`: a `String` holds UTF-8, and `utf8::count` counts its code points", .{c.source(x)}), edit);
    } else try c.reportEdit(e.start, "pack", try c.print("there is no spread, as `[...{s}]`: a slice, an array or a list is used as it is", .{c.source(x)}), .of(e, try c.print("{s}.len()", .{text})));
    return true;
}

/// Reports `e`, Rust's `[item; count]`, with the `filled` of the type `want` gives, else of
/// the item's own type: an array's, `[count]T.filled(item)`, or a list's,
/// `List<T>.filled(count, item)` (design/memory.md, Arrays and slices).
fn repeatArray(c: *Checker, e: *const ast.Expr, item: *const ast.Expr, count: *const ast.Expr, want: ?Type) !void {
    if (want == .err) return;
    const x = try c.text(item);
    const n = try c.text(count);
    const message = try c.print("there is no `[{s}; {s}]`: an array of one value repeated is made by its type's `filled`", .{ x, n });
    if (try repeatFill(c, item, count, want)) |f| return c.reportEdit(e.start, "array-repeat", message, .{ .start = e.start, .end = e.end, .text = f });
    try c.report(e.start, "array-repeat", message, try c.print("write `[{s}]T.filled({s})`, `T` the type of an item, as in `[{s}]u32.filled({s})`", .{ n, x, n, x }));
}

/// The `filled` that makes `[item; count]` as a value of `want`, or of an optional or a
/// result of it, else of the item's own type; null when neither gives the type. An item
/// that is itself a `[x; m]`, Rust's `[[0; 4]; 4]`, is written by its own `filled`.
fn repeatFill(c: *Checker, item: *const ast.Expr, count: *const ast.Expr, want: ?Type) !?[]const u8 {
    const n = try c.text(count);
    const list = c.table.list;
    const w: Type = if (want) |t| (if (t.base().isUnion()) t.base().unionValue().base() else t.base()) else {
        if (needsContext(item) or item.kind == .repeat) return null;
        const v = try c.exprAny(item, null);
        return if (v.type == .err) null else try c.print("[{s}]{s}.filled({s})", .{ n, try c.tn(v.type), try c.text(item) });
    };
    const item_type = if (list.sliceItem(w)) |t| t else if (list.listOf(w)) |l| l.item else if (list.arrayOf(w)) |a| a.item else return null;
    const x = switch (item.kind) {
        .repeat => |r| try repeatFill(c, r.item, r.count, item_type),
        else => null,
    } orelse try c.text(item);
    if (list.listOf(w) != null and list.sliceItem(w) == null) return try c.print("{s}.filled({s}, {s})", .{ try c.tn(w), n, x });
    return try c.print("[{s}]{s}.filled({s})", .{ n, try c.tn(item_type), x });
}

/// The fix of `e`, the number `k` of `c.h`, whose value `v` doesn't fit in `t`: the same
/// bits through `t.wrap`, where `v` is a bit pattern of `t`'s width (never `u8.wrap` of
/// `c::BUFSIZ`), and the type C gives it.
fn cFit(c: *Checker, e: *const ast.Expr, k: *const ast.FromC, t: Type, v: i128) !?[]const u8 {
    const holds = if (k.type) |h| try c.print("a type that holds it, `{s}`", .{h}) else null;
    const wrap = try sameBits(c, e, t, v) orelse return if (holds) |h| try c.print("use {s}", .{h}) else null;
    return if (holds) |h| try c.print("{s}; or {s}", .{ wrap, h }) else wrap;
}

/// The fix that keeps the bits of `e`, a number of `c.h` whose value `v` doesn't fit in `t`:
/// `t.wrap(e)`, where `v` is a bit pattern of `t`'s width; else null.
pub fn sameBits(c: *Checker, e: *const ast.Expr, t: Type, v: i128) !?[]const u8 {
    const span = @as(i128, 1) << @intCast(t.bits());
    if (v < -@divExact(span, 2) or v >= span) return null;
    var low = @mod(v, span);
    if (low > t.max()) low -= span;
    return try c.print("for the same {d} bits, `{s}.wrap({s})`, which is {d}", .{ t.bits(), try c.tn(t), try c.text(e), low });
}

/// The number literal `e` as a value of the float type `t`: `v`, its magnitude already
/// rounded to `t`, negated when the literal has a `-`. A value that rounds to an infinity
/// doesn't fit.
fn floatLiteral(c: *Checker, e: *const ast.Expr, t: Type, v: f64, negative: bool) !*C.Expr {
    if (std.math.isInf(v)) {
        const holds = if (t == .f32) "about -3.4e38 to 3.4e38" else "about -1.8e308 to 1.8e308";
        // Past an `f64` too, as `1e400`: an infinity, which is written by its name.
        const from_c = switch (e.kind) {
            .float => |lit| lit.c != null,
            .int => |lit| lit.c != null,
            else => true,
        };
        const past = e.kind == .float and std.math.isInf(std.fmt.parseFloat(f64, e.kind.float.digits) catch 0);
        if (past and !from_c) {
            const name = if (t == .f32) "f32(f64.INF)" else "f64.INF";
            try c.reportEdit(e.start, "literal-range", try c.print("`{s}` doesn't fit in `{s}`, which holds {s}: it rounds to an infinity, and a value that isn't finite is written by its name", .{ try c.text(e), try c.tn(t), holds }), .of(e, if (negative) try c.print("-{s}", .{name}) else name));
            return c.err_expr;
        }
        const fix = if (t == .f32) "use a type that holds it, such as `f64`" else "the largest type is `f64`";
        try c.report(e.start, "literal-range", try c.print("`{s}` doesn't fit in `{s}`, which holds {s}", .{ try c.text(e), try c.tn(t), holds }), fix);
        return c.err_expr;
    }
    return c.new(t, .{ .float = if (negative) -v else v });
}

/// Reports the float literal `e` where the integer type `t` is wanted. The fix gives the
/// integer the literal would convert to, when that fits `t`.
fn floatForInt(c: *Checker, e: *const ast.Expr, t: Type) !void {
    const lit = e.kind.float;
    // A number of `c.h` is C's: what converts it is the fix.
    if (lit.c) |k| return c.reportEdit(e.start, "type-mismatch", try c.print("`c::{s}` is a float, {s}{s} (C: `{s}`), but {f} is wanted here", .{ k.name, if (lit.negative) "-" else "", try c.print("{d}", .{std.fmt.parseFloat(f64, lit.digits) catch unreachable}), k.c_type, diag.an(try c.tn(t)) }), .{ .start = e.start, .end = e.end, .text = try c.print("{s}({s}({s}))", .{ try c.tn(t), k.type orelse "f64", try c.text(e) }), .note = ", which drops the fraction and checks that it fits" });
    const x = std.fmt.parseFloat(f64, lit.digits) catch unreachable;
    const whole = @trunc(if (lit.negative) -x else x);
    const example = if (whole >= @as(f64, @floatFromInt(t.min())) and whole <= @as(f64, @floatFromInt(t.max())))
        try c.print("write an integer, as in `{d}`", .{@as(i128, @intFromFloat(whole))})
    else
        "write an integer";
    try c.report(e.start, "type-mismatch", try c.print("`{s}` is a float, but {f} is wanted here", .{ try c.text(e), diag.an(try c.tn(t)) }), try c.print("{s}; a float value is converted with `{s}(x)`, which drops the fraction", .{ example, try c.tn(t) }));
}

/// Reports `op`, a bitwise or a wrapping operator, at `at` on `x`, a float of type `t`.
/// `op` is `bit_not` for `~`.
pub fn floatBits(c: *Checker, at: u32, op: union(enum) { bin: ast.BinOp, bit_not }, x: []const u8, t: Type) !void {
    const symbol = switch (op) {
        .bin => |b| b.symbol(),
        .bit_not => "~",
    };
    if (op == .bin and !op.bin.isBitwise()) {
        const plain = switch (op.bin) {
            .add_wrap => "+",
            .sub_wrap => "-",
            else => "*",
        };
        try c.report(at, "operand-type", try c.print("`{s}` wraps integers, and `{s}` is {f}: float arithmetic has no overflow check to wrap around", .{ symbol, x, diag.an(try c.tn(t)) }), try c.print("write `{s}`, which gives an infinity where a float overflows", .{plain}));
        return;
    }
    const whole = try wholeOf(c, x);
    const bits = try c.print("{s}.to_bits({s})", .{ @tagName(t), x });
    const example = if (op == .bit_not) try c.print("~{s}", .{whole}) else try c.print("{s} {s} …", .{ whole, symbol });
    const on_bits = if (op == .bit_not) try c.print("~{s}", .{bits}) else try c.print("{s} {s} …", .{ bits, symbol });
    // `^` is a power in other languages' maths, as in Lua and in Python's `**`'s place.
    const power = if (op == .bin and op.bin == .bit_xor) "; for a power, `math::pow(base, exponent)`" else "";
    try c.report(at, "operand-type", try c.print("`{s}` is for integers only, and `{s}` is {f}", .{ symbol, x, diag.an(try c.tn(t)) }), try c.print("for its bits, write `{s}`, and `{s}.from_bits(n)` makes the float back; for whole numbers, compute in an integer type, as in `{s}`{s}", .{ on_bits, @tagName(t), example, power }));
}

/// `x`, a float as written, as an `i64` for a fix: `i64(x)`, and for a literal its whole
/// part, as `i64(5)` for `5.0`, since a conversion of a float literal doesn't compile and
/// a bare `5` would take the float type its context gives.
fn wholeOf(c: *Checker, x: []const u8) ![]const u8 {
    const v = std.fmt.parseFloat(f64, x) catch return c.print("i64({s})", .{x});
    if (!std.math.isFinite(v) or @abs(v) >= 9.2e18) return c.print("i64({s})", .{x});
    return c.print("i64({d})", .{@as(i64, @intFromFloat(@trunc(v)))});
}

/// `null`, of the optional type `want`.
fn nullValue(c: *Checker, e: *const ast.Expr, want: ?Type) !*C.Expr {
    const w = want orelse {
        try c.report(e.start, "untyped-null", "`null` needs an optional type from its context", "give it one, as in `let x: ?u32 = null`");
        return c.err_expr;
    };
    if (w == .err) return c.err_expr;
    if (w.isOptional()) return c.new(w, .null);
    // The value of a `?T!E`.
    if (w.isUnion() and w.unionValue().isOptional()) return c.new(w, .{ .ok = try c.new(w.unionValue(), .null) });
    const t = try c.tn(w);
    // `std::Format` takes an optional of any type, so it gives `null` none.
    if (c.table.list.iface(w)) |it| if (it.every) {
        try c.report(e.start, "untyped-null", "`null` needs an optional type from its context", try c.print("`{s}` takes a value of any type, so it gives `null` none: name it first, as in `let x: ?u32 = null`, and pass `x`", .{t}));
        return c.err_expr;
    };
    try c.report(e.start, "type-mismatch", try c.print("expected {f}, found `null`: only an optional can be null", .{diag.an(t)}), try c.print("give {f}; to allow null, make the type `?{s}` where it is declared", .{ diag.an(t), t }));
    return c.err_expr;
}

/// The value of a call checked as `checked`, null after an error.
pub fn callValue(c: *Checker, e: *const ast.Expr, checked_: ?C.Call) !*C.Expr {
    const checked = checked_ orelse return c.err_expr;
    const ret = try c.callRet(checked) orelse {
        const name = try c.calleeName(e, checked);
        // `try stderr::print(…)`: a print that can't fail, under a `try` as `stdout::print` is.
        if (checked.through == null and c.table.sigAt(checked.func).src.in_std and std.mem.eql(u8, name, "stderr::print")) {
            const message = "`stderr::print` returns nothing, so its call has no value: it can't fail, as a program has nowhere to report that standard error is gone";
            const at = c.statement.try_at;
            if (at != null and at.?.place == .line and at.?.e.kind == .@"try" and stripParens(at.?.e.kind.@"try") == e) {
                try c.reportEdit(e.start, "no-value", message, .{ .start = at.?.e.start, .end = at.?.e.end, .text = c.source(e), .note = ", with no `try`" });
            } else try c.report(e.start, "no-value", message, "call it on a line of its own, with no `try`");
            return c.err_expr;
        }
        if (try c.inPlaceValue(e, checked)) return c.err_expr;
        try c.report(e.start, "no-value", try c.print("`{s}` returns nothing, so its call has no value", .{name}), "call it on a line of its own");
        return c.err_expr;
    };
    if (ret == .err) return c.err_expr;
    return c.new(ret, .{ .call = checked });
}

/// Reports `Point(1, 2)`: a struct is made by a literal, not called. And `Op(1)`: there
/// is no conversion to an enum.
fn callType(c: *Checker, e: *const ast.Expr, name: ast.Name, args: []*ast.Expr) !*C.Expr {
    const ty = try c.resolveType(name);
    if (ty.isNumber() or ty.isLanes() or ty == .bool) return @import("operators.zig").conversionTo(c, e, name, args, ty);
    if (c.table.list.arrayOf(ty) != null and args.len == 1 and args[0].kind == .array_lit) return c.arrayLit(args[0], ty);
    return structCall(c, e, ty, name, args);
}

pub fn structCall(c: *Checker, e: *const ast.Expr, ty: Type, callee: ast.Name, args: []const *ast.Expr) !*C.Expr {
    if (ty == .err) {
        for (args) |a| try argAlone(c, a);
        return c.err_expr;
    }
    const s = ty.namedIndex() orelse {
        for (args) |a| try argAlone(c, a);
        try c.report(callee.start, "type-call", try c.print("`{s}` names `{s}`, which is not called", .{ callee.text, try c.tn(ty) }), "give a value of the type rather than calling it");
        return c.err_expr;
    };
    const info = c.table.typeAt(s).*;
    if (info.isEnum()) {
        for (args) |a| try argAlone(c, a);
        // Only the enum's own module attaches a function to it, and `std`'s or a dependency's
        // isn't the program's to change.
        const maker = if (sameModule(c.src, info.src))
            try c.print(", or a function that makes one, as in `fn {s}.from_code(n: u8) {s}`", .{ try c.named(info), try c.named(info) })
        else if (!editableSource(info.src)) "" else try c.print(", or a function of `{s}` that makes one, declared there as `fn {s}.from_code(n: u8) {s}`", .{ info.src.module, lastName(info.name), lastName(info.name) });
        try c.report(callee.start, "enum-call", try c.print("`{s}` is an enum, which is not called: a value of it is one of its variants, and there is no conversion to an enum", .{try c.named(info)}), try c.print("write a variant, as in `{s}`{s}", .{ try literalExample(c, ty), maker }));
        return c.err_expr;
    }
    // A struct whose fields this body can't see, as `List<u32>`, has no literal here: the call
    // becomes one of its `new` where that takes the arguments as written, else the fix is the
    // one a literal of it gets.
    if (c.hidden(s)) {
        const message = if (info.src.in_std)
            try c.print("`{s}` is a type of `std`, which is not called: it is made by a function of its own", .{try c.named(info)})
        else
            try c.print("`{s}` is a struct, which is not called, and a field of it has no `pub`, so a literal of it compiles only in its own module, `{s}`", .{ try c.named(info), moduleName(info.src) });
        // Its `new` takes the arguments as written, where none is named, as `x = 1`.
        const named = for (args) |a| {
            if (a.kind == .named_arg) break true;
        } else false;
        if (c.table.findAttached(s, "new")) |i| if (!named and c.reaches(i) and !c.table.sigAt(i).on_value and c.table.sigAt(i).params.len == args.len) {
            const written = if (args.len == 0) "" else c.src.text[args[0].start..args[args.len - 1].end];
            try c.reportFix(callee.start, "struct-call", message, try c.callFix(.of(e, try c.print("{s}.new({s})", .{ callee.text, written })), c.table.sigAt(i).ret orelse .void));
            return c.err_expr;
        };
        try c.report(callee.start, "struct-call", message, try c.madeByFix(s));
        return c.err_expr;
    }
    try c.reportFix(callee.start, "struct-call", try c.print("`{s}` is a struct, which is made with a literal, not called", .{try c.named(info)}), try positionalLiteral(c, e, callee.text, info.record(), args));
    return c.err_expr;
}

/// An expression that makes a `bool` of `e`, of type `t`, for a fix: `n != 0` for a
/// number, `x != null` for an optional, `p != …` for anything else.
pub fn boolOf(c: *Checker, e: *const ast.Expr, t: Type) ![]const u8 {
    if (try emptyTest(c, e, t, false)) |x| return x;
    return c.print("{s} != {s}", .{ try c.text(e), if (t.isNumber()) "0" else if (t.isOptional()) "null" else "…" });
}

/// The test whether `e`, a `String` or a list or slice of type `t`, is `empty`, or with
/// `empty` false, isn't, as `s.len() == 0`: what Python's `not s` and `if s:`, and
/// JavaScript's `!s`, test of text and lists. Null for another type.
pub fn emptyTest(c: *Checker, e: *const ast.Expr, t: Type, empty: bool) !?[]const u8 {
    if (t != .string and c.table.list.listOf(t) == null) return null;
    return try c.print("{s}.len() {s} 0", .{ try c.receiverText(e), if (empty) "==" else "!=" });
}

/// The fix for an optional `e` where what it holds is needed: test it for null in an
/// `if` that leaves, after which it is narrowed, then do what `then` says, with the
/// name to use between its two parts. A test narrows only a local, a parameter or a
/// field reached from one, so any other value is bound first.
pub fn guardFix(c: *Checker, e: *const ast.Expr, then: [2][]const u8) ![]const u8 {
    const x = try c.text(e);
    // `own o`: the test reads `o`, and the word stays where the value is taken.
    const tested = try c.text(pastOwn(e));
    // The place a call hands out, `?mut V`, stands where it is written: bound, it is tested.
    const p = (try c.pathOf(e)).narrowable();
    const stands = if (p.local) |i| if (c.locals.items[i].binding) |b| b.stands else false else false;
    if (p.local != null and !stands) {
        // A `??T` tested once is still a `?T`: a test removes one level.
        if (try c.narrowedBy(e)) |n| {
            return c.print("{s}, which removes one level of `?`, and one is left: test it again, as in `if {s} == null {{ {s} }}`, then {s}{s}{s}", .{ try c.whyNarrowed(n), tested, try c.guardLeave(tested, .null_value), then[0], x, then[1] });
        }
        return c.print("test it first, as in `if {s} == null {{ {s} }}`, then {s}{s}{s}", .{ tested, try c.guardLeave(tested, .null_value), then[0], x, then[1] });
    }
    const y = try c.freshName();
    const given = if (ownMark(e) != null) try c.print("own {s}", .{y}) else y;
    const place = if (stands or c.isPlaceCall(stripParens(pastOwn(e)))) "mut " else "";
    return c.print("bind it and test it first, as in `let {s} = {s}{s}`, then `if {s} == null {{ {s} }}`, then {s}{s}{s}", .{ y, place, x, y, try c.guardLeave(y, .null_value), then[0], given, then[1] });
}

/// The value a function is called on, as a fix writes it before `.`: in parentheses
/// when it is an operator or a `try`, as in `(a + b).hash()`.
pub fn receiverText(c: *Checker, e: *const ast.Expr) ![]const u8 {
    const x = try c.text(e);
    return switch (stripParens(e).kind) {
        .unary, .binary, .@"try" => c.print("({s})", .{x}),
        else => x,
    };
}

/// The left side of `??` as a fix writes it: in parentheses when it is a binary
/// operator.
pub fn defaultSide(c: *Checker, e: *const ast.Expr) ![]const u8 {
    const x = try c.text(e);
    return if (stripParens(e).kind == .binary) c.print("({s})", .{x}) else x;
}

/// A guard in a test or a helper in a test file must fail the test, not return early:
/// nothing in an ordinary file reaches a test file, so its file decides.
/// Keep the subject in the panic text when it is a name or field path.
pub fn guardLeave(c: *Checker, subject: []const u8, failure: enum { null_value, error_value, missing_error, zero_value }) ![]const u8 {
    if (!c.file.is_test_file) return leaveWord(c);
    const reason, const fallback = switch (failure) {
        .null_value => .{ "is null", "unexpected null" },
        .error_value => .{ "holds an error", "unexpected error" },
        .missing_error => .{ "has no error", "expected an error" },
        .zero_value => .{ "is zero", "unexpected zero" },
    };
    for (subject) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '.') return c.print("panic(\"{s}\")", .{fallback});
    }
    return c.print("panic(\"{s} {s}\")", .{ subject, reason });
}

/// How a fix leaves the body: `return`, or `return …` in a function that returns a value,
/// which an iterator is not, its `yield`s checked as its items' `return`s included.
pub fn leaveWord(c: *Checker) []const u8 {
    return if (c.sig != null and c.sig.?.ret != null and c.iter.sig == null) "return …" else "return";
}

/// Reports `e`, an optional of type `t`, used where only what it holds can be, which
/// `so` says, with the fix that tests it first and then does `then` (see `guardFix`).
/// The other fix is a default with `??` for a value, and a `let` assigned in each
/// block of an `if` for what is read from one.
pub fn optionalUse(c: *Checker, e: *const ast.Expr, t: Type, so: []const u8, then: [2][]const u8, reads: bool) !void {
    if (try c.notNarrowed(e, t)) return;
    const other = if (reads)
        "or, for a value to use when it is null, assign a `let` in each block of an `if`"
    else
        try c.print("or give a default: `{s} ?? …`", .{try defaultSide(c, e)});
    try c.report(e.start, "optional-value", try c.print("`{s}` is {f}, which may be null, so {s}", .{ try c.text(e), diag.an(try c.tn(t)), so }), try c.print("{s}; {s}", .{ try guardFix(c, e, then), other }));
}

/// Reports `e`, a value or an error of type `t`, used where only a value can be: its
/// error is tested first. A test that explains why it isn't known to hold a value here
/// is named (see `notNarrowed`).
pub fn resultUse(c: *Checker, e: *const ast.Expr, t: Type) !void {
    if (try c.notNarrowed(e, t)) return;
    const x = try c.text(e);
    // A task's result, written at the `}`: no line of the block can test it.
    if (e.kind == .spawn) {
        try c.report(e.start, "result-value", try c.print("`{s}` gives {f}, which may hold an error, and its place takes {f}", .{ x, diag.an(try c.tn(t)), diag.an(try c.tn(t.unionValue())) }), try resultGuard(c, e, t));
        return;
    }
    if (t.unionValue() == .void) {
        try c.report(e.start, "result-value", try c.print("`{s}` is {f}, which holds no value: only an error, or nothing", .{ x, diag.an(try c.tn(t)) }), try c.print("use it only to test its error, as in `if {s}.error != null {{ … }}`", .{x}));
        return;
    }
    try c.report(e.start, "result-value", try c.print("`{s}` is {f}, which may hold an error, so it can't be used as {f} here", .{ x, diag.an(try c.tn(t)), diag.an(try c.tn(t.unionValue())) }), try resultGuard(c, e, t));
}

/// The fix for `e`, a `T!E` of type `t`, where its value is needed: test its error in
/// an `if` that leaves, after which it is the value. A call is bound first: it has no
/// name to narrow.
pub fn resultGuard(c: *Checker, e: *const ast.Expr, t: Type) ![]const u8 {
    const x = try c.text(e);
    // A task's result, written at the `}`: no line of the block can test it.
    if (e.kind == .spawn) return c.print("write `try {s}`, whose error leaves the function at the `}}` and cancels the other tasks; or write the whole result to a place of its type, `{s}`, declared above the block, and test its error after the `}}`", .{ x, try c.tn(t) });
    // A value held only for its drop is never read: it is held by a block.
    if (held.holdsHeldOnly(c, t.unionValue())) return held.heldUse(c, e, t);
    const p = try c.pathOf(e);
    // `try` takes a call, and passes up the error of a local where it is bound.
    if (p.local) |i| if (p.fields.len == 0) if (try c.tryAtBinding(i)) |binding| {
        // A place a call hands out, changed through the name: named writable too.
        const l = c.locals.items[i];
        if (!l.mutable and c.inBorrowedPlace(e)) if (l.bound) |b| if (b.decl.value) |value| if (c.isPlaceCall(value)) {
            return c.print("pass its error up and name the place writable where it is bound: `let {s} = mut try {s}` on line {d}", .{ x, l.call.?, l.line });
        };
        return c.print("pass its error up where it is bound: {s}, after which `{s}` is the `{s}`", .{ binding, x, try c.tn(t.unionValue()) });
    };
    if (p.local == null and isCall(stripParens(e)) and c.tryApplies(t)) {
        const y = try c.freshName();
        // A place a call hands out, changed or handed out past its error: named writable.
        if (c.isPlaceCall(e)) if (placeAround(c, e)) |place|
            return c.print("name the place on the line before, `let {s} = mut try {s}`, and write `{s}` here", .{ y, x, try std.mem.replaceOwned(u8, c.arena, c.source(place), x, y) });
        return c.print("pass its error up: `let {s} = try {s}`, after which `{s}` is the `{s}`", .{ y, x, y, try c.tn(t.unionValue()) });
    }
    if (p.local != null) {
        return c.print("test its error first, as in `if {s}.error != null {{ {s} }}`, after which `{s}` is the `{s}`", .{ x, try c.resultLeave(x, t), x, try c.tn(t.unionValue()) });
    }
    const y = try c.freshName();
    return c.print("bind it and test its error first, as in `let {s} = {s}`, then `if {s}.error != null {{ {s} }}`, after which `{s}` is the `{s}`", .{ y, x, y, try c.resultLeave(y, t), y, try c.tn(t.unionValue()) });
}

/// The place `e` is the root of, borrowed with `mut` or `->` (see `inBorrowedPlace`), or
/// handed out by a `return` past a `try`, `return try t->at(k).xs` in a function whose
/// result is `mut V in m`; null where it is read.
pub fn placeAround(c: *Checker, e: *const ast.Expr) ?*const ast.Expr {
    if (c.inBorrowedPlace(e)) return c.views.borrowed_place;
    const sig = c.sig orelse return null;
    if (!c.statement.returning or sig.place == .none) return null;
    var place = stripParens(c.statement.value orelse return null);
    if (place.kind == .@"try") place = stripParens(place.kind.@"try");
    var at = place;
    while (at != e) at = stripParens(switch (at.kind) {
        .field => |f| f.object,
        .index => |x| x.object,
        else => return null,
    });
    return place;
}

/// Reports `.error` read from `object`, of type `t`, which is not a `T!E`.
pub fn noError(c: *Checker, object: *const ast.Expr, t: Type, name: ast.Name) !void {
    const x = try c.text(object);
    if (t.isOptional() and t.base().isUnion()) {
        return optionalUse(c, object, t, "its error can't be read", .{ "read `", ".error`" }, true);
    }
    const p = try c.pathOf(object);
    if (p.local) |i| if (p.fields.len == 0 and c.locals.items[i].type.base().isUnion()) if (try c.narrowedBy(object)) |n| {
        const why = try c.print("`{s}` is {f} here: {s}, so `{s}.error` is always null", .{ x, diag.an(try c.tn(t)), try c.whyNarrowed(n), x });
        // The fix is what reads the error's: a null test of it, or a `match` on it.
        if (c.flow.error_reader) |r| if (@import("match.zig").errorOf(r.side) == object) switch (r.at.kind) {
            .match => return c.reportFix(object.start, "never-error", try c.print("{s}, and this `match` always takes its `null` arm", .{why}), try c.nullArmInPlace(r.at)),
            .binary => |b| return c.reportFix(object.start, "never-error", why, try c.neverNullFix(r.at, r.side, b.op == .eq)),
            else => {},
        };
        try c.report(object.start, "never-error", why, try c.print("remove the read of `{s}.error`, or move it where `{s}` may hold an error", .{ x, x }));
        return;
    };
    try c.report(name.start, "no-error", try c.print("`{s}` is {f}, and only a value or an error, `T!E`, has `.error`", .{ x, diag.an(try c.tn(t)) }), "remove `.error`");
}

/// Checks `a`, an argument of a call that can't be checked as one, for its own errors:
/// what is borrowed with `mut`, alone.
pub fn argAlone(c: *Checker, a: *const ast.Expr) !void {
    _ = try argAloneType(c, a);
}

/// `argAlone`, giving the argument's type: `.err` for one that has none of its own, as
/// an anonymous function.
pub fn argAloneType(c: *Checker, a: *const ast.Expr) !Type {
    return (try argAloneValue(c, a)).type;
}

/// The checked argument behind `argAloneType`, for a fix that needs a value fact.
pub fn argAloneValue(c: *Checker, a: *const ast.Expr) !*C.Expr {
    // An anonymous function is checked only with its parameter.
    if (stripParens(a).kind == .anon) return c.err_expr;
    // `own x`'s place is the call's to judge, which has an error of its own.
    const v = if (a.kind == .borrow_mut) a.kind.borrow_mut else pastOwn(a);
    // A parameter of a function type has no error of its own where it goes.
    const outer = c.callback_ok;
    c.callback_ok = true;
    defer c.callback_ok = outer;
    // A place borrowed is checked as one, which is not a read of it (see `heldRead`).
    const borrowed = c.views.borrowed_place;
    defer c.views.borrowed_place = borrowed;
    if (a.kind == .borrow_mut) c.views.borrowed_place = v;
    // A value that takes its type from where it goes, as `null` or `[]`, has none here, and
    // no error for that: the call's own error is what stands in its way.
    return expr(c, v, if (takesType(v)) .err else null);
}

/// Reports `object.name(args)` on an optional of type `t`. The habits of other languages
/// for an optional get the fix in this one.
pub fn optionalCall(c: *Checker, object: *const ast.Expr, t: Type, name: ast.Name, args: []const *ast.Expr, arrow: bool) !void {
    for (args) |a| try argAlone(c, a);
    const x = try c.text(object);
    const word = name.text;
    if (std.mem.eql(u8, word, "unwrap") or std.mem.eql(u8, word, "expect")) {
        try c.report(name.start, "unwrap", try c.print("`{s}` is {f}, and there is no `.{s}()`: an optional is unwrapped by a test for null, in an `if` that leaves", .{ x, diag.an(try c.tn(t)), word }), try c.print("{s}; or give a default: `{s} ?? …`", .{ try guardFix(c, object, .{ "use `", "`" }), try defaultSide(c, object) }));
    } else if (std.mem.eql(u8, word, "unwrap_or") and args.len == 1) {
        const parens = stripParens(args[0]).kind == .binary;
        try c.report(name.start, "unwrap", try c.print("`{s}` is {f}, and there is no `.unwrap_or()`: `??` gives what to use when an optional is null", .{ x, diag.an(try c.tn(t)) }), try c.print("write `{s} ?? {s}{s}{s}`", .{ x, if (parens) "(" else "", try c.text(stripParens(args[0])), if (parens) ")" else "" }));
    } else if (std.mem.eql(u8, word, "is_some") or std.mem.eql(u8, word, "is_none")) {
        try c.report(name.start, "unwrap", try c.print("`{s}` is {f}, and there is no `.{s}()`: an optional is compared with `null`", .{ x, diag.an(try c.tn(t)), word }), try c.print("write `{s} {s} null`", .{ x, if (word[3] == 's') "!=" else "==" }));
    } else {
        const call = try c.print("{s}{s}(…)`", .{ if (arrow) "->" else ".", word });
        try optionalUse(c, object, t, "a function can't be called on it", .{ "call `", call }, true);
    }
}

/// A value of type `t`, for a fix: `0`, `false`, `null`, or a literal (see
/// `literalExample`); `…` for a type parameter.
pub fn valueExample(c: *Checker, t: Type) error{OutOfMemory}![]const u8 {
    if (t.isInt()) return "0";
    if (t.isFloat()) return "0.0";
    if (t == .bool) return "false";
    if (t.isOptional()) return "null";
    if (t == .string or t.isLanes() or c.table.list.funcOf(t) != null) return literalExample(c, t);
    const i = t.namedIndex() orelse return "…";
    if (c.table.typeAt(i).param or c.table.typeAt(i).iface != null) return "…";
    return literalExample(c, t);
}

/// `name`, another language's word for an absent or unset value (`None`, `nil`, `nullptr`,
/// `undefined`), where a value of `want` goes. `null` is the fix only where `want` is
/// optional. C's and Zig's `undefined` as a variable's value, memory left unset, is a
/// starting value written out; anywhere else, as an argument or in a comparison, it is
/// read as the absent value the others are, which needs an optional type.
pub fn nullWord(c: *Checker, e: *const ast.Expr, name: []const u8, want: ?Type) !void {
    const absent = try c.print("there is no `{s}`: the absent value of an optional is `null`", .{name});
    const unset = std.mem.eql(u8, name, "undefined") and startsVariable(c, e);
    const w = want orelse .err;
    if (w == .err) return c.report(e.start, "null-word", if (unset) "there is no `undefined`: a value is never left unset" else absent, if (unset) "write a starting value, as `0` or `[64]u8.filled(0)`" else "write `null`");
    if (w.isOptional()) return c.reportEdit(e.start, "null-word", absent, .of(e, "null"));
    const t = try c.tn(w);
    const example = if (try valueOf(c, w)) |v| try c.print(", as in `{s}`", .{v}) else "";
    if (unset) {
        const message = try c.print("there is no `undefined`: a value is never left unset, and {f} can't be `null`", .{diag.an(t)});
        if (try startValue(c, w)) |v| return c.reportEdit(e.start, "null-word", message, .of(e, v));
        return c.report(e.start, "null-word", message, try c.print("give a starting value{s}", .{example}));
    }
    try c.report(e.start, "null-word", try c.print("{s}, and {f} isn't optional", .{ absent, diag.an(t) }), try c.print("give {f}{s}; or, for no value, make the type `?{s}` and write `null`", .{ diag.an(t), example, t }));
}

/// Whether `e` is the whole value a `let`, a `var` or an assignment gives a variable.
fn startsVariable(c: *Checker, e: *const ast.Expr) bool {
    return switch (c.statement.current orelse return false) {
        .local => |l| l.value == e,
        .assign => |a| a.op == null and a.value == e,
        else => false,
    };
}

/// `valueExample` of `t`, where it shows a value: none for a type parameter, or for a
/// struct whose fields are hidden here and that has no function of its own to make one.
fn valueOf(c: *Checker, t: Type) !?[]const u8 {
    if (t.namedIndex()) |i| if (hidden(c, i) and c.table.list.arrayOf(t) == null and !c.table.list.isSlice(t)) return makerOf(c, t);
    const v = try valueExample(c, t);
    return if (std.mem.eql(u8, v, "…")) null else v;
}

/// The value a variable of `t` can start with whatever it is used for, as `0`, an empty
/// list or `[64]u8.filled(0)`; null for a type with none, as a struct, whose values mean
/// something.
fn startValue(c: *Checker, t: Type) !?[]const u8 {
    if (t.isOptional()) return "null";
    if (t.isInt()) return "0";
    if (t.isFloat()) return "0.0";
    if (t == .bool) return "false";
    if (t == .string) return "\"\"";
    if (t.isVector() or t.isMask()) return try literalExample(c, t);
    // An empty collection: `List<u8>.new()`.
    const l = c.table.list;
    if ((l.listOf(t) != null and l.sliceItem(t) == null) or l.mapOf(t) != null or l.setOf(t) != null) return try c.print("{s}.new()", .{try c.tn(t)});
    const a = l.arrayOf(t) orelse return null;
    return try c.print("{s}.filled({s})", .{ try c.tn(t), try startValue(c, a.item) orelse return null });
}

/// A literal of struct type `t` with `…` for each value, as in `Point{ x: …, y: … }`,
/// or the first variant of an enum, as in `Op.Add` or `Shape.Circle{ r: … }`. Of a type
/// of `std`, the call that makes one: `List<u8>.new()`, or `m->add(x)` for a handle.
pub fn literalExample(c: *Checker, t: Type) error{OutOfMemory}![]const u8 {
    if (t == .string) return "\"text\"";
    if (t.isVector()) return c.print("{s}.filled({s})", .{ @tagName(t), if (t.lane().isFloat()) "0.0" else "0" });
    if (t.isMask()) return c.print("{s}.lanes_below(0)", .{@tagName(t)});
    // A function value is a function's name: one of the module's of that type, if it
    // has one.
    if (c.table.list.funcOf(t) != null) {
        for (0..c.table.sigScanEnd()) |i| {
            const sig = c.table.sigAt(i).*;
            if (sig.type_params.len > 0 or sig.view != null or sig.kind != .declared or sig.src.in_std or !visible(c, @intCast(i))) continue;
            if (try c.sigType(sig, &.{}) == t) return try c.named(sig);
        }
        return c.fnExample(t);
    }
    const info = c.table.typeAt(t.namedIndex().?).*;
    // A slice has no literal: it is a list borrowed, or a slice of one.
    if (c.table.list.isSlice(t)) return c.print("xs[a..<b]", .{});
    if (c.table.list.arrayOf(t)) |a| return c.print("{s}.filled({s})", .{ try c.tn(t), try valueExample(c, a.item) });
    // A type of `std` has no literal outside it: it is made by a function of its own.
    if (hidden(c, t.namedIndex().?)) if (try makerOf(c, t)) |m| return m;
    if (info.variants) |vs| {
        if (vs.len == 0) return c.named(info);
        if (vs[0].fields.len == 0) return c.named(info.variantRecord(0));
        return literalOf(c, info.variantRecord(0));
    }
    return literalOf(c, info.record());
}

/// The call that makes a value of `t`, a type whose fields are hidden here: `List<u8>.new()`,
/// or `m->add(x)` for a handle; null where `t` has none this knows.
fn makerOf(c: *Checker, t: Type) !?[]const u8 {
    const s = t.namedIndex().?;
    if (isHandle(c, s)) return "m->add(x)";
    if (c.table.list.isIo(t)) return "io";
    if (c.isStdType(t, "std::Duration")) return "5s";
    if (c.isStdType(t, "std::Instant")) return "time::monotonic(io)";
    if (c.isStdType(t, "std::Timestamp")) return "time::now(io)";
    const k = c.table.findAttached(s, "new") orelse return null;
    // Its arguments named as its parameters are: `testing::World.new(seed)`.
    var args: std.ArrayList(u8) = .empty;
    for (c.table.sigAt(k).params, 0..) |p, i| try args.print(c.arena, "{s}{s}", .{ if (i == 0) "" else ", ", p.name });
    return try c.print("{s}.new({s})", .{ try c.named(c.table.typeAt(s).*), args.items });
}

/// The literal of `r`, with `…` for each value.
pub fn literalOf(c: *Checker, r: Record) ![]const u8 {
    const values = try c.arena.alloc([]const u8, r.fields.len);
    @memset(values, "…");
    return c.writeFields(try c.named(r), r.fields, values);
}

/// Reports `e`, the variant `r` called with `args` as a function, written `written` at
/// `at`: its value is a literal of its fields, or its name alone, written `full`.
pub fn variantCalled(c: *Checker, e: *const ast.Expr, at: u32, written: []const u8, full: []const u8, r: Record, args: []const *ast.Expr) !void {
    if (r.fields.len > 0) {
        const message = try c.print("`{s}` is a variant, not a function: its value is a literal that gives each field by name", .{written});
        return c.reportFix(at, "variant-call", message, try positionalLiteral(c, e, full, r, args));
    }
    for (args) |a| try argAlone(c, a);
    try c.reportEdit(at, "variant-call", try c.print("`{s}` is a variant, not a function, so it takes no parentheses", .{written}), .of(e, full));
}

/// The fix for `e`, `name(args)`: the struct or variant `r` called, as a constructor is
/// in C++, Rust, TypeScript and Python, where its value is a literal that gives each field
/// by name; or `name{args}`, Go's literal of values with no field names. `name` is the
/// spelling written, a module or type alias included, as the declaration may not be in
/// scope. Checks `args`. An argument written Python's way, `x = 1`, goes to the field it
/// names. Any other goes to a field only where its type fits no other field, so the literal
/// is an edit only when the names and the types place every argument; else words, with `…`
/// for the fields left: which field an argument meant is the writer's guess at an order, and
/// a wrong guess between two fields of one type would compile. No argument is placed by
/// elimination, as `2` into `n` once `1.5` has taken `x` of `F{ n: i32, x: f64 }`: that the
/// other fields are taken says what the writer's order would have to be, not what it was. A
/// variant written as a tuple, `Move(i32, i32)`, has its fields in the order of its types,
/// so there the call's order is the field's. Once every argument is placed, a field none
/// gives that has a default is left to `..`.
pub fn positionalLiteral(c: *Checker, e: *const ast.Expr, name: []const u8, r: Record, args: []const *ast.Expr) !Checker.Fix {
    const n = r.fields.len;
    // The values, past the name of each written `x = 1`.
    const values = try c.arena.alloc(*const ast.Expr, args.len);
    var named = false;
    for (values, args) |*v, a| {
        v.* = if (a.kind == .named_arg) a.kind.named_arg.value else a;
        named = named or a.kind == .named_arg;
    }
    if (r.variant) |v| if (r.of.variants.?[v].tuple and args.len == n and !named) {
        const texts = try c.arena.alloc([]const u8, n);
        for (texts, args) |*x, a| {
            try argAlone(c, a);
            x.* = c.source(a);
        }
        return c.fixOf(.of(e, try c.writeFields(name, r.fields, texts)));
    };
    // `fits[i * n + k]`: argument `i` fits field `k`.
    const fits = try c.arena.alloc(bool, args.len * n);
    for (values, 0..) |a, i| {
        const v = try argAloneValue(c, a);
        for (r.fields, 0..) |f, k| fits[i * n + k] = try fitsField(c, a, v, f.type);
    }
    // `taken[k]`: the argument field `k` gives, once placed.
    const taken = try c.arena.alloc(?usize, n);
    @memset(taken, null);
    const placed = try c.arena.alloc(bool, args.len);
    @memset(placed, false);
    // A name places its value in the field it names, which no other argument then fits; a
    // name of no field, or one given twice, places nothing.
    var unplaced: ?struct { name: []const u8, twice: bool } = null;
    for (args, 0..) |a, i| if (a.kind == .named_arg) {
        const written = a.kind.named_arg.name.text;
        const k = r.field(written) orelse {
            if (unplaced == null) unplaced = .{ .name = written, .twice = false };
            continue;
        };
        if (taken[k] != null) {
            if (unplaced == null) unplaced = .{ .name = written, .twice = true };
            continue;
        }
        taken[k] = i;
        placed[i] = true;
        for (0..args.len) |j| fits[j * n + k] = false;
    };
    // The rest by their types, where there is an argument for each field.
    if (args.len == n and unplaced == null) {
        // An argument whose type fits one field takes it, unless another fits only that one too.
        const only = try c.arena.alloc(?usize, args.len);
        for (only, placed, 0..) |*o, p, i| o.* = if (p) null else onlyField(fits[i * n ..][0..n]);
        for (only, 0..) |o, i| if (o) |k| if (std.mem.count(?usize, only, &.{k}) == 1) {
            taken[k] = i;
            placed[i] = true;
        };
        // The rest, one constant written alike that fits just the fields left, as `0` in
        // `Point(0, 0)`, gives the same literal in any order.
        if (sameRest(c, values, placed, fits, taken)) {
            var i: usize = 0;
            for (taken) |*t| if (t.* == null) {
                while (placed[i]) i += 1;
                t.* = i;
                placed[i] = true;
            };
        }
    }
    const all = std.mem.indexOfScalar(bool, placed, false) == null;
    const texts = try c.arena.alloc(?[]const u8, n);
    var complete = true;
    for (texts, taken, r.fields) |*x, t, f| {
        x.* = if (t) |i| c.source(values[i]) else if (all and f.default != null) null else "…";
        complete = complete and (t != null or x.* == null);
    }
    const literal = try @import("members.zig").writeFieldsRest(c, name, r.fields, texts);
    if (all and complete) return orderedFix(c, e, literal, values, taken, "a literal evaluates its values in the order of its fields");
    if (all or (args.len != n and !named)) return .{ .text = try c.print("write `{s}`", .{literal}) };
    var left: std.ArrayList(*const ast.Expr) = .empty;
    for (values, placed) |a, p| if (!p) try left.append(c.arena, a);
    const why = if (unplaced) |u|
        (if (u.twice) try c.print("`{s}` is given twice", .{u.name}) else try c.print("`{s}` has no field `{s}`", .{ try c.named(r), u.name }))
    else
        "the order of the arguments doesn't say which";
    return .{ .text = try c.print("write `{s}`, with {s}{s} after the field it is for: {s}", .{ literal, try listOf(c, left.items), if (left.items.len == 1) "" else " each", why }) };
}

/// The fix that writes `text` for `e`, where `values` were written in their order and
/// `text` evaluates them in the order of `taken` (its place `k` gives `values[taken[k]]`,
/// null for none): an edit where that order means what the written one did (`Order.kept`);
/// where it means something else, as `own re` moved before `re.group("x")` reads it, words
/// that bind the values written first to locals (`Order.clash`); else words naming the
/// values in their new order, with `why`, the rule of that order.
pub fn orderedFix(c: *Checker, e: *const ast.Expr, text: []const u8, values: []const *const ast.Expr, taken: []const ?usize, why: []const u8) !Checker.Fix {
    const order = try Order.of(c, values, taken);
    if (order.kept()) return c.fixOf(.of(e, text));
    if (order.clash()) |clash| {
        var first: std.ArrayList(*const ast.Expr) = .empty;
        const labels = try c.arena.alloc([]const u8, values.len);
        for (labels, values) |*l, v| l.* = c.source(v);
        for (try order.bound(c)) |i| try first.append(c.arena, values[i]);
        return .{ .text = try c.print("bind {s} to locals first, in the order written, and write `{s}` with each local in its place: {s}", .{ try listOf(c, first.items), text, try order.clashWords(c, clash, labels) }) };
    }
    var moved: std.ArrayList(*const ast.Expr) = .empty;
    for (taken) |t| if (t) |i| if (!order.free[i]) try moved.append(c.arena, values[i]);
    return .{ .text = try c.print("write `{s}` if {s} may be evaluated in that order: {s}", .{ text, try listOf(c, moved.items), why }) };
}

/// How values written in one order are evaluated in another: `taken[k]` is the value
/// evaluated `k`th, null for none, of `values`, in the order written.
pub const Order = struct {
    values: []const *const ast.Expr,
    taken: []const ?usize,
    /// Per value: it gives the same wherever it is evaluated, being a constant, or a value
    /// with no call that moves nothing (`own`, which `callFree` passes) and reads no local
    /// another value moves or changes. Beside a call, which may print or loop, such a value
    /// is free only if it can't panic, a local or a field of one: `xs[9]` or `a + b`
    /// after `say(io)` would panic after the call has printed. Two panics swapped are not
    /// counted: either way the statement fails, only its message differs.
    free: []const bool,
    /// Per value: the locals it names, and those it moves or changes.
    uses: []const Uses,

    pub fn of(c: *Checker, values: []const *const ast.Expr, taken: []const ?usize) !Order {
        const uses = try c.arena.alloc(Uses, values.len);
        for (uses, values) |*u, v| {
            u.* = .{ .arena = c.arena };
            try ast.walk(v, u);
        }
        const callFree = @import("helpers.zig").callFree;
        const calls = for (values) |v| {
            if (!callFree(v) and !fixedValue(v)) break true;
        } else false;
        const free = try c.arena.alloc(bool, values.len);
        for (free, values, 0..) |*f, v, i| f.* = fixedValue(v) or (callFree(v) and (!calls or readsOnly(v)) and uses[i].writes.items.len == 0 and for (uses, 0..) |other, j| {
            if (j != i and other.changes(uses[i].names.items) != null) break false;
        } else true);
        return .{ .values = values, .taken = taken, .free = free, .uses = uses };
    }

    /// Whether the new order means what the order written does: the values that aren't
    /// free keep their order.
    pub fn kept(o: Order) bool {
        var last: usize = 0;
        for (o.taken) |t| if (t) |i| if (!o.free[i]) {
            if (i < last) return false;
            last = i;
        };
        return true;
    }

    /// Two values the new order evaluates the other way round, where one moves or changes
    /// a local the other names: `own re` before `re.group("x")`, or two `bump(mut n)`.
    pub fn clash(o: Order) ?Clash {
        for (o.taken, 0..) |t, k| if (t) |later| for (o.taken[k + 1 ..]) |u| if (u) |earlier| {
            if (earlier > later or o.free[earlier] or o.free[later]) continue;
            const w = o.uses[later].changes(o.uses[earlier].names.items) orelse o.uses[earlier].changes(o.uses[later].names.items) orelse continue;
            return .{ .first = earlier, .then = later, .name = w.name };
        };
        return null;
    }

    /// The values a fix binds to locals before the statement, in the order written, so
    /// that the rest, evaluated in the new order after them, run in the order written: the
    /// fewest values written first that leave the rest in order.
    pub fn bound(o: Order, c: *Checker) ![]const usize {
        var cut: usize = 0;
        var most: ?usize = null;
        for (o.taken) |t| if (t) |i| if (!o.free[i]) {
            if (most) |m| if (m > i) {
                cut = @max(cut, i + 1);
            };
            most = @max(most orelse i, i);
        };
        var out: std.ArrayList(usize) = .empty;
        for (0..cut) |i| if (!o.free[i]) try out.append(c.arena, i);
        return out.items;
    }

    /// Whether the statement being checked names, outside `e`, a local that one of `first`,
    /// the values `bound` gives, moves or changes: `n` of
    /// `n + Pair{ second: bump(mut n), first: bump(mut n) }.first`, read before the bumps
    /// as written, would be read after them were they on the lines before.
    pub fn namedBeside(o: Order, c: *Checker, first: []const usize, e: *const ast.Expr) bool {
        const Beside = struct {
            skip: *const ast.Expr,
            o: Order,
            first: []const usize,
            found: bool = false,

            pub fn expr(b: *@This(), x: *const ast.Expr) void {
                if (x == b.skip or b.found) return;
                if (x.kind == .name) for (b.first) |i| if (b.o.uses[i].changed(x.kind.name) != null) {
                    b.found = true;
                };
                x.children(b);
            }
        };
        var b: Beside = .{ .skip = e, .o = o, .first = first };
        const s = c.statement.current orelse return true;
        switch (s) {
            .@"for" => |f| ast.walk(f.header, &b),
            else => ast.walk(s, &b),
        }
        return b.found;
    }

    /// `x` in words, with `labels[i]` the text of value `i`: "`re.group("skip")` reads
    /// `re` before `own re` moves it".
    pub fn clashWords(o: Order, c: *Checker, x: Clash, labels: []const []const u8) ![]const u8 {
        const first = o.uses[x.first].changed(x.name);
        const then = o.uses[x.then].changed(x.name);
        const did = if (first) |w| w.verb() else "reads";
        const does = if (then) |w| w.verb() else "reads";
        return c.print("as written, `{s}` {s} `{s}` before `{s}` {s} it", .{ labels[x.first], did, x.name, labels[x.then], does });
    }
};

/// Two values of an `Order` the new order swaps, where one moves or changes the local
/// `name` the other names: `first` was written first.
pub const Clash = struct { first: usize, then: usize, name: []const u8 };

/// The locals a value names (`names`), and those it moves with `own` or changes with
/// `mut` or `->` (`writes`), by the local each place lies in.
pub const Uses = struct {
    arena: std.mem.Allocator,
    names: std.ArrayList([]const u8) = .empty,
    writes: std.ArrayList(Write) = .empty,

    pub const Write = struct {
        name: []const u8,
        moves: bool,

        fn verb(w: Write) []const u8 {
            return if (w.moves) "moves" else "changes";
        }
    };

    pub fn expr(u: *Uses, e: *const ast.Expr) std.mem.Allocator.Error!void {
        switch (e.kind) {
            .name => |n| try u.names.append(u.arena, n),
            .give => |p| if (localOf(p)) |n| try u.writes.append(u.arena, .{ .name = n, .moves = true }),
            .borrow_mut => |p| if (localOf(p)) |n| try u.writes.append(u.arena, .{ .name = n, .moves = false }),
            .method_call => |m| if (m.arrow) if (localOf(m.object)) |n| try u.writes.append(u.arena, .{ .name = n, .moves = false }),
            else => {},
        }
        try e.children(u);
    }

    /// What it does to one of `names`, if it moves or changes one.
    fn changes(u: Uses, names: []const []const u8) ?Write {
        for (u.writes.items) |w| for (names) |n| if (std.mem.eql(u8, w.name, n)) return w;
        return null;
    }

    fn changed(u: Uses, name: []const u8) ?Write {
        return u.changes(&.{name});
    }

    /// The local a place lies in: `p` of `p.at[i]`.
    fn localOf(e: *const ast.Expr) ?[]const u8 {
        var x = stripParens(e);
        while (true) switch (x.kind) {
            .name => |n| return n,
            .field => |f| x = stripParens(f.object),
            .index => |i| x = stripParens(i.object),
            .slice => |s| x = stripParens(s.object),
            .give => |g| x = stripParens(g),
            else => return null,
        };
    }
};

/// Reports `e`, a literal of values with no field names: Go's `Point{1, 2}` and
/// `Shape.Rect{3, 4}`, or C's `{1, 2}` where `want` is a struct, with the literal they
/// make (`positionalLiteral`). Checks its values.
fn positionalBraces(c: *Checker, e: *const ast.Expr, want: ?Type) !void {
    const lit = e.kind.positional;
    const items = lit.items;
    // C's `.x = 1` names its field, but not as a literal does.
    const named = for (items) |a| {
        if (a.kind != .named_arg) break false;
    } else items.len > 0;
    const message = if (lit.type_name == null)
        "there is no `{…}` without a type: a struct literal names its type, and gives each field as `name: value`"
    else
        try c.print("a {s} literal gives each field as `name: value`, {s}", .{ if (lit.variant == null) "struct" else "variant's", if (named) "not `name = value`" else "never by position" });
    // C's `int a[3] = {1, 2, 3}` and C++'s `std::vector<int> v = {1, 2}`: the items, in order.
    const unnamed = for (items) |a| {
        if (a.kind == .named_arg) break false;
    } else true;
    if (lit.type_name == null and unnamed) if (want) |w| if (c.table.list.arrayOf(w) != null or (c.table.list.listOf(w) != null and !c.table.list.isSlice(w))) {
        for (items) |a| try argAlone(c, a);
        const array = try c.print("[{s}]", .{if (items.len == 0) "" else c.src.text[items[0].start..items[items.len - 1].end]});
        const brackets = "there is no `{…}` without a type: an array literal is written in brackets";
        if (c.table.list.arrayOf(w) != null) return c.reportEdit(e.start, "positional-literal", brackets, .of(e, array));
        return c.report(e.start, "positional-literal", brackets, try c.print("write `List.from({s})`, which moves the items of an array into a new list", .{array}));
    };
    const made: ?struct { name: []const u8, r: Record } = made: {
        const t = if (lit.type_name) |n| try c.resolveType(n) else if (want) |w| (if (w.isOptional()) w.item() else w) else break :made null;
        const s = t.namedIndex() orelse break :made null;
        const info = c.table.typeAt(s).*;
        if (info.c_record != null or info.param or c.hidden(s) or c.table.list.iface(t) != null) break :made null;
        if (lit.variant) |v| {
            const x = if (info.isEnum()) info.variant(v.text) else null;
            break :made .{ .name = try c.print("{s}.{s}", .{ lit.type_name.?.text, v.text }), .r = info.variantRecord(x orelse break :made null) };
        }
        if (info.isEnum()) break :made null;
        break :made .{ .name = if (lit.type_name) |n| n.text else try c.named(info), .r = info.record() };
    };
    if (made) |m| return c.reportFix(e.start, "positional-literal", message, try positionalLiteral(c, e, m.name, m.r, items));
    // A name in braces is no keyword argument: its value is checked alone.
    for (items) |a| try argAlone(c, if (a.kind == .named_arg) a.kind.named_arg.value else a);
    const fix = if (lit.type_name) |n|
        try c.print("give each field by its name, as in `{s}{{ x: 1, y: 2 }}`", .{n.text})
    else
        "write the struct's literal, as in `Point{ x: 1, y: 2 }`, or an array literal, `[a, b]`";
    try c.report(e.start, "positional-literal", message, fix);
}

/// `xs` as code, each quoted, joined with `, ` and a last ` and `.
fn listOf(c: *Checker, xs: []const *const ast.Expr) ![]const u8 {
    var list: std.ArrayList(u8) = .empty;
    for (xs, 0..) |x, k| try list.print(c.arena, "{s}`{s}`", .{ if (k == 0) "" else if (k + 1 == xs.len) " and " else ", ", c.source(x) });
    return list.items;
}

/// Whether `a` is a local or a field of one, a read no check can fail.
fn readsOnly(a: *const ast.Expr) bool {
    var x = stripParens(a);
    while (true) switch (x.kind) {
        .name => return true,
        .field => |f| x = stripParens(f.object),
        else => return false,
    };
}

/// Whether `a` is a constant written as one, whose value no code before it changes.
fn fixedValue(a: *const ast.Expr) bool {
    const x = stripParens(a);
    return takesType(x) or x.kind == .bool or x.kind == .string or x.kind == .char;
}

/// The one field an argument fits, of `fits`; null for none or more than one.
fn onlyField(fits: []const bool) ?usize {
    var one: ?usize = null;
    for (fits, 0..) |f, k| if (f) {
        if (one != null) return null;
        one = k;
    };
    return one;
}

/// Whether the arguments `positionalLiteral` left unplaced are one constant, written alike,
/// that fits the fields left open and no other: which of them each copy takes doesn't
/// change the literal, and none is placed by the fields the others have taken.
fn sameRest(c: *Checker, args: []const *const ast.Expr, placed: []const bool, fits: []const bool, taken: []const ?usize) bool {
    var first: ?[]const u8 = null;
    for (args, placed, 0..) |a, p, i| if (!p) {
        const x = stripParens(a);
        if (x.kind == .match or !(needsContext(x) or x.kind == .bool or x.kind == .string)) return false;
        if (first) |f| if (!std.mem.eql(u8, f, c.source(a))) return false;
        first = c.source(a);
        for (taken, 0..) |t, k| if (fits[i * taken.len + k] != (t == null)) return false;
    };
    return first != null;
}

/// Whether `a`, an argument whose value is `v`, could be a field of type `t`: a number
/// literal where `t` is a number of its kind (an integer one for an integer or a float, a
/// float one for a float), and another value where it is of `t`, or an optional or a `T!E`
/// of `t` (a test of it is what is missing). An argument with no type of its own, or a
/// field of a type parameter, fits any. A literal's range doesn't place it: `-1` and `200`
/// would go to `u8` and `i8` the other way round from a writer who meant `-1` as all bits
/// set; one a field can't hold gets its own error once written there.
fn fitsField(c: *Checker, a: *const ast.Expr, v: *C.Expr, t: Type) !bool {
    if (t == .err or c.table.list.isOpen(t)) return true;
    const x = stripParens(a);
    if (needsContext(x) and x.kind != .match) {
        const b = t.base();
        const w = if (b.isUnion()) b.unionValue().base() else b;
        return w.isFloat() or w.isLanes() or (w.isInt() and !@import("helpers.zig").hasFloat(x));
    }
    if (v.type == .err) return true;
    const r = try c.coerce(try c.asSlice(v, t), t);
    return r.type == t or (r.type.isOptional() and r.type.item() == t) or (r.type.isUnion() and r.type.unionValue() == t);
}

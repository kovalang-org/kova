//! Basic habits: other languages' lengths, conversions, moves and swaps, stops, integer
//! arithmetic, comparisons, and names written as a constant's or a type's.

const std = @import("std");
const ast = @import("../../ast.zig");
const diag = @import("../../diag.zig");
const C = @import("../../checked.zig");
const Type = C.Type;
const Checker = @import("../../checker.zig").Checker;
const formatter = @import("../../format.zig");
const habits = @import("../habits.zig");
const Shape = habits.Shape;
const freedBy = @import("../calls.zig").freedBy;
const isOneOf = @import("../helpers.zig").isOneOf;
const needsContext = @import("../helpers.zig").needsContext;
const pastOwn = @import("../helpers.zig").pastOwn;
const stripParens = @import("../helpers.zig").stripParens;
const TypeRow = @import("types.zig").TypeRow;
const formats = @import("formats.zig");
const TypeFix = @import("types.zig").TypeFix;

pub const type_rows = [_]TypeRow{
    .{ .names = &.{ "float", "float32" }, .bare = TypeFix.replace("f32") },
    .{ .names = &.{ "double", "float64" }, .bare = TypeFix.replace("f64") },
    .{ .names = &.{ "char", "rune" }, .bare = .{ .why = "a byte of a `String` is a `u8`, and so is a character literal, as `'a'`; a decoded code point is a `u32`", .action = .{ .advice = "write `u8`" } } },
    .{ .names = &.{"int"}, .bare = .{ .why = "a number type names its size", .action = .{ .advice = "write `i32`, C's `int`, or `usize` for a length or an index" } } },
};

pub const call_rows = [_]habits.Row{
    // Python's and Go's `len(s)`, and C's `strlen(s)`.
    .{ .qualifiers = &.{""}, .names = &.{ "len", "strlen" }, .handler = length },
    // Go's `xs = append(xs, x)`.
    .{ .qualifiers = &.{""}, .names = &.{"append"}, .handler = append },
    // C's `atoi(s)`, JavaScript's `parseInt(s)` and the like.
    .{ .qualifiers = &.{""}, .names = &.{ "atoi", "atol", "atoll", "strtol", "strtoll", "strtoul", "strtoull", "stoi", "stol", "stoll", "stoul", "parseInt", "parse_int", "Atoi", "ParseInt" }, .handler = parseInt },
    // Rust's `drop(x)` and `std::mem::drop(x)`.
    .{ .qualifiers = &.{ "", "mem" }, .names = &.{"drop"}, .handler = drop },
    // C++'s `std::move(x)`, or written without its module.
    .{ .qualifiers = &.{ "", "std" }, .names = &.{"move"}, .handler = move },
    // C++'s `swap(a, b)` and `exchange(a, b)`, and Rust's `take(&mut x)` and `replace(…)`,
    // without `mem::`, or of a module without them, as `std::swap`.
    .{ .qualifiers = &.{ "", "*" }, .names = &.{ "swap", "exchange", "take", "replace" }, .handler = swap },
    // C's `abort()` and `assert(x)`, and Rust's `assert!(x)`.
    .{ .qualifiers = &.{""}, .names = &.{ "abort", "assert", "assert!" }, .handler = stop },
    // A panic caught in a test, as Go's `recover` in a helper or Rust's `catch_unwind`:
    // `testing::expect_panic(f)`, `testing::should_panic(…)`.
    .{ .module = "std::testing", .handler = expectPanic },
    // Failing the test that runs: Go's `t.Fatal(…)`, `t.Errorf(…)` and `t.FailNow()`, tape's
    // and ava's `t.fail(…)`, JUnit's `fail(…)` and `Assert.fail(…)`, pytest's `pytest.fail(…)`,
    // unittest's `self.fail(…)`, and `testing::fail(…)` or `testing::fatal(…)`.
    .{ .qualifiers = &.{"t"}, .names = &(fails_test ++ .{ "error", "errorf" }), .loose = true, .handler = failTest },
    .{ .qualifiers = &.{ "", "pytest", "Assert", "Assertions", "self" }, .names = &fails_test, .loose = true, .handler = failTest },
    .{ .module = "std::testing", .names = &fails_test, .loose = true, .handler = failTest },
    // Comparing with the value wanted under another name: Rust's `assert_eq!`, Python's
    // `self.assertEqual(…)`, Zig's `expectEqual`, JUnit's `assertEquals`, Ruby's
    // `assert_equal`, and `testing::expect_eq(…)`.
    .{ .module = "std::testing", .names = &expects_equal, .loose = true, .handler = expectEqual },
    .{ .qualifiers = &.{ "", "self", "Assert", "Assertions" }, .names = &expects_equal, .loose = true, .handler = expectEqual },
    // `Point(a)`: a struct made the way another language constructs one.
    .{ .qualifiers = &.{""}, .handler = construct },
    // `MAX_SIZE()`: a function named as C names a constant.
    .{ .qualifiers = &.{""}, .handler = constant },
};

pub const value_rows = [_]habits.ValueRow{ .{ .handler = swapOn }, .{ .handler = wrapping }, .{ .handler = rustInt } };

pub const method_rows = [_]habits.MethodRow{
    .{ .handler = dropMethod },
};

fn length(c: *Checker, s: Shape) habits.Error!bool {
    if (s.args.len != 1) return false;
    const wrap = switch (stripParens(s.args[0]).kind) {
        .unary, .binary, .@"try" => true,
        else => false,
    };
    try c.reportEdit(s.at, "unknown-function", try c.print("there is no function `{s}`: a length is a function called on the value", .{s.name}), s.around(if (wrap) "(" else "", s.args[0], if (wrap) ").len()" else ".len()"));
    return true;
}

/// Go's `xs = append(xs, x)`: a `List` grows in place, with `->push(x)`. The statement
/// that assigns the call to the list it grows is the edit's.
fn append(c: *Checker, s: Shape) habits.Error!bool {
    if (s.args.len < 2) return false;
    for (s.args) |a| try c.argAlone(a);
    const list = c.source(s.args[0]);
    const message = "there is no function `append`: a `List` grows in place, with `->push(x)` for an item, and `->append(items)` for a slice of them";
    const pushes = if (s.args.len == 2) try c.print("{s}->push({s})", .{ list, c.source(s.args[1]) }) else try c.print("{s}->push(x)` for each item, or `{s}->append([…])", .{ list, list });
    if (c.statement.current) |cur| if (cur == .assign and s.args.len == 2) {
        const a = cur.assign;
        if (a.op == null and a.value == s.e and std.mem.eql(u8, c.source(a.target), list)) {
            try c.reportEdit(s.at, "unknown-function", message, .{ .start = a.target.start, .end = a.value.end, .text = pushes, .fragment = true, .note = " in place of the assignment" });
            return true;
        }
        // `ys = append(xs, x)`: `ys` is a copy of `xs` and `x`, and `xs` stays as it is.
        if (a.op == null and a.value == s.e) {
            const target = c.source(a.target);
            try c.report(s.at, "unknown-function", message, try c.print("write `{s} = {s}.clone()`, then `{s}->push({s})`, on lines of their own, which leave `{s}` as it is", .{ target, list, target, c.source(s.args[1]), list }));
            return true;
        }
    };
    try c.report(s.at, "unknown-function", message, try c.print("write, on a line of its own, `{s}`, where `{s}` is a `var` of a `List`", .{ pushes, list }));
    return true;
}

fn parseInt(c: *Checker, s: Shape) habits.Error!bool {
    for (s.args) |a| try c.argAlone(a);
    const message = try c.print("there is no function `{s}`: text becomes an integer through `T.parse(text)`, a function on the integer type, as `i64.parse(text)`, which gives null for text that isn't one or doesn't fit", .{s.name});
    const fix: Checker.Fix = if (s.args.len == 0) .{ .text = "write `i64.parse(text)`" } else try c.fixOf(s.around("i64.parse(", s.args[0], ")"));
    try c.reportFix(s.at, "unknown-function", message, fix);
    return true;
}

fn move(c: *Checker, s: Shape) habits.Error!bool {
    if (s.args.len != 1) return false;
    try c.argAlone(s.args[0]);
    try c.reportEdit(s.at, "move-word", try c.print("there is no `{s}`: a value given away is marked `own` where it stands, as in `keep(own x)`", .{try s.what(c)}), s.around("own ", s.args[0], ""));
    return true;
}

/// Rust's `drop(x)`: a value is freed as it goes out of scope, never by a call.
fn drop(c: *Checker, s: Shape) habits.Error!bool {
    if (s.args.len != 1) return false;
    const t = try c.argAloneType(s.args[0]);
    const freed = try freedBy(c, s.args[0], t);
    try c.report(s.missingAt(), "cleanup-call", try c.print("{s}: `{s}` {s}", .{ try s.missing(c), c.source(s.args[0]), try freedHow(c, freed.held, freed.when) }), freed.fix);
    return true;
}

/// `x->drop()`, `std::Cleanup`'s function by its old name, `drop`, or Rust's `Drop::drop`.
fn dropMethod(c: *Checker, m: habits.Method) habits.Error!bool {
    if (m.on_type or m.args.len > 0 or !std.mem.eql(u8, m.name.text, "drop")) return false;
    const freed = try freedBy(c, m.object, Type.ofNamed(m.s));
    try c.report(m.name.start, "cleanup-call", try c.print("`{s}` has no function `drop`: `{s}` {s}", .{ try c.named(c.table.types()[m.s]), c.source(m.object), try freedHow(c, freed.held, freed.when) }), freed.fix);
    return true;
}

/// How a value a `drop` names is let go, after its name (see `freedBy`).
fn freedHow(c: *Checker, held: bool, when: []const u8) ![]const u8 {
    if (held) return "is held only for its drop, and let go at the `}` of the `hold` that holds it, on every way out of its block";
    return c.print("is freed once, by the compiler, when it goes out of scope{s}", .{when});
}

fn swap(c: *Checker, s: Shape) habits.Error!bool {
    // `xs.swap(i, j)` on a name that names nothing is no call of a module's.
    if (s.form != .bare and s.module == null) return false;
    const a = try c.argsAlone(s.args);
    const fix = (try c.memFix(s.e, s.name, a.texts, if (a.types.len > 0) a.types[0] else .err)).?;
    try c.reportFix(s.missingAt(), "unknown-function", try s.missing(c), fix);
    return true;
}

fn stop(c: *Checker, s: Shape) habits.Error!bool {
    const fix = try stopFix(c, s.name, s.args) orelse return false;
    try c.report(s.missingAt(), "unknown-function", try s.missing(c), fix);
    return true;
}

/// `testing::name(args)`, a function that would catch a panic, any name with `panic` in it,
/// as `testing::expect_panic(f)`: a panic can't be caught, so the test's header says it
/// expects one (design/tooling.md, Tests). The fix gives the header of the test the call is
/// in, from its line, with a string among the arguments as the start of the message. The
/// arguments are left unchecked, as the code in them moves to the test's body.
fn expectPanic(c: *Checker, s: Shape) habits.Error!bool {
    if (std.ascii.findIgnoreCase(s.name, "panic") == null) return false;
    const message = for (s.args) |x| {
        if (x.kind == .string) break c.source(x);
    } else "\"…\"";
    // The test's header: from the last line before the call that starts with `test "` to
    // the first after it that ends in `{`, on one line, as a header past the width breaks.
    const text = c.src.text;
    var line_start = std.mem.lastIndexOfScalar(u8, text[0..s.at], '\n') orelse 0;
    const head: ?[]const u8 = while (c.sig == null and line_start > 0) {
        const prev = if (std.mem.lastIndexOfScalar(u8, text[0..line_start], '\n')) |k| k + 1 else 0;
        if (std.mem.startsWith(u8, text[prev..], "test \"")) {
            const open = std.mem.indexOfPos(u8, text[0..s.at], prev, " {\n") orelse break null;
            break try formatter.oneLine(c.arena, text[prev..open]);
        }
        if (prev == 0) break null;
        line_start = prev - 1;
    } else null;
    const fix = if (head) |h|
        try c.print("write the test's header as `{s} panics {s} {{`, with the start of the message, and the code that panics in its body", .{ h, message })
    else
        try c.print("write a test whose header says so, `test \"…\" panics {s} {{`, with the start of the message, and the code that panics in its body", .{message});
    try c.report(s.missingAt(), "unknown-function", try c.print("{s}: a panic can't be caught, as it ends the process, so a test that expects one says so in its header and passes only if it ends in that panic", .{try s.missing(c)}), fix);
    return true;
}

/// The names, loose (see `habits.Row`), that fail the test that runs, whatever qualifies
/// them: JUnit's `fail(…)`, Go's `t.Fatal(…)`, `t.FailNow()`. Other names that start with
/// `fail`, as `fail_next`, would make a call fail (`net.isFailureHabit`).
const fails_test = [_][]const u8{ "fail", "failnow", "fatal", "fatalf" };

/// Whether `name` fails the test that runs (see `fails_test`).
pub fn failsTest(name: []const u8) bool {
    for (fails_test) |w| if (habits.eqlLoose(name, w)) return true;
    return false;
}

/// A call that fails the test that runs, as Go's `t.Fatalf(…)` or `testing::fail(…)`: a
/// test fails by `panic(…)`, so the fix is that line, an edit where the call is a statement
/// and its message translates, as one string literal, a `String` or Go's values and format
/// string (`fatalf`, `errorf`: a format string, as `fmt.Sprintf`'s; Go's others: values,
/// as `fmt.Sprintln`'s); Go's `t.Error`, which goes on, gets the same: a test fails where
/// either runs, and only the failures after it go unreported, since a test ends at its
/// first. Words in a test that `panics`, where the panic could be the one it expects and
/// pass it. A bare `fail(…)` outside a test file is another habit, a program's own stop.
fn failTest(c: *Checker, s: Shape) habits.Error!bool {
    if (s.form == .bare and !c.file.is_test_file) return false;
    const a = try c.argsAlone(s.args);
    const go = std.mem.eql(u8, s.qualifier, "t");
    const goes_on = go and std.ascii.startsWithIgnoreCase(s.name, "error");
    const format = std.ascii.endsWithIgnoreCase(s.name, "f");
    const panics = if (c.header) |h| if (h.test_decl) |t| t.panics else null else null;
    const message = try c.print("{s}: a test fails by `panic(\"…\")`, which ends it there and names its line{s}; a failed `testing::expect_equal` ends it the same way and shows both values", .{ try s.missing(c), if (goes_on) ", as Go's `t.Fatal` does: nothing fails a test and goes on" else "" });
    if (panics) |p| {
        try c.report(s.missingAt(), "unknown-function", message, try c.print("this test passes on a panic whose message starts with {s}, so write `panic(\"…\")` with what went wrong, in words that don't start that way", .{p.written}));
        return true;
    }
    const statement = if (c.statement.current) |cur| cur == .expr and stripParens(cur.expr) == s.e else false;
    const literal: ?[]const u8 = if (!statement or s.args.len == 0)
        null
    else if (s.args.len == 1 and !format and formats.body(c, s.args[0]) != null)
        c.source(stripParens(s.args[0]))
    else if (go or format or (s.args.len == 1 and a.types[0] == .string))
        try formats.text(c, s.args, a.types, if (format) .percent else .none, "")
    else
        null;
    if (literal) |l| {
        try c.reportEdit(s.missingAt(), "unknown-function", message, s.edit(try c.print("panic({s})", .{l})));
    } else try c.report(s.missingAt(), "unknown-function", message, "write `panic(\"…\")` with what went wrong, as in `panic(\"the parse failed\")`; to compare a value with the one wanted, `testing::expect_equal(got, want)`, and to check an error, `testing::expect_err(result, want)`");
    return true;
}

/// The names, loose (see `habits.Row`), that compare a value with the one wanted, as
/// `testing::expect(a == b)` does.
const expects_equal = [_][]const u8{ "expecteq", "expectequal", "asserteq", "asserteq!", "assertequal", "assertequals" };

/// A call that compares a value with the one wanted under another name, as Rust's
/// `assert_eq(a, b)` or `testing::expect_eq(a, b)`: the edit calls `testing::expect(a == b)`
/// with the arguments as written, in their order, since a swap would move their effects, each
/// in parentheses where `==` would bind it otherwise. A call other than of `std::testing` is
/// caught in a test file alone, where it can only mean that, but Rust's `assert_eq!(a, b)`,
/// which no function is named and which elsewhere stops the program when the two differ.
fn expectEqual(c: *Checker, s: Shape) habits.Error!bool {
    if (std.mem.eql(u8, s.name, "expect_equal")) return false;
    if (s.module == null and !c.file.is_test_file) {
        if (!std.mem.endsWith(u8, s.name, "!")) return false;
        const a = try c.argsAlone(s.args);
        if (a.texts.len != 2) return false;
        const l = try compared(c, s.args[0], a.texts[0]);
        const r = try compared(c, s.args[1], a.texts[1]);
        try c.report(s.missingAt(), "unknown-function", try s.missing(c), try c.print("to stop the program when two values differ, write `if {s} != {s} {{ panic(\"…\") }}`, with what went wrong; in a test, write `testing::expect({s} == {s})`", .{ l, r, l, r }));
        return true;
    }
    const m = c.file.modules.find("std::testing") orelse return false;
    const a = try c.argsAlone(s.args);
    const bind = try c.file.fixModule(c.arena, m);
    const message = try c.print("{s}: a value is compared with the one wanted by `testing::expect(got == want)`, and a failure shows both", .{try s.missing(c)});
    if (a.texts.len != 2) {
        try c.report(s.missingAt(), "unknown-function", message, try c.print("write `{s}::expect(got == want)`{s}", .{ bind.name, try bind.hint(c.arena) }));
        return true;
    }
    try c.reportEdit(s.missingAt(), "unknown-function", message, .{ .start = s.e.start, .end = s.e.end, .text = try c.print("{s}::expect({s} == {s})", .{ bind.name, try compared(c, s.args[0], a.texts[0]), try compared(c, s.args[1], a.texts[1]) }), .import = "std::testing" });
    return true;
}

/// `text`, argument `arg`'s, as a side of `==`: in parentheses where it is an operator that
/// binds no tighter, as `a || b`, `a ?? b` or another comparison, or a bitwise one, which
/// takes them beside any other.
fn compared(c: *Checker, arg: *const ast.Expr, text: []const u8) habits.Error![]const u8 {
    const x = pastOwn(arg);
    if (x.kind != .binary) return text;
    return switch (x.kind.binary.op.syntax().group) {
        .additive, .multiplicative => text,
        else => try c.print("({s})", .{text}),
    };
}

/// The fix for a call of `abort`, or `assert` with `args`, which other languages stop the
/// program with; null for an `assert` given other than one argument.
fn stopFix(c: *Checker, name: []const u8, args: []const *ast.Expr) habits.Error!?[]const u8 {
    const panic = "write `panic(\"…\")`, with what went wrong, as in `panic(\"the heap is empty\")`";
    if (std.mem.eql(u8, name, "abort")) return "to stop the program, " ++ panic;
    if (args.len != 1) return null;
    const cond = stripParens(args[0]);
    if (cond.kind == .bool and !cond.kind.bool) return "to stop the program, " ++ panic;
    const written = c.source(cond);
    const negated = switch (cond.kind) {
        .name, .call, .method_call, .path_call, .field, .bool => try c.print("!{s}", .{written}),
        .binary => |b| if (b.op.negated()) |op| try c.print("{s} {s} {s}", .{ c.source(b.lhs), op.symbol(), c.source(b.rhs) }) else try c.print("!({s})", .{written}),
        else => try c.print("!({s})", .{written}),
    };
    return try c.print("to stop the program when a condition fails, write `if {s} {{ panic(\"…\") }}`, with what went wrong; in a test, write `testing::expect({s})`", .{ negated, written });
}

/// Rust's `a.swap(b)`, `slot.replace(x)` and `slot.take()`, on a value whose type has no such
/// function: the fix calls `mem::replace` or `mem::swap`.
fn swapOn(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    const call = e.kind.method_call;
    const name = call.name.text;
    const what = if (std.mem.eql(u8, name, "replace") and call.args.len == 1)
        "`mem::replace` puts a new value in a place and gives back the old one"
    else if (std.mem.eql(u8, name, "swap") and call.args.len == 1)
        "`mem::swap` exchanges the values of two places"
    else if (std.mem.eql(u8, name, "take") and call.args.len == 0)
        "`mem::replace` moves the value out of a place and leaves another in its place"
    else
        return false;
    if (t.namedIndex()) |s| if (c.table.findAttached(s, name) != null or c.table.types()[s].field(name) != null) return false;
    if (c.table.isRejected(try c.tn(t), name)) return false;
    const a = try c.argsAlone(call.args);
    const texts = try std.mem.concat(c.arena, []const u8, &.{ &.{c.source(stripParens(call.object))}, a.texts });
    const fix = (try c.memFix(e, name, texts, t)).?;
    try c.reportFix(call.name.start, "unknown-function", try c.print("{f} has no function `{s}`: {s}", .{ diag.an(try c.tn(t)), name, what }), fix);
    return true;
}

fn construct(c: *Checker, s: Shape) habits.Error!bool {
    if (!ast.isTypeShaped(s.name) or (try c.similarFunction(s.name)) != null) return false;
    try c.unknownTypeCall(s.e, s.name, s.at, s.args);
    return true;
}

fn constant(c: *Checker, s: Shape) habits.Error!bool {
    if (!ast.isConstantName(s.name) or (try c.similarFunction(s.name)) != null) return false;
    const fix = if (floatConstantOf(s.name)) |k|
        try c.print("the constant is `{s}`, which is not called", .{k})
    else
        try c.print("a function is named in snake_case; declare one, as in `fn {s}(…) {{`", .{try ast.toSnakeCase(c.arena, s.name)});
    try c.report(s.missingAt(), "unknown-function", try s.missing(c), fix);
    return true;
}

/// The constant of `f64` that `name`, C's or Rust's name of a float constant, means, as
/// `f64.INF` for `INFINITY`; null for any other name.
pub fn floatConstantOf(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "NAN")) return "f64.NAN";
    if (std.mem.eql(u8, name, "INF") or std.mem.eql(u8, name, "INFINITY")) return "f64.INF";
    return null;
}

/// The operator of Rust's `a.wrapping_add(b)`, `wrapping_sub` or `wrapping_mul`, by the
/// function's name.
fn wrappingOp(name: []const u8) ?[]const u8 {
    const ops = [_]struct { []const u8, []const u8 }{ .{ "wrapping_add", "+%" }, .{ "wrapping_sub", "-%" }, .{ "wrapping_mul", "*%" } };
    for (ops) |o| if (std.mem.eql(u8, name, o[0])) return o[1];
    return null;
}

/// Rust's `a.wrapping_add(b)`: arithmetic that wraps is an operator.
fn wrapping(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    const call = e.kind.method_call;
    if (!t.isInt() or call.args.len != 1) return false;
    const sym = wrappingOp(call.name.text) orelse return false;
    try c.argAlone(call.args[0]);
    const message = try c.print("`{s}` is {f}, and only a struct has functions attached to it: arithmetic that wraps is written with the operator `{s}`", .{ try c.text(call.object), diag.an(try c.tn(t)), sym });
    try c.reportEdit(call.name.start, "no-function", message, .of(e, try c.print("{s} {s} {s}", .{ try c.defaultSide(call.object), sym, try c.defaultSide(call.args[0]) })));
    return true;
}

/// Rust's `checked_rem`, `checked_pow`, `saturating_add` and their kin (see `rustIntCall`).
fn rustInt(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    return t.isInt() and try c.rustIntCall(e, t);
}

//! The syntax tree of one file, as written. Offsets are byte offsets into the file's text.

const std = @import("std");
const fresh_stack = @import("host/fresh_stack.zig");
const diag = @import("diag.zig");
const lexer = @import("lexer.zig");

pub const File = struct {
    imports: []Import,
    /// Byte ranges of identifiers, including those of interpolations, when collecting body keys.
    identifiers: []const [2]u32 = &.{},
    /// The structs, enums, constants, functions and tests, in the order they are written.
    decls: []Decl,
    /// The offset of each `debug_print` statement, which a release build rejects.
    debug_prints: []const u32 = &.{},
    /// Whether a `c::` name is written, in a value or a type: an `import c` with none is
    /// unused.
    uses_c: bool = false,
    /// Whether a vector or a mask type is named, as `f32x8`: a build that names none
    /// reaches no `std::vectors`, the functions of those types.
    names_lanes: bool = false,
    /// Each name written before `::` that may name a module: what a build reaches of
    /// `std` (`driver/std_units.zig`, `StdUnits`).
    qualified: []const Qualified = &.{},
    /// Offsets where a bare, constant-shaped name was read as a type, for its rename.
    constant_shaped_types: []const u32 = &.{},
    /// `as` targets whose edit needs a type that supports conversion.
    cast_targets: []const Name = &.{},
    /// Each range read, and reported, as the one argument of Rust's `rng.gen_range(lo..hi)`
    /// or of a call in a pattern, as Rust's `Some(1..=5)`, a value the parser gives up on:
    /// the checker, which knows the types, may write the error's fix anew, or report the
    /// pattern its own way in place of the parser's error.
    range_draws: []RangeDraw = &.{},
    /// The error of each anonymous function written in another language's form, or with
    /// a type left out (see `Anon.reported`).
    anon_errors: []const *Anon.Reported = &.{},
    /// Each range read, and reported, as the one argument of Rust's `xs.drain(..n)`: on a
    /// list the checker writes the error anew.
    drain_ranges: []DrainRange = &.{},
    /// Each `x ** y`, reported, and read as a bad value: the checker, which knows the types,
    /// writes the error anew.
    powers: []Power = &.{},
    /// Each counter a fix of a loop declares from a literal with a type of its guess: the
    /// checker, which knows the type of the bound, writes that.
    counters: []Counter = &.{},
    /// The parser's errors for braced variant bindings in `if let` (see `Match.if_let`).
    if_lets: []const *Match.IfLet = &.{},
    /// The name of each top-level declaration that failed to parse, which the checker never
    /// sees: a use of the name has the declaration's error, and none of its own.
    erred: []const Name = &.{},
    /// Calls and function values for the reach of `std` (`std_reach.zig`, `written`).
    /// Supplied when making or reading a span index; otherwise reach walks the tree.
    name_uses: ?[]const NameUse = null,
    /// The package world's digests of `text` (`checker/world.zig`, `fileDigests`),
    /// when the span index supplies them. A pointer: trees are copied by value.
    digests: ?*const Digests = null,
};

/// A file's bytes outside its function and test bodies, and each function's or
/// test's own bytes, as package world keys hash them.
pub const Digests = struct {
    exterior: [16]u8,
    /// One per function and test, in the order they are written.
    bodies: []const [16]u8,
    /// The text they are of: a file rewritten since is hashed again.
    text: []const u8,
};

/// A call or function value of a name, in declaration `decl` of a file: `member` a selector,
/// `x.name(…)` or `T.name`; `bare` the name alone, `name(…)` or `name`; `path`
/// `prefix::name(…)` or `prefix::name`.
pub const NameUse = struct {
    decl: u32,
    kind: Kind,
    name: []const u8,
    prefix: []const u8 = "",

    pub const Kind = enum(u8) { member, bare, path };

    /// The use `e` is, without what it holds; null for an expression of another kind.
    pub fn of(e: *const Expr, decl: u32) ?NameUse {
        return switch (e.kind) {
            .method_call => |m| .{ .decl = decl, .kind = .member, .name = m.name.text },
            .field => |m| .{ .decl = decl, .kind = .member, .name = m.name.text },
            .call => |f| .{ .decl = decl, .kind = .bare, .name = f.callee.text },
            .name => |f| .{ .decl = decl, .kind = .bare, .name = f },
            .path_call => |f| .{ .decl = decl, .kind = .path, .name = f.name.text, .prefix = f.module.text },
            else => null,
        };
    }
};

/// The first part of a name written with `::`, as `serde` in `serde::Serializer` or
/// `std::http` in `std::http::Request` (a root type, `std::List`, has none), at `at`.
/// Code inside `${…}` counts; a string's text does not.
pub const Qualified = struct {
    at: u32,
    module: []const u8,
    /// A tentative dotted-type edit; `add_import` names the exact path it would import.
    repair: enum { none, separator, add_import } = .none,
};

/// A range, `lo..<hi` or `lo..=hi`, written as an argument, which reads as the value with an
/// error that starts at `at` (see `File.range_draws`).
pub const RangeDraw = struct {
    at: u32,
    lo: *Expr,
    hi: *Expr,
    inclusive: bool,
    /// The fix the checker wrote, which replaces the parser's.
    fix: ?[]const u8 = null,
    /// Whether the checker read it as the pattern it is and reported that: the parser's
    /// error is dropped.
    claimed: bool = false,
};

/// A range, `lo..<hi`, `lo..=hi`, `..hi`, `lo..` or `..`, the one argument of a call of
/// `drain`, read as a bad value with a range's error at `at`, its start (see
/// `File.drain_ranges`).
pub const DrainRange = struct {
    at: u32,
    lo: ?*Expr,
    hi: ?*Expr,
    inclusive: bool,
    /// The error the checker wrote, on a list, which replaces the parser's.
    written: ?struct { message: []const u8, fix: []const u8, edit: []const diag.Piece } = null,
};

/// `base ** exponent`, read as a bad value with the error at `at`, the `**` (see
/// `File.powers`).
pub const Power = struct {
    at: u32,
    base: *Expr,
    exponent: *Expr,
    /// The error the checker wrote, which replaces the parser's.
    written: ?struct { message: []const u8, fix: []const u8, edit: []const diag.Piece } = null,
};

/// The counter the fix of a removed loop header or of a range's `.step_by()` declares, as
/// `var i: usize = 0`, of the type `usize` (`isize` below zero) where it starts at a literal
/// and no type is written. The error is at `at`; the loop is read as an empty one at `loop`,
/// its `for`, where the checker writes the declaration of the type of `bound`, the value the
/// counter is compared with, as a range's counter has (see `File.counters`).
pub const Counter = struct {
    at: u32,
    loop: u32,
    bound: *Expr,
    start: *Expr,
    /// The declaration as the parser's fix writes it.
    init: []const u8,
    /// The one the checker wrote, which replaces it.
    written: ?[]const u8 = null,
    /// Whether `start` fits that type: else the fix keeps its words alone, as no edit can
    /// apply clean, and the start has its own error, as in a range.
    fits: bool = true,
};

/// The start of the error of `x ** y`, the parser's and the checker's.
pub const power_message = "there is no `**`, and no power operator";

pub const Decl = union(enum) {
    @"struct": Struct,
    @"enum": Enum,
    interface: Interface,
    alias: Alias,
    @"const": Const,
    func: Fn,
    @"test": Test,
    builtin: Builtin,
};

/// A `std`-only declaration of the interfaces a built-in type implements, as in
/// `builtin String implements std::Equality, serde::Serialize` (design/generics.md,
/// Interfaces and generics). Method declarations are separate.
pub const Builtin = struct {
    /// Offset of the word `builtin`.
    start: u32,
    public: bool = false,
    /// The type as written: `String`, a number type, `bool`, or `?T`, whose `T` is the
    /// line's one type parameter.
    name: Name,
    implements: []Path = &.{},
    conditions: []Condition = &.{},
};

/// `type Name = Existing`, at the top level of a file.
pub const Alias = struct {
    start: u32,
    public: bool = false,
    name: Name,
    target: Name,
};

/// `const name: Type = value`, at the top level of a file.
pub const Const = struct {
    /// Offset of the `const` keyword.
    start: u32,
    /// Written `pub`: other modules of the package see it.
    public: bool = false,
    /// Written `export`: the library's header defines it, under its name (design/c-abi.md,
    /// Being called from C). The offset of the word, or null.
    exported: ?u32 = null,
    name: Name,
    /// The parser has reported the line with the name it takes: a reserved word, or a
    /// top-level `let` or `var`, whose fix spells the constant's name; or a value it
    /// can't read, the line's one error.
    name_reported: bool = false,
    /// Written with no type, outside a `let` or `var` line the parser has reported: the
    /// checker reports it, with the type of the value.
    missing_type: bool = false,
    /// Null when it is left out (see `missing_type`).
    type_name: ?Name,
    value: *Expr,
};

/// `struct Name { field: Type, … }`. The parser reads an `implements` list, for its error.
pub const Struct = struct {
    /// Offset of the `struct` keyword.
    start: u32,
    /// Written `pub`: other modules of the package see it.
    public: bool = false,
    /// Written `export`: it has C's layout, and crosses to C by value (design/c-abi.md,
    /// Being called from C). The offset of the word, or null.
    exported: ?u32 = null,
    name: Name,
    /// The type parameters in `<>` after the name, as `A` and `B` in `struct Pair<A, B>`.
    params: []TypeParam = &.{},
    /// The interfaces after `implements`, in the order written.
    implements: []Path = &.{},
    /// The conditions after `if` on the interfaces of `implements`, as `T: std::Equality` in
    /// `implements std::Equality if T: std::Equality` (design/generics.md).
    conditions: []Condition = &.{},
    fields: []Field,
    /// Offset of the closing `}`.
    end: u32,
    /// The marks written before it, which only `std` writes.
    marks: []Mark = &.{},
};

/// A mark on the declaration after it. Packages can declare twins and mark C wrappers; `#must_use` and
/// `#used_up(finish, discard, what: "…")` are `std`'s own.
pub const Mark = struct {
    /// Offset of the `#`.
    start: u32,
    name: Name,
    /// What is between its parentheses, if it has them.
    args: []MarkArg = &.{},
    /// Written with parentheses, which hold `args`.
    parens: bool = false,
    /// `#key("…")`, above an enum with fields: what is in its parentheses.
    wire: ?WireMark = null,
    /// A `#key` whose parentheses had an error.
    wire_error: bool = false,

    pub fn cCall(m: Mark) ?CCallMark {
        if (!std.mem.eql(u8, m.name.text, "c") or m.args.len != 1) return null;
        return std.meta.stringToEnum(CCallMark, m.args[0].name.text);
    }
};

/// The marks on a wrapper that calls C (design/c-abi.md).
pub const CCallMark = enum {
    never_blocks,
    blocks,
    thread_bound,

    pub const choices = "`never_blocks`, `blocks` or `thread_bound`";
    pub const choose = "`#c(never_blocks)` if the C work is quick, bounded and never waits; `#c(blocks)` if it may wait or take long and can run on another thread; `#c(thread_bound)` if it may wait or take long and must stay on this thread, or if unsure";

    pub fn of(marks: []const Mark) ?CCallMark {
        var first: ?CCallMark = null;
        for (marks) |m| if (m.cCall()) |word| {
            if (first != null) return null;
            first = word;
        };
        return first;
    }
};

/// A name in a mark's parentheses, alone, or with a text after a `:`, as `what: "…"`.
pub const MarkArg = struct {
    name: Name,
    /// The text, its escapes read; null for a name alone.
    text: ?[]const u8 = null,
};

/// `enum Name { Variant, Other { field: Type, … }, … }`.
pub const Enum = struct {
    /// Offset of the `enum` keyword.
    start: u32,
    /// Written `pub`: other modules of the package see it, and its variants' fields.
    public: bool = false,
    name: Name,
    params: []TypeParam = &.{},
    implements: []Path = &.{},
    conditions: []Condition = &.{},
    variants: []Variant,
    /// Offset of the closing `}`.
    end: u32,
    /// `#key("…")` on the line before it: the key of its variant's tag, for an enum with
    /// fields.
    key: ?WireMark = null,
    /// A mark above it had an error, so its absence has none.
    marked: bool = false,
};

/// A mark of the walk between a value and a data format (design/encoding.md), from which the
/// compiler writes a type's `serialize` and `deserialize`: `#key("…")` or `#key("…",
/// omit_null)` after a field, `#value("…")` after a variant's name, `#key("…")` above an enum
/// with fields.
pub const WireMark = struct {
    /// Offset of the `#`.
    start: u32,
    /// Offset just past its `)`.
    end: u32,
    /// The key or the value, its escapes read.
    text: []const u8,
    /// The literal as written, quotes included: `"customerName"`.
    literal: []const u8 = "",
    /// `omit_null` after the text: a null is left out.
    omit_null: bool = false,
    /// Offset of `omit_null`.
    omit_at: u32 = 0,
};

/// `interface Name extends A, B { fn (w: mut Self)->write(…) … }`: the signatures of its
/// functions, each declared on a value of `Self`, with no body.
pub const Interface = struct {
    /// Offset of the `interface` keyword.
    start: u32,
    /// Written `pub`: other modules of the package see it.
    public: bool = false,
    name: Name,
    /// The interfaces after `extends`, in the order written.
    extends: []Path = &.{},
    /// Each function's `body` is empty, and its `end` is where its line ends.
    fns: []Fn,
    /// Offset of the closing `}`.
    end: u32,
};

/// A type parameter, as `T` in `fn max<T>(…)`, with the interfaces after it that constrain
/// it, as `std::Order` and `std::Hash` in `T: std::Order & std::Hash`.
pub const TypeParam = struct {
    name: Name,
    constraints: []Path = &.{},
};

/// One type parameter's part of a condition on a type's line, `T: A & B` in `implements I if
/// T: A & B && U: C`: the type implements `implements[on]` for the instances whose type
/// argument for `T` implements `A` and `B` (and, by the next part, whose `U` implements `C`).
pub const Condition = struct {
    /// The index in `implements` of the interface it follows.
    on: u32,
    /// The type parameter and the interfaces it must implement.
    param: TypeParam,
    /// Where the part starts: its `if`, or the `&&` before it; and the end of its last
    /// interface. A fix that removes the part removes the bytes from the end of what is
    /// before it (the interface, or the part before) to `end`.
    start: u32,
    end: u32,
    /// The end of what is before the part: the interface `implements[on]`, or the part before.
    after: u32,
};

/// A variant of an enum, with its fields, declared as a struct's are. A variant without
/// fields is written without braces, so it has none here.
pub const Variant = struct {
    name: Name,
    fields: []Field = &.{},
    /// `#value("…")` after its name.
    value: ?WireMark = null,
    /// A mark after its name had an error, so its absence has none.
    marked: bool = false,
    /// Written as a tuple variant, `Move(i32, i32)`, an error read as named fields in the
    /// order of the types: a call `Move(1, 2)` gives them in that order.
    tuple: bool = false,
};

/// A name with its module, as `std::Order`, or a name alone.
pub const Path = struct {
    /// Offset of the first segment.
    start: u32,
    /// The text with the segments joined by `::`, whatever the spaces between them.
    text: []const u8,
    /// The number of segments.
    segments: u32,
};

pub const Field = struct {
    name: Name,
    /// Written `pub`: seen wherever its struct is. A variant's fields never are.
    public: bool = false,
    type_name: Name,
    default: ?*Expr = null,
    /// Written `indirect`: the value is held elsewhere, on the heap. Also set for a
    /// pointer, a reference or a box written in its place, which has had its error.
    indirect: bool = false,
    /// Offset of the parser error for an optional `indirect` field.
    optional_indirect: ?u32 = null,
    /// `#key("…")` after it.
    key: ?WireMark = null,
    /// A mark after it had an error, so its absence has none.
    marked: bool = false,
    /// Offset just past its type, or its default: where a mark after it goes.
    mark_at: u32 = 0,
};

/// Whether another module can reach a function given its `pub` and the visibility of the
/// type it is reached through. A free function or a built-in attachment has no private type.
pub fn functionIsPublic(written_pub: bool, attachment_visible: bool) bool {
    return written_pub and attachment_visible;
}

/// The declared type name before the generic parameters of an attachment.
pub fn attachmentBase(owner: []const u8) []const u8 {
    return owner[0 .. std.mem.indexOfScalar(u8, owner, '<') orelse owner.len];
}

/// `text`, a type as written, without the constraints in its type arguments: `List<T>` for
/// `List<T: std::Order>`.
pub fn withoutTypeConstraints(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, text, ": ") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var k: usize = 0;
    while (k < text.len) {
        if (std.mem.startsWith(u8, text[k..], ": ")) {
            while (k < text.len and text[k] != ',' and text[k] != '>') k += 1;
            continue;
        }
        try out.append(arena, text[k]);
        k += 1;
    }
    return out.items;
}

/// A symbol a function can declare. Unary and binary `-` have separate keys.
pub const Operator = enum {
    neg,
    add,
    sub,
    mul,
    div,
    eq,
    lt,

    pub fn isComparison(op: Operator) bool {
        return op == .eq or op == .lt;
    }

    pub const Comparison = struct { base: Operator, reversed: bool = false, negate: bool = false };

    /// A declared comparison's interpretation, after both operands are evaluated.
    pub fn comparison(op: BinOp) ?Comparison {
        return switch (op) {
            .eq => .{ .base = .eq },
            .ne => .{ .base = .eq, .negate = true },
            .lt => .{ .base = .lt },
            .le => .{ .base = .lt, .reversed = true, .negate = true },
            .gt => .{ .base = .lt, .reversed = true },
            .ge => .{ .base = .lt, .negate = true },
            else => null,
        };
    }

    pub fn fromBinary(op: BinOp) ?Operator {
        return switch (op) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .eq => .eq,
            .lt => .lt,
            else => null,
        };
    }

    pub fn binary(op: Operator) ?BinOp {
        return switch (op) {
            .neg => null,
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            .div => .div,
            .eq => .eq,
            .lt => .lt,
        };
    }

    pub fn token(op: Operator) lexer.Tag {
        return if (op.binary()) |b| b.syntax().tokens[0] else .minus;
    }

    pub fn symbol(op: Operator) []const u8 {
        return if (op.binary()) |b| b.symbol() else "-";
    }
};

pub const Fn = struct {
    /// Offset of the `fn` keyword.
    start: u32,
    /// Written `pub`; an attachment also needs a visible type.
    public: bool = false,
    /// Written `export`: C can call it too, by its name (design/c-abi.md, Being called from
    /// C). The offset of the word, or null.
    exported: ?u32 = null,
    /// The type a function is attached to: `Point` in `fn Point.new()`, and in
    /// `fn (p: Point).len()`, where it is the type of the value. A generic type is written
    /// with its type parameters, as `Pair<A, B>` in `fn Pair<A, B>.new()`.
    owner: ?Name = null,
    /// Declared on a value, as in `fn (p: Point).len()`. The value is the first parameter.
    on_value: bool = false,
    /// Written `iterator` in place of `fn` (design/control-flow.md, Loops over items): `ret`
    /// is the type of each item its `yield`s give a `for` loop, and the body may `yield`.
    iterator: bool = false,
    /// The offset of the `.` or `->` between the value and the name, for a function
    /// declared on a value, and whether it is `->`, as in `fn (p: mut Point)->move_by()`.
    sep_start: u32 = 0,
    arrow: bool = false,
    operator: ?Operator = null,
    name: Name,
    /// The type parameters in `<>` after the function's name, as `T` in `fn max<T>(…)`.
    type_params: []TypeParam = &.{},
    params: []Param,
    /// Absent when the function returns nothing.
    ret: ?Name,
    /// The parameter `in` names after the return type, as `s` in
    /// `fn (s: String).trim() String in s`: the result is a view that lies in it.
    view: ?Name = null,
    /// `mut` on the result's type, `fn (m: mut Tree)->at(k: K) mut V in m`: the result is a
    /// place in the parameter `in` names, which the caller may change (design/memory.md,
    /// Names for places). `ret` is the place's type, or for `?mut V` the optional of it.
    place: ?Place = null,
    body: []Stmt,
    body_incomplete: bool = false,
    /// A body left unread, `body` empty until a check needs it
    /// (`parser.pendingBody`): shared by every copy of the declaration, as a twin's.
    pending: ?*Pending = null,
    /// The opening `{` of a written body.
    open: u32 = 0,
    /// The closing `}`, or the end of a bodyless header kept to diagnose it.
    end: u32,
    bodyless: bool = false,
    /// Only in the checker's copy, immediately after the marked declaration.
    synthetic_twin: bool = false,
    /// The marks written before it.
    marks: []Mark = &.{},
    /// Declared inside a body, which the parser reports, and read as declared at the top
    /// level with the type parameters of the functions around it: the checks of a
    /// declaration's own type parameters don't judge them, and the checker writes the fix
    /// anew when its header names one (see `checker.localFunction`).
    local: ?Hoisted = null,

    /// `fn Self.new()`: in an interface, a function it requires of the type itself.
    pub fn onSelf(f: Fn) bool {
        return !f.on_value and f.owner != null and std.mem.eql(u8, f.owner.?.text, "Self");
    }

    pub fn alsoMut(f: Fn) ?Mark {
        for (f.marks) |m| if (std.mem.eql(u8, m.name.text, "also_mut")) return m;
        return null;
    }

    /// Whether `std` marks this function `#compiler`: a bodyless stub documenting a
    /// compiler-provided operation, ignored by the checker and `std_reach`.
    pub fn isCompiler(f: Fn) bool {
        for (f.marks) |m| if (std.mem.eql(u8, m.name.text, "compiler")) return true;
        return false;
    }

    /// The writable signature, from the header as written (not a type argument).
    pub fn writableHeader(f: Fn) ?FnHeader {
        if (!f.on_value or f.arrow or f.params[0].mode != null or f.place != null or f.bodyless) return null;
        const r = f.ret orelse return null;
        const v = f.view orelse return null;
        if (!std.mem.eql(u8, v.text, f.params[0].name.text)) return null;
        var h = FnHeader.of(f);
        h.value.?.mode = .{ .start = f.params[0].name.start, .kind = .mut };
        h.place = .{ .start = r.start, .maybe = std.mem.startsWith(u8, r.text, "?") };
        return h;
    }

    /// Where a body left unread is (`pending`), what its file imports, as the parser read
    /// them before it, and the body once read.
    pub const Pending = struct {
        /// The offset of the `{`; the `}` is at `end`.
        open: u32,
        kind: enum { function, place, iterator, test_block },
        imports: []const Import,
        read: ?Block = null,
    };

    pub const Hoisted = struct {
        /// The start of the top-level function it is in, whose type parameters it reads;
        /// null in a `test` block.
        around: ?u32,
        /// How many of `type_params`, first, are those of the functions declared inside the
        /// body around it, as written there.
        inherited: u32,
    };
};

/// Where `mut` stands on a place's type: before it, `mut V` (`mut ?V` too), or after one
/// `?`, `?mut V`, a place that may be absent. `start` is the offset of `mut`.
pub const Place = struct {
    start: u32,
    maybe: bool = false,
};

pub const Param = struct {
    name: Name,
    mode: ?Mode,
    type_name: Name,

    /// As written in a fix: `k: i32`, or `xs: mut List`.
    pub fn format(p: Param, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const mode = if (p.mode) |m| if (m.kind == .mut) "mut " else "own " else "";
        try w.print("{s}: {s}{s}", .{ p.name.text, mode, p.type_name.text });
    }

    pub fn isMut(p: Param) bool {
        return if (p.mode) |m| m.kind == .mut else false;
    }
};

/// A function's header as a fix writes it, as in `fn (p: Point).scaled(k: i32) Point`.
pub const FnHeader = struct {
    /// The type before the dot, for a function declared on the type: `fn Point.new(…)`.
    owner: ?[]const u8 = null,
    /// The value before the dot, for a function declared on a value: `fn (p: Point).len()`.
    value: ?Param = null,
    operator: ?Operator = null,
    name: []const u8,
    /// The type parameters after the name, as `T` in `fn max<T>(…)`.
    type_params: []const TypeParam = &.{},
    params: []const Param,
    ret: ?[]const u8,
    /// The parameter a returned view lies in, written ` in s` after the return type.
    view: ?[]const u8 = null,
    /// `mut` on the result's type (see `Fn.place`): `ret` is written after `mut `, or for
    /// `maybe` after `?mut `, with its first `?` left out.
    place: ?Place = null,
    /// Writes `(…)` for parameters there are, in place of the parameters.
    elide: bool = false,
    /// Declares an iterator, `iterator …`, in place of `fn …`.
    iterator: bool = false,

    /// The header of `f` as it is declared.
    pub fn of(f: Fn) FnHeader {
        return .{
            .owner = if (f.on_value) null else if (f.owner) |o| o.text else null,
            .value = if (f.on_value) f.params[0] else null,
            .name = f.name.text,
            .operator = f.operator,
            .type_params = f.type_params,
            .params = if (f.on_value) f.params[1..] else f.params,
            .ret = if (f.ret) |r| r.text else null,
            .view = if (f.view) |v| v.text else null,
            .place = f.place,
            .iterator = f.iterator,
        };
    }

    pub fn format(h: FnHeader, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(if (h.iterator) "iterator " else "fn ");
        if (h.operator) |op| {
            if (op.binary() != null) {
                try w.print("({f}) {s} ({f})", .{ h.params[0], op.symbol(), h.params[1] });
            } else try w.print("-({f})", .{h.params[0]});
        } else try h.formatNamed(w);
        if (h.ret) |r| {
            if (h.place) |pl| {
                if (pl.maybe) try w.print(" ?mut {s}", .{if (r.len > 0 and r[0] == '?') r[1..] else r}) else try w.print(" mut {s}", .{r});
            } else try w.print(" {s}", .{r});
            if (h.view) |v| try w.print(" in {s}", .{v});
        }
    }

    fn formatNamed(h: FnHeader, w: *std.Io.Writer) std.Io.Writer.Error!void {
        // A function declared on a `mut` value writes the arrow, as its call does.
        if (h.value) |v| try w.print("({f}){s}", .{ v, if (v.isMut()) "->" else "." }) else if (h.owner) |o| try w.print("{s}.", .{o});
        try w.writeAll(h.name);
        for (h.type_params, 0..) |t, k| {
            try w.print("{s}{s}", .{ if (k == 0) "<" else ", ", t.name.text });
            for (t.constraints, 0..) |c, i| try w.print("{s}{s}", .{ if (i == 0) ": " else " & ", c.text });
        }
        if (h.type_params.len > 0) try w.writeByte('>');
        try w.writeByte('(');
        if (h.elide) {
            if (h.params.len > 0) try w.writeAll("…");
        } else for (h.params, 0..) |p, k| try w.print("{s}{f}", .{ if (k > 0) ", " else "", p });
        try w.writeByte(')');
    }
};

/// `own` or `mut` before a parameter's type.
pub const Mode = struct {
    kind: enum { own, mut },
    start: u32,
};

pub const Import = struct {
    /// Offset of the first segment of the path.
    start: u32,
    /// The path's text as written, such as `std::testing`.
    path: []const u8,
    /// The last segment.
    last: []const u8,
    /// The name after `as`, which the import binds in place of the last segment.
    alias: ?Name = null,

    /// The name a call writes before `::`: the alias, else the last segment.
    pub fn binds(i: Import) []const u8 {
        return if (i.alias) |a| a.text else i.last;
    }
};

pub const Test = struct {
    marks: []Mark = &.{},
    /// Offset of the `test` keyword.
    start: u32,
    /// The name, without its quotes.
    name: []const u8,
    name_start: u32,
    /// The parameters after the name, as `(io: std::Io)`, which the test runner passes.
    params: []Param = &.{},
    /// `panics "…"` after the parameters: the test passes only if it ends in a panic whose
    /// message starts with `text`, the string's escapes read (design/tooling.md, Tests);
    /// `written` is the string as written, quotes included, which a failure's report shows.
    panics: ?struct { text: []const u8, written: []const u8 } = null,
    body: []Stmt,
    body_incomplete: bool = false,
    pending: ?*Fn.Pending = null,
    /// Offsets of the opening `{` and closing `}`.
    open: u32 = 0,
    end: u32,
};

/// Whether a name follows the rule for types and variants: capitalised, never two capitals
/// in a row, and no `_`, as in `HttpClient`.
pub fn isTypeName(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isUpper(name[0])) return false;
    for (name[1..], 0..) |c, i| {
        if (c == '_' or (std.ascii.isUpper(c) and std.ascii.isUpper(name[i]))) return false;
    }
    return true;
}

/// The form of a name that follows the rule for types: `HTTPClient` and `http_client` are
/// `HttpClient`.
pub fn toTypeName(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const snake = try toSnakeCase(arena, name);
    var out: std.ArrayList(u8) = .empty;
    var word_start = true;
    for (snake) |c| {
        if (c == '_') {
            word_start = true;
            continue;
        }
        // A word of one letter, as `G` of `GHolder`, leaves the next word's first lowercase:
        // two capitals in a row break the rule.
        const after_capital = out.items.len > 0 and std.ascii.isUpper(out.items[out.items.len - 1]);
        try out.append(arena, if (word_start and !after_capital) std.ascii.toUpper(c) else c);
        word_start = false;
    }
    return out.items;
}

/// Whether a name follows the rule for declared constants, `SCREAMING_SNAKE_CASE`: a capital
/// first, then capitals, digits and `_`, with two capitals in a row or a `_`, as `MAX` and
/// `MAX_CONNS` (design/modules.md). So no constant's name is shaped as a type's, as `T` and
/// `V2` are, and `<` after a name is decided by its spelling alone.
pub fn isConstantName(name: []const u8) bool {
    if (name.len < 2 or !std.ascii.isUpper(name[0])) return false;
    var marked = false;
    for (name[1..], 0..) |c, i| {
        if (std.ascii.isLower(c)) return false;
        if (c == '_' or (std.ascii.isUpper(c) and std.ascii.isUpper(name[i]))) marked = true;
    }
    return marked;
}

/// Whether a name is spelled as a type's or a variant's: capitalised, and not a constant's.
/// After it, `<` starts type arguments and `{` may start a literal; after any other name,
/// `<` is less-than.
pub fn isTypeShaped(name: []const u8) bool {
    return name.len > 0 and std.ascii.isUpper(name[0]) and !isConstantName(name);
}

/// The `SCREAMING_SNAKE_CASE` form of a name: `max_conns` and `maxConns` are `MAX_CONNS`.
/// It may still be shaped as a type's: `t` is `T`.
pub fn toConstantName(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    const snake = try toSnakeCase(arena, std.mem.trimStart(u8, name, "_"));
    return std.ascii.allocUpperString(arena, snake);
}

/// Whether a name follows the rule for functions, parameters and locals: lowercase
/// `snake_case`, as in `[a-z_][a-z0-9_]*`. The lexer gives only ASCII letters, digits
/// and `_`, and never a digit first, so only a capital letter breaks it.
pub fn isSnakeCase(name: []const u8) bool {
    for (name) |c| {
        if (c >= 'A' and c <= 'Z') return false;
    }
    return true;
}

/// The lowercase `snake_case` form of a name: `fooBar` and `FooBar` are `foo_bar`. A run of
/// capitals is one word, its last capital starting the next word when lowercase follows
/// (`HTTPServer` is `http_server`), except a plural's lone `s` (`parseURLs` is `parse_urls`);
/// an `As` before a word is the word (`IPAsText` is `ip_as_text`), plurals in `A` being rare.
pub fn toSnakeCase(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (name, 0..) |c, i| {
        if (std.ascii.isUpper(c)) {
            const prev: u8 = if (i > 0) name[i - 1] else '_';
            const next: u8 = if (i + 1 < name.len) name[i + 1] else '_';
            const after: u8 = if (i + 2 < name.len) name[i + 2] else '_';
            const plural = next == 's' and !std.ascii.isLower(after) and !(c == 'A' and std.ascii.isUpper(after));
            const word_start = std.ascii.isLower(prev) or std.ascii.isDigit(prev) or
                (std.ascii.isUpper(prev) and std.ascii.isLower(next) and !plural);
            if (word_start) try out.append(arena, '_');
            try out.append(arena, std.ascii.toLower(c));
        } else {
            try out.append(arena, c);
        }
    }
    return out.items;
}

/// Whether `word` is a name of its own in `text`.
pub fn hasWord(text: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, " \t\n()[]{}<>,.:;!?=+-*/%&|^~\"'@");
    while (it.next()) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

/// The word a value of the named type written `text` goes by, as a fix names a local or a
/// function: `instant` of `std::Instant`, `?Instant` or `Instant!IoError`. Null for any
/// other type: a number, a slice, a container, an instance.
pub fn typeWord(arena: std.mem.Allocator, text: []const u8) !?[]const u8 {
    var t = std.mem.trimStart(u8, text, "?");
    if (std.mem.indexOfScalar(u8, t, '!')) |k| t = t[0..k];
    if (std.mem.lastIndexOf(u8, t, "::")) |k| t = t[k + 2 ..];
    if (t.len == 0 or !std.ascii.isUpper(t[0])) return null;
    for (t) |ch| if (!std.ascii.isAlphanumeric(ch)) return null;
    return try toSnakeCase(arena, t);
}

test typeWord {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("instant", (try typeWord(a, "std::Instant")).?);
    try std.testing.expectEqualStrings("http_client", (try typeWord(a, "?HTTPClient!IoError")).?);
    try std.testing.expect(try typeWord(a, "List<u32>") == null);
    try std.testing.expect(try typeWord(a, "u64") == null);
}

/// The fix of the error `pack` at a call: `...args`, and a call that passes a callback its
/// arguments beside it: suggest a closure, a loop or a `spawn` instead.
pub const pack_fix = "pass the callback alone, an anonymous function that reads what it needs, as `fn(x: u32) { f(x, n) }`; or write a `for` loop in place; a call that runs on another task is a `spawn` line, `spawn f(args)`, in a `taskgroup (io) { … }` block";

/// The second half of the fix of an `async`, an `await` or a `.then`: how calls run at once
/// (design/concurrency.md). The example spawns `e`, written `text`, when it is a call, and
/// `f(x)` otherwise: only a call can be spawned.
pub fn atOnceFix(arena: std.mem.Allocator, e: ?*const Expr, text: []const u8) ![]const u8 {
    const call = if (e != null and (e.?.kind == .call or e.?.kind == .method_call)) text else "f(x)";
    return std.fmt.allocPrint(arena, "to run calls at once, spawn each in a block whose `}}` waits for them, as `taskgroup (io) {{ a = spawn {s} }}`, with `a` declared above it", .{call});
}

/// An error's words: what it says, and its fix.
pub const Words = struct { message: []const u8, fix: []const u8 };

/// The message of `word`, another language's `await`, `.await` or `.then`, on `x`, written
/// `x`: `x` is the result. The parser reports `await f(x)`, the checker the others, on a
/// value whose type has no member of the name (design/concurrency.md).
pub fn noAwaitMessage(arena: std.mem.Allocator, word: []const u8, x: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "there is no `{s}`: code is written in plain blocking style, and a call returns when its result is ready, so `{s}` is the result", .{ word, x });
}

/// The error of `x.spawn` with nothing to run, `sep` the `.` or `->` before `spawn`, as
/// Rust's `command.spawn()`: a program beside this one, or a task.
pub fn noSpawn(arena: std.mem.Allocator, sep: []const u8, x: []const u8) !Words {
    return .{
        .message = try std.fmt.allocPrint(arena, "there is no `{s}spawn`: a program is started beside this one by `process::Child.open`, and a task by `spawn` before its call, written whole, inside a `taskgroup` block", .{sep}),
        .fix = try std.fmt.allocPrint(arena, "for a program, `process::Child.open({s}, stdin, stdout, stderr, io)`, or `{s}.run(process::Stdin.Empty, io)` to wait for its end; for a task, `spawn f(x)` inside `taskgroup (io) {{ … }}`", .{ x, x }),
    };
}

/// The error of `m.lock` or `m.lock()`, `sep` the `.` or `->` before `lock`, a guard Rust's
/// and C++'s locks give; `into` names the local a `let` or a `var` binds it to, if any.
pub fn noLock(arena: std.mem.Allocator, sep: []const u8, m: []const u8, into: ?[]const u8) !Words {
    return .{
        .message = try std.fmt.allocPrint(arena, "there is no `{s}lock()`: the data of a mutex is reached by the `lock` statement, and there is no guard to unlock", .{sep}),
        .fix = if (into) |g|
            try std.fmt.allocPrint(arena, "write `lock {s} {{` to read, or `lock mut {s} {{` to change, around the lines that use `{s}`, which use `{s}` in its place: inside the block `{s}` is the data, and it unlocks as the block ends", .{ m, m, g, m, m })
        else
            try std.fmt.allocPrint(arena, "write `lock {s} {{ … }}` to read, or `lock mut {s} {{ … }}` to change: inside the block `{s}` is the data, and it unlocks as the block ends", .{ m, m, m }),
    };
}

/// The fix of the error `pack` in a declaration, at `<...Args>` and at `...Args` where
/// `Args` names no type: a function takes the callback alone.
pub const pack_take_fix = "take the callback alone, as `f: fn(u32)`, and the caller passes an anonymous function that reads what it needs, as `fn(x: u32) { g(x, n) }`; or write a `for` loop in place; a call that runs on another task is a `spawn` line, `spawn f(args)`, in a `taskgroup (io) { … }` block";

/// The capability word a name is reserved for: `io` or `cpu`, when
/// the name is the word alone or the word followed by `_` and a suffix, as in `io_backup`.
pub fn capabilityWord(name: []const u8) ?[]const u8 {
    for ([_][]const u8{ "io", "cpu" }) |cap| {
        if (std.mem.startsWith(u8, name, cap) and (name.len == cap.len or name[cap.len] == '_')) return cap;
    }
    return null;
}

test "names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(isSnakeCase("foo_bar2"));
    try std.testing.expect(!isSnakeCase("fooBar"));
    for ([_][2][]const u8{
        .{ "fooBar", "foo_bar" },         .{ "FooBar", "foo_bar" },                .{ "foo_bar", "foo_bar" },
        .{ "HTTPClient", "http_client" }, .{ "HTTPServer", "http_server" },        .{ "getID", "get_id" },
        .{ "URLs", "urls" },              .{ "parseURLs", "parse_urls" },          .{ "IDsByName", "ids_by_name" },
        .{ "URLs2", "urls2" },            .{ "getIDs_x", "get_ids_x" },            .{ "HTTPSet", "http_set" },
        .{ "HTTPSConn", "https_conn" },   .{ "AsBytes", "as_bytes" },              .{ "IPAsText", "ip_as_text" },
        .{ "UTF8String", "utf8_string" }, .{ "parseU32Value", "parse_u32_value" }, .{ "X", "x" },
        .{ "ABC", "abc" },
    }) |case| try std.testing.expectEqualStrings(case[1], try toSnakeCase(a, case[0]));
    try std.testing.expectEqualStrings("Urls", try toTypeName(a, "URLs"));
    for ([_][]const u8{ "MAX", "MAX_CONNS", "U32_MAX", "A_1", "V2_X", "NAN" }) |n| try std.testing.expect(isConstantName(n));
    for ([_][]const u8{ "T", "V2", "X1Y", "Max", "max", "MAX_conns", "_MAX" }) |n| try std.testing.expect(!isConstantName(n));
    try std.testing.expect(isTypeShaped("V2") and isTypeShaped("HTTPClient") and !isTypeShaped("MAX") and !isTypeShaped("max"));
    try std.testing.expectEqualStrings("MAX_CONNS", try toConstantName(a, "maxConns"));
    try std.testing.expectEqualStrings("MAX_CONNS", try toConstantName(a, "max_conns"));
    try std.testing.expectEqualStrings("V2", try toConstantName(a, "v2"));
    try std.testing.expectEqualStrings("io", capabilityWord("io").?);
    try std.testing.expectEqualStrings("io", capabilityWord("io_backup").?);
    try std.testing.expectEqualStrings("cpu", capabilityWord("cpu_").?);
    try std.testing.expect(capabilityWord("sys") == null);
    try std.testing.expect(capabilityWord("iota") == null);
    try std.testing.expect(capabilityWord("my_io") == null);
    try std.testing.expect(isTypeName("HttpClient"));
    try std.testing.expect(isTypeName("P"));
    try std.testing.expect(!isTypeName("HTTPClient"));
    try std.testing.expect(!isTypeName("point"));
    try std.testing.expect(!isTypeName("Http_Client"));
    try std.testing.expectEqualStrings("HttpClient", try toTypeName(a, "HTTPClient"));
    try std.testing.expectEqualStrings("HttpClient", try toTypeName(a, "Http_Client"));
    try std.testing.expectEqualStrings("PointCloud", try toTypeName(a, "point_cloud"));
    try std.testing.expectEqualStrings("Point", try toTypeName(a, "point"));
}

test "a function's header" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = struct {
        fn f(text: []const u8) Name {
            return .{ .text = text, .start = 0 };
        }
    }.f;
    var params = [_]Param{
        .{ .name = n("p"), .mode = null, .type_name = n("Point") },
        .{ .name = n("k"), .mode = .{ .kind = .mut, .start = 0 }, .type_name = n("i32") },
    };
    const f: Fn = .{ .start = 0, .owner = n("Point"), .on_value = true, .name = n("scaled"), .params = &params, .ret = n("Point"), .body = &.{}, .end = 0 };
    try std.testing.expectEqualStrings("fn (p: Point).scaled(k: mut i32) Point", try std.fmt.allocPrint(a, "{f}", .{FnHeader.of(f)}));
    var on_mut = params;
    on_mut[0].mode = .{ .kind = .mut, .start = 0 };
    var moved = f;
    moved.params = &on_mut;
    moved.ret = null;
    try std.testing.expectEqualStrings("fn (p: mut Point)->scaled(k: mut i32)", try std.fmt.allocPrint(a, "{f}", .{FnHeader.of(moved)}));
    var on_type = f;
    on_type.on_value = false;
    try std.testing.expectEqualStrings("fn Point.scaled(p: Point, k: mut i32) Point", try std.fmt.allocPrint(a, "{f}", .{FnHeader.of(on_type)}));
    var elided = FnHeader.of(f);
    elided.elide = true;
    elided.ret = null;
    try std.testing.expectEqualStrings("fn (p: Point).scaled(…)", try std.fmt.allocPrint(a, "{f}", .{elided}));
    // A view's `in` follows the return type, and goes with it.
    var viewed = f;
    viewed.view = n("p");
    try std.testing.expectEqualStrings("fn (p: Point).scaled(k: mut i32) Point in p", try std.fmt.allocPrint(a, "{f}", .{FnHeader.of(viewed)}));
    var no_ret = FnHeader.of(viewed);
    no_ret.ret = null;
    try std.testing.expectEqualStrings("fn (p: Point).scaled(k: mut i32)", try std.fmt.allocPrint(a, "{f}", .{no_ret}));
}

pub const Stmt = union(enum) {
    local: Local,
    assign: Assign,
    ret: Return,
    /// `yield v`, in an iterator's body: the loop's body runs once with `v`.
    yield: Yield,
    expr: *Expr,
    @"for": For,
    /// The offset of the `break` or `continue`.
    @"break": u32,
    @"continue": u32,
    panic: Panic,
    debug_print: DebugPrint,
    /// `unsafe { … }`, read for its error: the word is reserved, and its block no part of
    /// the language.
    unsafe: Unsafe,
    /// `taskgroup (cap) { … }`, a block whose tasks end before its `}`.
    taskgroup: TaskGroup,
    /// `lock m { … }` or `lock mut m { … }`, the block in which `m` is the data of the
    /// mutex `m`.
    lock: Lock,
    /// `hold try X { … }`, the block that holds a value only for its drop.
    hold: Hold,

    /// Whether this statement may be the only statement on an arm's line.
    pub fn inlineInArm(s: Stmt) bool {
        return switch (s) {
            .assign, .ret, .@"break", .@"continue", .panic, .debug_print => true,
            .expr => |e| switch (e.stripParens().kind) {
                .@"if", .match => false,
                else => true, // Non-call expression statements are rejected by the checker.
            },
            else => false,
        };
    }
};

/// `hold value { … }` (design/memory.md, Ownership and drops) keeps an unnamed value
/// for its drop on exit. The value may start with `try`.
pub const Hold = struct {
    /// Offset of the `hold`.
    start: u32,
    value: *Expr,
    body: Block,
};

/// `lock mutex { … }` or `lock mut mutex { … }` (design/concurrency.md, Mutexes): whether
/// the block may change the data, the mutex as written, a place that is the data inside the
/// block, and the block.
pub const Lock = struct {
    /// Offset of the `lock`.
    start: u32,
    /// The offset of the `mut` of `lock mut m`.
    mut: ?u32 = null,
    mutex: *Expr,
    body: Block,
};

/// `taskgroup (cap, limit: n) { … }` (design/concurrency.md, Task blocks). `old` keeps
/// the name in the rejected `group name(cap) T!E {` syntax so the checker can also
/// diagnose `name.wait_all(cap)` and suggest a fix.
pub const TaskGroup = struct {
    /// Offset of the `taskgroup`, or of the word written in its place (`taskgroup`,
    /// `concurrently`, `group`).
    start: u32,
    cap: *Expr,
    limit: ?*Expr = null,
    body: Block,
    old: ?Name = null,
};

/// `unsafe { … }`, read for its error.
pub const Unsafe = struct {
    /// Offset of the `unsafe`.
    start: u32,
    body: Block,
};

/// `panic("reason")`, which stops the program.
pub const Panic = struct {
    /// Offset of the `panic`.
    start: u32,
    /// The bytes of the reason, its escapes read. Null when the parser has reported it,
    /// or when the reason interpolates.
    reason: ?[]const u8,
    /// A reason that interpolates, as `"n is ${n}"`: an `interp` expression.
    interp: ?*Expr = null,
};

/// `debug_print(value)`, which writes the value to standard error in a development build.
pub const DebugPrint = struct {
    /// Offset of the `debug_print`.
    start: u32,
    value: *Expr,
    /// Offset just past the `)`.
    end: u32,
};

/// A loop with a condition, a range, a run, or no header at all.
/// `for let x = value { … }` is the endless loop it
/// means, read as written out: its body starts with `let x = value` (see `Local.pull`)
/// and `if x == null { break }`, the parser's, then the body as written (see `pull`).
pub const For = struct {
    /// Offset of the `for`.
    start: u32,
    header: Header,
    body: Block,
    /// Whether a written `break` of its own leaves it. Excludes the implicit null test
    /// of `for let` and breaks that belong to nested loops.
    has_break: bool,

    /// The `let` of `for let x = value { … }`, the body's first statement; null for any
    /// other loop. The body as written follows the null test after it.
    pub fn pull(f: For) ?Local {
        if (f.header != .endless or f.body.stmts.len < 2) return null;
        const s = f.body.stmts[0];
        return if (s == .local and s.local.pull) s.local else null;
    }

    pub const Header = union(enum) {
        endless,
        cond: *Expr,
        range: Range,
        each: Each,
    };

    /// `for item in items`, or `for item in mut items`: each item of a collection in
    /// turn; `for i, item in items` names its position too, an index or a key, first. An
    /// item or a position of `_` binds nothing.
    pub const Each = struct {
        item: Name,
        position: ?Name = null,
        /// The offset of the `mut` of `for item in mut items`; or of one before a name,
        /// Rust's `for mut item in items`, which the parser has reported.
        mut: ?u32 = null,
        items: *Expr,
        /// The offset of the `range` of Go's `for i, x := range xs`, `for x := range xs` or
        /// `for range xs`, read as `for i, x in xs`, `for x in xs` or `for _ in xs` (with an
        /// `item` of `_` at the `range`), which the checker reports: what a single name
        /// means, the index or the item, depends on the type of `items`.
        go_range: ?u32 = null,
    };

    /// `for counter in start..<end` or `start..=end`. A counter of `_` binds nothing.
    pub const Range = struct {
        counter: Name,
        start: *Expr,
        end: *Expr,
        inclusive: bool,
        reversed: bool = false,
        /// Offset of the `..<` or `..=`.
        op_start: u32,
    };
};

/// `let` or `var`.
pub const Local = struct {
    /// Offset of the `let` or `var`.
    start: u32,
    mutable: bool,
    name: Name,
    type_name: ?Name,
    place: ?Place = null,
    type_end: u32 = 0,
    /// Null for `let name: Type`, which is assigned once on each path after it (see the
    /// checker's `Unset`). `bad` when the value is missing otherwise, which the parser has
    /// reported.
    value: ?*Expr,
    /// The name `for let x = value` binds: a `let` written in the loop's head, the first
    /// statement of its body (see `For.pull`).
    pull: bool = false,
    /// Go's short declaration, `x := v`, which the checker reports: read as `let x = v`, or
    /// as `var x = v` where a later line of its block changes `x`. `start` is the name's.
    go: ?*const Go = null,

    /// What Go's short declaration writes beside the name and the value.
    pub const Go = struct {
        /// The offset of the `:=`.
        at: u32,
        /// The names after the first, as in `x, err := f()`: a call gives one value, which
        /// the first name is read to bind.
        more: []const Name = &.{},
        /// Go's test after `x, err := f()`, `if err != nil { return err }`, which is read
        /// with it as `let x = try f()`.
        check: ?Check = null,
        /// Written in the header of an `if`, Go's `if x := v; x > 0 {`: read as declared on
        /// the line before the `if`, where the fix moves it, and put before it in the block.
        /// Go's `if err := f(); err != nil { return err }`, and `if _, err := f(); …`, is
        /// read as `_, err := f()` with its test, the local from the `if`.
        header: ?Header = null,

        pub const Header = struct {
            /// Offset of the `if`, or of the `else` of an `else if`.
            at: u32,
            /// Offset of the condition, after the `;`.
            after: u32,
            /// The header of the first `if` of the chain, not of an `else if`.
            first: bool,
            /// Go's `switch x := v; x {`, whose `switch` is at `at`: the fix writes `match`.
            match: bool = false,
        };

        pub const Check = struct {
            /// Offset of the `if`.
            start: u32,
            /// Go's zero value before the error, the `0` of `return 0, err`.
            zero: ?*Expr = null,
            /// Offset just past the `}`.
            end: u32,
        };
    };
};

/// `target = value`, or `target op= value` with an arithmetic `op`.
pub const Assign = struct {
    target: *Expr,
    op: ?BinOp,
    op_start: u32,
    value: *Expr,
    /// Go's `a, b = b, a`, which the checker reports: the targets and values after the first.
    go_more: ?*const GoMore = null,

    pub const GoMore = struct { targets: []const *Expr, values: []const *Expr };
};

/// `yield v`, from the `yield`.
pub const Yield = struct {
    start: u32,
    value: *Expr,
};

pub const Return = struct {
    start: u32,
    value: ?*Expr,
    /// Go's values after the first, as the `err` of `return 0, err`, which the checker
    /// reports with what the function's result type takes.
    go_more: []const *Expr = &.{},
};

/// `{ statements }`. In a block that gives a value, the last statement is an expression
/// statement, and it is the value. The body of an arm of a `match` that is not written
/// in braces is a block of one statement, which spans that statement.
pub const Block = struct {
    stmts: []Stmt,
    /// Recovery lost statements here or in an enclosed block. Its flow is unknown.
    incomplete: bool = false,
    /// Offsets of the `{` and the `}`.
    start: u32,
    end: u32,
};

/// `fn(a: u32, b: u32) bool { … }`: an anonymous function, a declaration without its name,
/// an argument for a parameter of a function type, whose header it writes. The expression
/// starts at its first token. Another language's form, as `|a, b| { … }`, a type left out
/// or a body that is a value is read too, and has had an error (`reported`).
pub const Anon = struct {
    form: Form = .@"fn",
    /// As a declaration's; a parameter whose type isn't written has an empty `type_name`.
    params: []const Param,
    /// The result written after the parameters; absent when it returns nothing.
    ret: ?Name = null,
    /// A body that is a value, as in `|a, b| a < b`, is read as `{ return a < b }`.
    body: Block,
    /// The error the parser reported, whose fix writes the header with `T` for each type:
    /// the checker writes it anew with the types of the parameter the function is passed
    /// for (see `File.anon_errors`).
    reported: ?*Reported = null,

    /// How it is written: `fn(…) … { … }`, or another language's form.
    pub const Form = enum {
        @"fn",
        /// Rust's `|a, b| { … }`, and `||` for none.
        pipes,
        /// Go's `func(a, b int) bool { … }`.
        func,
        /// JavaScript's `function(a, b) { … }`.
        function,
        /// JavaScript's `(a, b) => a < b`.
        arrow,
    };

    /// An error reported at `at`, named `name`, and the fix the checker wrote, which
    /// replaces the parser's.
    pub const Reported = struct { name: []const u8, at: u32, fix: ?[]const u8 = null };
};

/// `if cond { … } else if cond { … } else { … }`. A statement when it stands on a line of
/// its own, a value elsewhere.
pub const If = struct {
    /// The `if` and each `else if`, in order.
    branches: []Branch,
    else_block: ?Block,

    pub const Branch = struct {
        cond: *Expr,
        block: Block,
        /// Go's `x := v` before the condition, `if x := v; x > 0 {`, which the block that
        /// holds the `if` holds before it (`Local.Go.header`): only the formatter reads it here.
        go: ?*const Local = null,
    };

    /// The number of blocks, the `else` included.
    pub fn len(i: If) usize {
        return i.branches.len + @intFromBool(i.else_block != null);
    }

    /// Block `k`, counting the `else` last.
    pub fn block(i: If, k: usize) Block {
        return if (k < i.branches.len) i.branches[k].block else i.else_block.?;
    }
};

/// `match subject { pattern => body, … }`. A statement when it stands on a line of its own,
/// a value elsewhere.
pub const Match = struct {
    subject: *Expr,
    arms: []Arm,
    /// Whether an arm couldn't be read, or a pattern was read as a guess. The parser has
    /// reported it, and the arms are not judged for covering every value.
    skipped: bool = false,
    /// Recovery for `if let` with a braced variant pattern, not a source `match`.
    if_let: ?*IfLet = null,
    /// Go's `switch x := v; x {`: the local of its header, which the block holds before
    /// the `match` (`Local.Go.Header.match`).
    go: ?*const Local = null,

    pub const IfLet = struct {
        at: u32,
        /// Null when the parser cannot safely replace the statement's source.
        indent: ?u32,
        edit: []const diag.Piece = &.{},
    };

    /// `pattern => body`.
    pub const Arm = struct {
        /// Comma-separated alternatives sharing one scoped statement body.
        patterns: []Pattern,
        /// The condition of a guard, `pattern if cond =>`, which the parser has reported.
        /// The checker reads it, so the names in it count as used.
        guard: ?*Expr = null,
        body: Block,
    };
};

/// A pattern of an arm: an expression, which the checker judges, or a range of two,
/// `a..<b` or `a..=b`. A range is syntax, not a value, so it is not an expression. A range
/// with a bound left out, as in `5..` or `..=5`, is read, and the checker reports it.
/// A number of `c.h`, a `#define` or an enum constant, written `c::NAME`: the checker reads
/// it as the literal of its value (design/c-abi.md, Calling C), and this is what C says of it,
/// for the errors that name it.
pub const FromC = struct {
    /// As written after `c::`: `EAGAIN`.
    name: []const u8,
    /// Its type as C writes it: `int`, `unsigned long`.
    c_type: []const u8,
    /// That type here, as `i32`; null for one with no number type here, as `__int128`.
    type: ?[]const u8,
};

pub const Pattern = struct {
    /// The span of the whole pattern.
    start: u32,
    end: u32,
    kind: union(enum) {
        value: *Expr,
        range: Range,
    },

    pub const Range = struct {
        /// Null when it is left out.
        start: ?*Expr,
        end: ?*Expr,
        inclusive: bool,
        /// Whether the operator is `..`. With both bounds the parser has reported it,
        /// and the range is read as `..<`.
        bare: bool,
    };
};

/// An `if` or a `match`: a choice of blocks, of which at most one runs.
pub const Choice = union(enum) {
    @"if": If,
    match: Match,

    pub fn of(e: *const Expr) ?Choice {
        return switch (e.kind) {
            .@"if" => |i| .{ .@"if" = i },
            .match => |m| .{ .match = m },
            else => null,
        };
    }

    pub fn len(c: Choice) usize {
        return switch (c) {
            .@"if" => |i| i.len(),
            .match => |m| m.arms.len,
        };
    }

    pub fn block(c: Choice, k: usize) Block {
        return switch (c) {
            .@"if" => |i| i.block(k),
            .match => |m| m.arms[k].body,
        };
    }

    /// Whether one of the blocks always runs: an `if` with an `else`, and any `match`,
    /// whose arms the checker holds to covering every value.
    pub fn complete(c: Choice) bool {
        return switch (c) {
            .@"if" => |i| i.else_block != null,
            .match => true,
        };
    }

    /// The keyword, quoted for a message: `` `if` `` or `` `match` ``.
    pub fn word(c: Choice) []const u8 {
        return if (c == .@"if") "`if`" else "`match`";
    }

    /// The keyword with its article, for a message: ``an `if` `` or ``a `match` ``.
    pub fn name(c: Choice) []const u8 {
        return if (c == .@"if") "an `if`" else "a `match`";
    }

    /// What one of its blocks is called in a message: a block of an `if`, an arm of a `match`.
    pub fn part(c: Choice) []const u8 {
        return if (c == .@"if") "block" else "arm";
    }
};

/// `Name{ field: value, … }`, with the fields as written, or a variant's,
/// `Name.Variant{ … }`. `rest` marks a final `..`, taking defaults in a struct
/// literal. In a pattern each value binds a name, and the checker rejects `..`.
pub const StructLit = struct {
    type_name: Name,
    variant: ?Name = null,
    fields: []FieldInit,
    rest: ?u32 = null,
    rest_comma: u32 = 0,
    open: u32 = 0,
};

pub const FieldInit = struct {
    name: Name,
    value: *Expr,
};

/// A name, or a type. A type's text has its `?`s before it with no space, as in `??u8`,
/// however they were spaced, and its offset is that of the first `?`.
pub const Name = struct {
    text: []const u8,
    start: u32,
};

/// `<u32, Order>` after a function's name, at a call or a function value (design/generics.md):
/// written only for a function with a type parameter no parameter holds, and then all of them.
/// The checker says whether they belong.
pub const TypeArgs = struct {
    /// Each type as written, in its one spelling, and where it starts.
    list: []const Name,
    /// `<u32, Order>`, the one spelling of the whole list.
    text: []const u8,
    /// The offset of the `<`, or of the `::` of Rust's `::<u32>`, and the end of the `>`.
    start: u32,
    end: u32,
    /// Written `::<…>`, as in Rust.
    colons: bool = false,
};

/// `-x`, `!x` and `~x`; C's `*p`, read for the checker's error, which knows whether `p` is a
/// raw pointer (`checker/pointers.zig`); and `x.*`, the whole value written through a
/// writable name, left of `=` (design/memory.md, Names for places), an error anywhere else.
pub const UnaryOp = enum { neg, not, bit_not, deref, deref_after };

pub const BinOp = enum {
    mul,
    div,
    rem,
    add,
    sub,
    /// `+%`, `-%` and `*%`, which wrap where `+`, `-` and `*` fail their check.
    add_wrap,
    sub_wrap,
    mul_wrap,
    /// `&`, `|`, `^`, `<<` and `>>`, which have no level in the table of operators: beside a
    /// different binary operator they need parentheses (see `isBitwise`).
    bit_and,
    bit_or,
    bit_xor,
    shl,
    shr,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    @"and",
    @"or",
    /// `a ?? b`: what `a`, an optional, holds, or `b` when it is null.
    default,

    pub const Group = enum { default, @"or", @"and", comparison, bitwise, additive, multiplicative };

    pub const Syntax = struct {
        text: []const u8,
        /// The tokens the lexer emits; the parser handles adjacency and context.
        tokens: []const lexer.Tag,
        group: Group,
        assignment: ?lexer.Tag = null,
    };

    const syntax_table: std.EnumArray(BinOp, Syntax) = .init(.{
        .mul = .{ .text = "*", .tokens = &.{.star}, .group = .multiplicative, .assignment = .star_equal },
        .div = .{ .text = "/", .tokens = &.{.slash}, .group = .multiplicative, .assignment = .slash_equal },
        .rem = .{ .text = "%", .tokens = &.{.percent}, .group = .multiplicative, .assignment = .percent_equal },
        .mul_wrap = .{ .text = "*%", .tokens = &.{.star_percent}, .group = .multiplicative, .assignment = .star_percent_equal },
        .add = .{ .text = "+", .tokens = &.{.plus}, .group = .additive, .assignment = .plus_equal },
        .sub = .{ .text = "-", .tokens = &.{.minus}, .group = .additive, .assignment = .minus_equal },
        .add_wrap = .{ .text = "+%", .tokens = &.{.plus_percent}, .group = .additive, .assignment = .plus_percent_equal },
        .sub_wrap = .{ .text = "-%", .tokens = &.{.minus_percent}, .group = .additive, .assignment = .minus_percent_equal },
        .bit_and = .{ .text = "&", .tokens = &.{.amp}, .group = .bitwise, .assignment = .amp_equal },
        .bit_or = .{ .text = "|", .tokens = &.{.pipe}, .group = .bitwise, .assignment = .pipe_equal },
        .bit_xor = .{ .text = "^", .tokens = &.{.caret}, .group = .bitwise, .assignment = .caret_equal },
        .shl = .{ .text = "<<", .tokens = &.{.less_less}, .group = .bitwise, .assignment = .less_less_equal },
        .shr = .{ .text = ">>", .tokens = &.{ .greater, .greater }, .group = .bitwise, .assignment = .greater_greater_equal },
        .eq = .{ .text = "==", .tokens = &.{.equal_equal}, .group = .comparison },
        .ne = .{ .text = "!=", .tokens = &.{.bang_equal}, .group = .comparison },
        .lt = .{ .text = "<", .tokens = &.{.less}, .group = .comparison },
        .le = .{ .text = "<=", .tokens = &.{.less_equal}, .group = .comparison },
        .gt = .{ .text = ">", .tokens = &.{.greater}, .group = .comparison },
        .ge = .{ .text = ">=", .tokens = &.{.greater_equal}, .group = .comparison },
        .@"and" = .{ .text = "&&", .tokens = &.{.amp_amp}, .group = .@"and" },
        .@"or" = .{ .text = "||", .tokens = &.{.pipe_pipe}, .group = .@"or" },
        .default = .{ .text = "??", .tokens = &.{ .question, .question }, .group = .default },
    });

    pub fn syntax(op: BinOp) *const Syntax {
        return syntax_table.getPtrConst(op);
    }

    pub fn symbol(op: BinOp) []const u8 {
        return op.syntax().text;
    }

    const TokenIndex = std.EnumArray(lexer.Tag, ?BinOp);
    const token_index = blk: {
        var single: TokenIndex = .initFill(null);
        var assignments: TokenIndex = .initFill(null);
        for (std.enums.values(BinOp)) |op| {
            const s = op.syntax();
            if (s.tokens.len == 1) indexToken(&single, s.tokens[0], op);
            if (s.assignment) |tag| indexToken(&assignments, tag, op);
        }
        break :blk .{ .single = single, .assignments = assignments };
    };

    fn indexToken(index: *TokenIndex, tag: lexer.Tag, op: BinOp) void {
        if (index.get(tag) != null) @compileError("duplicate operator token: " ++ @tagName(tag));
        index.set(tag, op);
    }

    /// Looks up a single-token operator, optionally restricted to a grammar group.
    pub fn fromToken(comptime group: ?Group, tag: lexer.Tag) ?BinOp {
        const op = token_index.single.get(tag) orelse return null;
        if (group) |g| if (op.syntax().group != g) return null;
        return op;
    }

    pub fn fromAssignmentToken(tag: lexer.Tag) ?BinOp {
        return token_index.assignments.get(tag);
    }

    /// Whether `op` gives a number of its operands' type: arithmetic, wrapping or bitwise.
    pub fn isArithmetic(op: BinOp) bool {
        return switch (op.syntax().group) {
            .additive, .multiplicative, .bitwise => true,
            else => false,
        };
    }

    /// The operators with no level in the table, which need parentheses beside any other.
    pub fn isBitwise(op: BinOp) bool {
        return op.syntax().group == .bitwise;
    }

    /// The operators on integers only: the bitwise ones and the wrapping ones.
    pub fn isIntegerOnly(op: BinOp) bool {
        return switch (op) {
            .add_wrap, .sub_wrap, .mul_wrap => true,
            else => op.isBitwise(),
        };
    }

    /// The comparison that holds when `op` doesn't, as `>=` for `<`. Null for any other operator.
    pub fn negated(op: BinOp) ?BinOp {
        return switch (op) {
            .eq => .ne,
            .ne => .eq,
            .lt => .ge,
            .le => .gt,
            .gt => .le,
            .ge => .lt,
            else => null,
        };
    }

    pub fn isComparison(op: BinOp) bool {
        return op.syntax().group == .comparison;
    }
};

test "operator syntax agrees with the lexer and round-trips assignments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (std.enums.values(BinOp)) |op| {
        const s = op.syntax();
        const tokens = (try lexer.tokenize(alloc, op.symbol())).tokens;
        try std.testing.expectEqual(s.tokens.len + 1, tokens.len);
        for (s.tokens, tokens[0 .. tokens.len - 1]) |tag, tok| {
            try std.testing.expectEqual(tag, tok.tag);
        }
        if (s.tokens.len == 1) {
            try std.testing.expectEqual(@as(?BinOp, op), BinOp.fromToken(null, tokens[0].tag));
        }
        try std.testing.expectEqual(op.isArithmetic(), s.assignment != null);
        if (s.assignment) |tag| {
            const text = try std.mem.concat(alloc, u8, &.{ op.symbol(), "=" });
            const assignment = (try lexer.tokenize(alloc, text)).tokens;
            try std.testing.expectEqual(@as(usize, 2), assignment.len);
            try std.testing.expectEqual(tag, assignment[0].tag);
            try std.testing.expectEqual(@as(?BinOp, op), BinOp.fromAssignmentToken(assignment[0].tag));
        }
    }
}

/// A part of a string literal with `${…}` in it (see `Expr.Kind.interp`).
pub const Piece = union(enum) {
    bytes: []const u8,
    /// `${expr}` or `${expr:spec}`, where the spec starts at `spec_start` (0 without one).
    value: struct { expr: *Expr, spec: Spec, spec_start: u32 = 0 },
};

/// The options after the `:` of `${x:>8.2}`, in Rust's order: `[[fill]align][+][#][0][width][.places][type]`.
pub const Spec = struct {
    /// The code point a width pads with, written before the side.
    fill: u21 = ' ',
    /// `<`, `^` or `>`: the side the value is on, or the middle, of a width.
    align_: enum { none, left, center, right } = .none,
    /// `+`: a `+` before a number that isn't negative.
    plus: bool = false,
    /// `#`: `0x`, `0o` or `0b` before `x`, `X`, `o` or `b`.
    alt: bool = false,
    /// `0` before the width, which then has no side: a number is padded with zeros after
    /// its sign and prefix.
    zero: bool = false,
    /// The least width: of a number, its characters; of other text, the terminal columns it
    /// takes (`unicode::width`'s); 0 for no width.
    width: u32 = 0,
    /// `w$`: the width is the value of the name `w`, a `usize`.
    width_name: ?*Expr = null,
    /// `.2`: a float with that many digits after the `.`, or the longest start of a string of
    /// whole characters that takes at most that many columns (`unicode::truncate`).
    places: ?u32 = null,
    /// `.p$`: the places are the value of the name `p`, a `usize`.
    places_name: ?*Expr = null,
    /// The final option: `x`, `X`, `o` and `b` an integer's digits in that base, `e` and `E`
    /// a number with an exponent, `p` a raw pointer's address, `no_dot_zero` a whole float without `.0`.
    form: enum { plain, hex, upper_hex, octal, bin, exp, upper_exp, pointer, no_dot_zero } = .plain,
    /// `?`: the value in its literal form, as the compiler writes one, so a string in
    /// quotes with its escapes and never through a type's own `format`, as a failed test
    /// shows it.
    literal: bool = false,

    /// Whether it pads to a width.
    pub fn padded(s: Spec) bool {
        return s.width > 0 or s.width_name != null;
    }

    /// Whether it has places, written or from a name.
    pub fn hasPlaces(s: Spec) bool {
        return s.places != null or s.places_name != null;
    }
};

pub const Expr = struct {
    /// The span of the whole expression, used to quote it in a fix.
    start: u32,
    end: u32,
    kind: Kind,

    /// The expression inside any parentheses around `e`, or `e`.
    pub fn stripParens(e: *const Expr) *const Expr {
        var x = e;
        while (x.kind == .paren) x = x.kind.paren;
        return x;
    }

    /// `x` of `x.*`, the whole value written through `x`, inside any parentheses; null for
    /// any other expression.
    pub fn wholeWrite(e: *const Expr) ?*const Expr {
        const x = e.stripParens();
        if (x.kind != .unary or x.kind.unary.op != .deref_after) return null;
        return x.kind.unary.operand.stripParens();
    }

    /// Visits each child of `e` with `v.expr` (see `walk`).
    pub fn children(e: *const Expr, v: anytype) Walked(@TypeOf(v)) {
        return walk(e.kind, v);
    }

    pub const Kind = union(enum) {
        /// An integer literal. A `-` written directly before it belongs to it, so `-128` is one literal.
        /// `c` when it is a number of `c.h` written `c::NAME` (see `FromC`).
        int: struct { magnitude: u64, negative: bool, c: ?*const FromC = null },
        /// A float literal, as `digits`, the literal without its `_`, which `std.fmt.parseFloat`
        /// reads. A `-` before it belongs to it, as for an integer.
        float: struct { digits: []const u8, negative: bool, c: ?*const FromC = null },
        /// A span literal, as `250ms`: a `std::Duration` of `nanos` nanoseconds. A `-` before
        /// it belongs to it, as for an integer, so `-5s` is one literal.
        span: struct { nanos: u64, negative: bool },
        bool: bool,
        /// A string literal: the bytes it stands for, its escapes read.
        string: []const u8,
        /// A string literal with `${…}` in it, a new `String`: the bytes between the
        /// values, its escapes read, and each value, in order.
        interp: []const Piece,
        /// A character literal, as `'+'`: the one ASCII byte it stands for.
        char: u8,
        name: []const u8,
        paren: *Expr,
        unary: struct { op: UnaryOp, op_start: u32, operand: *Expr },
        /// `catch`: Zig's `x catch y`, read as `x ?? y`, which the checker reports by the
        /// type of `x` (`statements.catchDefault`).
        binary: struct { op: BinOp, op_start: u32, lhs: *Expr, rhs: *Expr, @"catch": bool = false },
        /// `name(args)`: a conversion such as `u32(x)` or `[_]u32([5, 1, 4])`, or a function
        /// call. Nothing else can be named after a type, so the name tells which.
        call: struct { callee: Name, args: []*Expr, type_args: ?*const TypeArgs = null },
        /// `object.name(args)`: a call of a function attached to a type, on a value, or on
        /// the type when `object` is the type's name, as in `Point.new(1, 2)`. `arrow` marks
        /// `object->name(args)`, a call that may change the value it is made on.
        method_call: struct { object: *Expr, name: Name, args: []*Expr, arrow: bool = false, type_args: ?*const TypeArgs = null },
        /// `mut place`, an argument a `mut` parameter borrows. The expression starts at
        /// the `mut`.
        borrow_mut: *Expr,
        /// `own x`, a place whose value is taken: an argument of an `own` parameter, a
        /// field or an item of a literal, the value of `let`, `var`, `=`, `hold`, each side
        /// of `??`, `(own x).f()` on a function that takes its value with `own`; and an
        /// argument of a `spawn`'s call that the task keeps, passes to the function as its
        /// parameter takes it, and drops. The expression starts at the `own`; where it may
        /// stand is the checker's to say (design/memory.md, Names for places).
        give: *Expr,
        /// `object.name`: a field. `colons` marks `T::name`, where `T` is a built-in type, as
        /// in Rust's `u32::MAX`: it is read as `T.name`, which the checker reports. `arrow`,
        /// the offset of a `->` written for the `.`, C's `p->x`: read as `p.x`, which the
        /// checker reports, by what `p` is (`arrow-field`, or `pointer-field` for a raw pointer).
        field: struct { object: *Expr, name: Name, colons: bool = false, arrow: ?u32 = null },
        /// `object[index]`. `open` is the offset of the `[`.
        index: struct { object: *Expr, index: *Expr, open: u32 },
        /// `object[start..<end]` or `object[start..=end]`, a slice, with either bound left
        /// out as in `object[..<end]` and `object[start..]`. `open` is the offset of the `[`.
        /// A bound the parser has reported missing is read as left out. `colon`, the offset
        /// of the `:` of Go's and Python's `object[start:end]`, read as `object[start..<end]`,
        /// which the checker reports (`members.colonSlice`).
        slice: struct { object: *Expr, start: ?*Expr, end: ?*Expr, inclusive: bool, open: u32, colon: ?u32 = null },
        struct_lit: StructLit,
        /// Go's `Point{1, 2}` and `Shape.Rect{3, 4}`, or C's `{1, 2}` where a struct is
        /// expected (with no `type_name`): a literal whose values have no field names, which
        /// the checker reports with the literal they make. An item may be a `named_arg`, as in
        /// C's `{ .x = 1 }` or TypeScript's `{ x: 1 }`.
        positional: struct { type_name: ?Name, variant: ?Name = null, items: []*Expr },
        /// `name = value`, Python's keyword argument in a call's arguments, or C's `.name =
        /// value` or TypeScript's `name: value` in braces (`positional`), which the checker
        /// reports: by the field it names where a struct or a variant is made, else by the
        /// parameter. The expression starts at the name (or its `.`).
        named_arg: struct { name: Name, value: *Expr },
        /// `[a, b, c]`, an array literal: its items, in order.
        array_lit: []*Expr,
        /// `[item; count]`, Rust's array of `count` copies of `item`, which the checker
        /// reports with `filled`, the item type its place gives.
        repeat: struct { item: *Expr, count: *Expr },
        /// `.{a, b}`, Zig's anonymous list, which the checker reports; the habit of a print
        /// takes its items as the values of the format, as in `std.debug.print("{d}\n", .{n})`.
        tuple: []*Expr,
        /// `...x`, a pack's habit or JavaScript's spread, which the checker reports: which
        /// one it is, nothing tells, so the error says both; JavaScript's `[...s].length` of
        /// a `String` gets its count of code points (`exprs.spreadLength`).
        spread: *Expr,
        /// `.Name`, a variant without its enum, which the checker reports.
        dot_variant: Name,
        /// `module::name(args)`, or with `value`, `module::name` without parentheses: the
        /// function's value, with no `args`.
        path_call: struct { module: Name, name: Name, args: []*Expr, value: bool = false, type_args: ?*const TypeArgs = null },
        /// A function value with its type arguments written, as `make<Order>`,
        /// `json::deserialize<Order>` or `Pair<u32, u8>.make<Order>`: `value` is the name, the
        /// path or the field without them.
        typed_value: struct { value: *Expr, type_args: *const TypeArgs },
        @"if": If,
        match: Match,
        null,
        /// `try operand`, which passes up the error of `operand`, a call, and gives its
        /// value. The expression starts at the `try`.
        @"try": *Expr,
        /// `operand?`, Rust's way to pass an error up and Swift's to unwrap, which the
        /// checker reports by the type of `operand` (`statements.questionValue`): on a
        /// `T!E`, as the `try` it means; on anything else, with `unwrap`, the test for null
        /// the parser words from the statement around it. `at` is the offset of the `?`;
        /// `chained`, that a `.` or `->` follows it, as in `x?.len()`.
        question: struct { operand: *Expr, at: u32, chained: bool, unwrap: Unwrap },
        /// `spawn call`: `call` runs on a task of the innermost `taskgroup` block, its
        /// result written to a place at the block's `}`. The expression starts at the
        /// `spawn`; the checker says where it may stand and what it may take.
        spawn: *Expr,
        /// `fn(a: u32, b: u32) bool { … }`: an anonymous function (see `Anon`).
        anon: Anon,
        /// An expression the parser already reported an error in. It is checked no further.
        bad,
    };
};

/// The words of the test for null that the parser writes for `x?` (see `Expr.Kind.question`).
pub const Unwrap = struct { message: []const u8, fix: []const u8, detail: []const u8 };

/// Visits each expression `node` holds that no other expression of it holds, with
/// `v.expr(x)`, in the order written: an expression's children, or a block's statements'
/// expressions, those in blocks nested in a statement included. `node` is any part of the
/// tree: `walk(e, v)` of an expression is `v.expr(e)`, and `walk(e.kind, v)` its children.
/// `v.expr` handles the kinds its walker cares for and goes on into the rest with
/// `x.children(v)`, so a new kind of expression or statement is walked by reflection,
/// with no line in any walker that does nothing else with it.
///
/// A pattern holds none: a name in one is a module's constant, as a range's bound, or one
/// a variant's field binds, never a read of a local; anything else in one has its error.
///
/// `v` is a value or a pointer to one with `pub fn expr(v, *const Expr) R`, `R` `void`
/// or an error union of `void` written out (an inferred one would be a dependency loop),
/// which `walk` gives back. With `pub fn assign(v, Assign) R` too, each assignment
/// goes to `assign` in place of its parts; with
/// `pub fn ret(v, Return) R`, each `return` to `ret`; with `pub fn loop(v, For) R`, each
/// `for` to `loop`, which goes on into its `header` and `body` with `walk`.
pub fn walk(node: anytype, v: anytype) Walked(@TypeOf(v)) {
    const W = Walker(@TypeOf(v));
    if (Walked(@TypeOf(v)) == void) return W.parts(@TypeOf(node), node, v) catch unreachable;
    return W.parts(@TypeOf(node), node, v);
}

/// What `walk` gives back: what `v.expr` does.
pub fn Walked(comptime V: type) type {
    const S = switch (@typeInfo(V)) {
        .pointer => |p| p.child,
        else => V,
    };
    return @typeInfo(@TypeOf(S.expr)).@"fn".return_type.?;
}

fn Walker(comptime V: type) type {
    const R = Walked(V);
    const Error = switch (@typeInfo(R)) {
        .error_union => |u| u.error_set,
        else => error{},
    };
    const S = switch (@typeInfo(V)) {
        .pointer => |p| p.child,
        else => V,
    };
    return struct {
        fn parts(comptime T: type, x: T, v: V) Error!void {
            if (T == *Expr or T == *const Expr) {
                // An expression nests as deep as it is written (`fresh_stack`).
                if (fresh_stack.low()) return fresh_stack.call(visit, .{ v, x });
                return v.expr(x);
            }
            if (comptime @hasDecl(S, "assign") and T == Assign) return v.assign(x);
            if (comptime @hasDecl(S, "ret") and T == Return) return v.ret(x);
            if (comptime @hasDecl(S, "loop") and T == For) return v.loop(x);
            if (comptime !holds(T)) return;
            switch (@typeInfo(T)) {
                .optional => |o| if (x) |y| try parts(o.child, y, v),
                .pointer => |p| switch (p.size) {
                    .one => try parts(p.child, x.*, v),
                    .slice => for (x) |y| try parts(p.child, y, v),
                    else => comptime unreachable,
                },
                .@"struct" => |info| inline for (info.field_names, info.field_types) |name, F| try parts(F, @field(x, name), v),
                .@"union" => switch (x) {
                    inline else => |y| try parts(@TypeOf(y), y, v),
                },
                else => comptime unreachable,
            }
        }

        fn visit(v: V, x: *const Expr) Error!void {
            return v.expr(x);
        }

        /// Whether a `T` may hold an expression. `Expr` and `Stmt` end the search, which
        /// would go round them forever.
        fn holds(comptime T: type) bool {
            if (T == Expr or T == Stmt) return true;
            if (T == Pattern) return false;
            return switch (@typeInfo(T)) {
                .optional => |o| holds(o.child),
                .pointer => |p| holds(p.child),
                inline .@"struct", .@"union" => |info| for (info.field_types) |F| {
                    if (holds(F)) break true;
                } else false,
                .int, .float, .bool, .@"enum", .void => false,
                // Rather than take it for plain data, and miss an expression in it.
                else => @compileError("walk can't tell what a " ++ @typeName(T) ++ " holds"),
            };
        }
    };
}

test "walk: the children of an expression, in the order written, and none inside them" {
    var leaves = [_]Expr{
        .{ .start = 0, .end = 1, .kind = .{ .name = "a" } },
        .{ .start = 2, .end = 3, .kind = .{ .name = "b" } },
        .{ .start = 4, .end = 5, .kind = .{ .name = "c" } },
        .{ .start = 6, .end = 7, .kind = .{ .name = "d" } },
    };
    var inner: Expr = .{ .start = 0, .end = 3, .kind = .{ .binary = .{ .op = .add, .op_start = 1, .lhs = &leaves[0], .rhs = &leaves[1] } } };
    var stmts = [_]Stmt{.{ .expr = &leaves[2] }};
    var branches = [_]If.Branch{.{ .cond = &inner, .block = .{ .stmts = &stmts, .start = 0, .end = 0 } }};
    var pattern = [_]Pattern{.{ .start = 0, .end = 0, .kind = .{ .value = &leaves[3] } }};
    var arms = [_]Match.Arm{.{ .patterns = &pattern, .body = .{ .stmts = &.{}, .start = 0, .end = 0 } }};
    var choice: Expr = .{ .start = 0, .end = 0, .kind = .{ .@"if" = .{ .branches = &branches, .else_block = null } } };
    var match: Expr = .{ .start = 0, .end = 0, .kind = .{ .match = .{ .subject = &choice, .arms = &arms } } };
    const Seen = struct {
        out: std.ArrayList(*const Expr) = .empty,

        pub fn expr(s: *@This(), e: *const Expr) error{OutOfMemory}!void {
            try s.out.append(std.testing.allocator, e);
        }
    };
    var seen: Seen = .{};
    defer seen.out.deinit(std.testing.allocator);
    try choice.children(&seen);
    try std.testing.expectEqualSlices(*const Expr, &.{ &inner, &leaves[2] }, seen.out.items);
    seen.out.clearRetainingCapacity();
    // A pattern's expressions aren't children.
    try match.children(&seen);
    try std.testing.expectEqualSlices(*const Expr, &.{&choice}, seen.out.items);
}

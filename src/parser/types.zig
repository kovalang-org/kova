//! Parse written types, including generic arguments, raw pointers and function types.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const diag = @import("../diag.zig");
const lexer = @import("../lexer.zig");
const Type = @import("../checked.zig").Type;
const Token = lexer.Token;
const Error = @import("../parser.zig").Error;
const Parser = @import("../parser.zig").Parser;
const max_depth = @import("../parser.zig").max_depth;
const isModeWord = @import("declarations.zig").isModeWord;

/// A type as the parser reads it, before it is written as text (see `Parser.parseType`).
pub const TypeNode = struct {
    /// The number of `?` before it.
    depth: usize,
    kind: union(enum) {
        /// A name, `AnyPtr` included, or `""` for the value side of `!E` (see `none`).
        name: []const u8,
        /// `Ptr<T>`, a raw pointer.
        pointer: *TypeNode,
        /// `[]T`, a slice.
        slice: *TypeNode,
        /// `[N]T`, an array: `len` is `N` as written, an integer literal or a constant's name.
        array: struct { len: []const u8, item: *TypeNode },
        /// `value!err`.
        result: struct { value: *TypeNode, err: *TypeNode },
        /// A function type, `fn(T, mut U) R`: the mode and type of each parameter, and the
        /// return type, absent for one that returns nothing.
        func: struct { params: []const FnParam, ret: ?*TypeNode, exported: bool = false },
    },
    /// The type arguments of a generic type, as `u32` in `Box<u32>`.
    args: []*TypeNode = &.{},
    /// A slice written `...T`, a variadic parameter's or a pack's habit, which the checker
    /// tells apart by whether `T` names a type, and reads as `[]T` or reports as a pack.
    dots: bool = false,

    const FnParam = struct { mode: ?[]const u8, type: *TypeNode };

    fn result(arena: Allocator, value: *TypeNode, err: *TypeNode) !*TypeNode {
        const n = try arena.create(TypeNode);
        n.* = .{ .depth = 0, .kind = .{ .result = .{ .value = value, .err = err } } };
        return n;
    }

    /// The value side of `!E`, which holds none and has no spelling.
    fn none(arena: Allocator) !*TypeNode {
        const n = try arena.create(TypeNode);
        n.* = .{ .depth = 0, .kind = .{ .name = "" } };
        return n;
    }

    /// Whether it is the value side of `!E` (see `none`).
    fn isNone(n: *const TypeNode) bool {
        return n.kind == .name and n.kind.name.len == 0;
    }

    /// `AnyPtr`, C's `void*`, with `depth` `?` before it.
    fn anyPtr(arena: Allocator, depth: usize) !*TypeNode {
        const n = try arena.create(TypeNode);
        n.* = .{ .depth = depth, .kind = .{ .name = "AnyPtr" } };
        return n;
    }

    /// The one spelling of the type, with `!E` for no value and parentheses where
    /// dropping them would change how the type parses.
    pub fn text(n: *const TypeNode, arena: Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try n.write(arena, &out, .full);
        return out.items;
    }

    // A full type may contain `!`; a prefix operand or either side of `!` must
    // bind tighter. On the left of `!` the right edge must also leave it unread:
    // a function's return type would take it, even behind `?`, `[]` or `[N]`.
    const Binding = enum { full, prefix, before_bang };

    fn write(n: *const TypeNode, arena: Allocator, out: *std.ArrayList(u8), min: Binding) error{OutOfMemory}!void {
        const binding: Binding = switch (n.kind) {
            .result => .full,
            .func => .prefix,
            else => .before_bang,
        };
        try out.appendNTimes(arena, '?', n.depth);
        const required: Binding = if (min == .full and n.depth > 0) .prefix else min;
        const grouped = @backingInt(binding) < @backingInt(required);
        if (grouped) try out.append(arena, '(');
        const operand: Binding = if (min == .before_bang and !grouped) .before_bang else .prefix;
        switch (n.kind) {
            .name => |name| {
                try out.appendSlice(arena, name);
                for (n.args, 0..) |a, k| {
                    try out.appendSlice(arena, if (k == 0) "<" else ", ");
                    try a.write(arena, out, .full);
                }
                if (n.args.len > 0) try out.append(arena, '>');
            },
            .pointer => |to| {
                try out.appendSlice(arena, "Ptr<");
                try to.write(arena, out, .full);
                try out.append(arena, '>');
            },
            .slice => |of| {
                try out.appendSlice(arena, if (n.dots) "..." else "[]");
                try of.write(arena, out, operand);
            },
            .array => |a| {
                try out.print(arena, "[{s}]", .{a.len});
                try a.item.write(arena, out, operand);
            },
            .func => |f| {
                try out.appendSlice(arena, if (f.exported) "export fn(" else "fn(");
                for (f.params, 0..) |x, k| {
                    if (k > 0) try out.appendSlice(arena, ", ");
                    if (x.mode) |m| try out.print(arena, "{s} ", .{m});
                    try x.type.write(arena, out, .full);
                }
                try out.append(arena, ')');
                if (f.ret) |r| {
                    try out.append(arena, ' ');
                    try r.write(arena, out, .full);
                }
            },
            .result => |r| {
                if (!r.value.isNone()) try r.value.write(arena, out, .before_bang);
                try out.append(arena, '!');
                try r.err.write(arena, out, .prefix);
            },
        }
        if (grouped) try out.append(arena, ')');
    }

    /// A value of the type that a fix can give a `var` of it to start from, as `0`, `null`
    /// or `List<u32>.new()`. Null for a type with no value to name, as a struct, whose
    /// fields only its declaration knows.
    pub fn startValue(n: *const TypeNode, arena: Allocator) !?[]const u8 {
        if (n.depth > 0) return "null";
        return switch (n.kind) {
            .name => |name| if (n.args.len == 0 and Type.fromName(name) != null)
                (if (std.mem.eql(u8, name, "bool")) "false" else "0")
            else if (n.args.len == 0 and std.mem.eql(u8, name, "String"))
                "\"\""
            else if (n.args.len > 0 and (std.mem.eql(u8, name, "List") or std.mem.eql(u8, name, "Map") or std.mem.eql(u8, name, "Set") or std.mem.eql(u8, name, "std::HandleMap")))
                try std.fmt.allocPrint(arena, "{s}.new()", .{try n.text(arena)})
            else
                null,
            .array => |a| if (try a.item.startValue(arena)) |v| try std.fmt.allocPrint(arena, "{s}.filled({s})", .{ try n.text(arena), v }) else null,
            // A value of the value side is one of the result.
            .result => |r| try r.value.startValue(arena),
            .pointer, .slice, .func => null,
        };
    }

    /// Whether a value of the type holds a slice, which a `var` can't (`view-var`).
    pub fn holdsSlice(n: *const TypeNode) bool {
        return switch (n.kind) {
            .slice => true,
            .array => |a| a.item.holdsSlice(),
            .result => |r| r.value.holdsSlice(),
            .name => for (n.args) |a| {
                if (a.holdsSlice()) break true;
            } else false,
            .pointer, .func => false,
        };
    }
};

/// `<A, B>`, the type parameters of a declaration, from the `<`, each with its
/// constraints, as in `T: std::Order & std::Hash`.
pub fn parseTypeParams(p: *Parser) Error![]ast.TypeParam {
    _ = p.advance();
    p.paren_depth += 1;
    defer p.paren_depth -= 1;
    var params: std.ArrayList(ast.TypeParam) = .empty;
    while (true) {
        // `...Args`, a pack's habit, declares nothing, so each `...Args` after it is
        // a pack's too.
        const pack = p.peek().tag == .ellipsis;
        if (pack) try p.noPack(p.advance());
        const t = p.peek();
        if (t.tag != .ident) return p.fail(t.start, try p.diags.print("expected the name of a type parameter, found {s}", .{try p.describe(t)}), "write a capitalised name, as in `<T>` or `<K, V>`");
        _ = p.advance();
        const name: ast.Name = .{ .text = p.text(t), .start = t.start };
        const constraints = try p.parseConstraints();
        if (!pack) try params.append(p.arena, .{ .name = name, .constraints = constraints });
        const next = p.peek();
        if (next.tag == .greater) break;
        if (next.tag != .comma) return p.fail(next.start, try p.diags.print("expected `,` or `>` after a type parameter, found {s}", .{try p.describe(next)}), "separate the type parameters with `,`, and close them with `>`");
        _ = p.advance();
    }
    _ = p.advance();
    return params.items;
}

/// `<u32, String>`, the type arguments of a generic type, from the `<`.
pub fn parseTypeArgs(p: *Parser) Error![]*TypeNode {
    _ = p.advance();
    p.paren_depth += 1;
    defer p.paren_depth -= 1;
    var args: std.ArrayList(*TypeNode) = .empty;
    while (true) {
        const arg = try p.typeNode("a type argument");
        // `T: std::Order`: a constraint a function attached to a generic type adds, kept in
        // the spelling for the checker.
        if (p.peek().tag == .colon and arg.depth == 0 and arg.kind == .name and arg.args.len == 0) {
            var spelled: std.ArrayList(u8) = .empty;
            try spelled.appendSlice(p.arena, arg.kind.name);
            for (try p.parseConstraints(), 0..) |c, n| try spelled.print(p.arena, "{s}{s}", .{ if (n == 0) ": " else " & ", c.text });
            arg.kind = .{ .name = spelled.items };
        }
        try args.append(p.arena, arg);
        const next = p.peek();
        if (next.tag == .greater) break;
        if (next.tag != .comma) return p.fail(next.start, try p.diags.print("expected `,` or `>` after a type argument, found {s}", .{try p.describe(next)}), "separate the type arguments with `,`, and close them with `>`");
        _ = p.advance();
    }
    _ = p.advance();
    return args.items;
}

/// Reports the unsupported spelling so the formatter leaves the file alone. The
/// checker supplies its fix once it knows what the payload is.
pub fn optionalIndirect(p: *Parser, at: u32, node: *const TypeNode) !void {
    p.field_optional_indirect = at;
    try p.diags.add(p.src, at, "not-built", try p.diags.print("an optional `indirect` field, `indirect {s}`, is not built yet: an `indirect` field always holds a value", .{try node.text(p.arena)}), null);
}

/// A type: `?`s, then a name or a type in parentheses; then, for a value or an error, `!`
/// and the error's type, as in `u8!ParseError`, or the error's type alone after `!`, as in
/// `!ParseError`, for no value. `?` binds tighter than `!`, so `?u8!E` is an optional byte
/// or an error. Its text is the canonical spelling the formatter writes, with parentheses
/// only where they change the meaning, as in `[](u8!E)`. Rust's `Option<u8>` and
/// `Result<u8, E>`, the `u8?` of Swift, C# and TypeScript and the `*u8` of C, Zig and Rust
/// are reported, and read as meant; Zig's `!u8` and a `void` are the checker's, which
/// knows that `u8` is no error type and that no type is named `void`.
pub fn parseType(p: *Parser, what: []const u8) Error!ast.Name {
    const first = p.peek();
    const node = try p.typeNode(what);
    return .{ .text = try node.text(p.arena), .start = first.start };
}

/// A value or an error, `T!E`, nothing or an error, `!E`, or a type that is neither.
pub fn typeNode(p: *Parser, what: []const u8) Error!*TypeNode {
    const lead = p.peek();
    if (lead.tag == .bang) {
        _ = p.advance();
        return TypeNode.result(p.arena, try .none(p.arena), try p.typePrefix("the error type after `!`"));
    }
    const left = try p.typePrefix(what);
    if (p.peek().tag != .bang) return left;
    _ = p.advance();
    const node = try TypeNode.result(p.arena, left, try p.typePrefix("the error type after `!`"));
    const next = p.peek();
    if (next.tag == .bang) return p.fail(next.start, "a type has one `!`: the value type before it and one error type after it", "give one error type after `!`, with a variant for each kind of error");
    return node;
}

/// `?`s and what they make optional: a name, a raw pointer, or a type in parentheses.
pub fn typePrefix(p: *Parser, what: []const u8) Error!*TypeNode {
    if (p.depth == max_depth) return p.tooDeepType();
    p.depth += 1;
    defer p.depth -= 1;
    var depth: usize = 0;
    while (p.peek().tag == .question) {
        _ = p.advance();
        depth += 1;
    }
    const t = p.peek();
    if (t.tag == .keyword and std.mem.eql(u8, p.text(t), "indirect")) {
        _ = p.advance();
        const rest = try p.typePrefix(what);
        rest.depth += depth;
        if (p.field != null) {
            // `?indirect Node`: read as `indirect ?Node`.
            p.field_indirect = true;
            try p.optionalIndirect(t.start, rest);
        } else {
            try p.report(t.start, "indirect-place", "`indirect` marks a field of a struct or of a variant, which holds its value elsewhere; a local, a parameter or a returned value holds its value itself", try p.diags.print("remove `indirect`: `{s}`", .{try rest.text(p.arena)}));
        }
        return rest;
    }
    // `own` belongs to a parameter: anything else owns its value already.
    if (t.tag == .keyword and std.mem.eql(u8, p.text(t), "own")) {
        _ = p.advance();
        const rest = try p.typePrefix(what);
        rest.depth += depth;
        const shown = try rest.text(p.arena);
        const holder, const fix = if (p.field) |f|
            .{ "a field owns its value", try p.diags.print("remove it: `{s}: {s}`", .{ f, shown }) }
        else switch (p.type_place) {
            .ret => .{ "a returned value is given to the caller", try p.diags.print("remove it, and return `{s}`", .{shown}) },
            .local => |l| .{ "a local owns its value", try p.diags.print("remove it: `{s}: {s} = …`", .{ l, shown }) },
            .other => .{ "only a parameter takes a mode", try p.diags.print("remove it: `{s}`", .{shown}) },
        };
        try p.report(t.start, "own-place", try p.diags.print("`own` is the mode of a parameter whose value the function takes, and {s} already", .{holder}), fix);
        return rest;
    }
    // A raw pointer as C, Zig and Rust write one, `*T`, and `**T`, whose `**` is one token:
    // read as `Ptr<T>` (design/memory.md, Raw pointers). The outermost `*` is reported, its
    // edit rewriting any `*` inside it too. Behind it `void`, and another language's word
    // for it, as `c_void`, is C's `void*`, `AnyPtr`. One to a type C can't read, where a
    // value was meant, is the checker's `pointer-type`.
    if (t.tag == .star or t.tag == .star_star) {
        _ = p.advance();
        const outer = !p.in_star;
        p.in_star = true;
        defer p.in_star = !outer;
        // Rust's `*mut T` and `*const T`: no raw pointer here says which.
        const q = p.peek();
        const rust = t.tag == .star and q.tag == .keyword and (std.mem.eql(u8, p.text(q), "mut") or std.mem.eql(u8, p.text(q), "const"));
        if (rust) _ = p.advance();
        // Rust's `*mut ()`.
        const unit = rust and p.peek().tag == .l_paren and p.peekNext().tag == .r_paren;
        if (unit) {
            _ = p.advance();
            _ = p.advance();
        }
        const to: *TypeNode = if (unit) try .none(p.arena) else try p.typePrefix(what);
        const to_void = unit or (to.depth == 0 and to.kind == .name and to.args.len == 0 and isVoidHabit(to.kind.name));
        // C's `void*` in another language's words: `c_void`, `anyopaque`, `c::void`.
        const other_void = to_void and (unit or !std.mem.eql(u8, to.kind.name, "void"));
        const first = if (to_void) try TypeNode.anyPtr(p.arena, 0) else first: {
            const n = try p.arena.create(TypeNode);
            n.* = .{ .depth = 0, .kind = .{ .pointer = to } };
            break :first n;
        };
        const node = try p.arena.create(TypeNode);
        node.* = if (t.tag == .star_star) .{ .depth = depth, .kind = .{ .pointer = first } } else first.*;
        node.depth = depth;
        if (!outer) return node;
        if (other_void and t.tag == .star) {
            const written = p.src.text[t.start..p.lastEnd()];
            const code = if (depth == 0) "?AnyPtr" else "AnyPtr";
            try p.reportPiece(t.start, "c-habit", try p.diags.print("C's `void*` is written `?AnyPtr`, and `{s}` is another language's spelling of it", .{written}), try p.diags.print("write `{s}`", .{code}), .{ t.start, p.lastEnd() }, code);
        } else if (rust) {
            const code = try p.typeAfter(node, depth);
            try p.reportPiece(q.start, "c-habit", try p.diags.print("a raw pointer has no `{s}`: `{s}` is read with `ptr::read` and written with `ptr::write`, and a C parameter's `const` says what C does", .{ p.text(q), code }), try p.diags.print("write `{s}`", .{code}), .{ t.start, p.lastEnd() }, code);
        } else {
            const code = try p.typeAfter(node, depth);
            const message = if (to_void and t.tag == .star)
                "a pointer to what the program can't name, C's `void*`, is written `AnyPtr`: `*` writes no type, only multiplication"
            else
                try p.diags.print("a raw pointer is written `{s}`: `*` writes no type, only multiplication", .{code});
            try p.reportPiece(t.start, "star-type", message, try p.diags.print("write `{s}`", .{code}), .{ t.start, p.lastEnd() }, code);
        }
        return node;
    }
    // Go's `unsafe.Pointer`.
    if (t.tag == .keyword and std.mem.eql(u8, p.text(t), "unsafe") and p.peekNext().tag == .dot) {
        _ = p.advance();
        _ = p.advance();
        _ = try p.expect(.ident, "a type after `unsafe.`");
        const node = try TypeNode.anyPtr(p.arena, depth + 1);
        try p.reportPiece(t.start, "c-habit", try p.diags.print("C's `void*` is written `?AnyPtr`, and `{s}` is another language's spelling of it", .{p.src.text[t.start..p.lastEnd()]}), "write `?AnyPtr`", .{ t.start, p.lastEnd() }, "?AnyPtr");
        return node;
    }
    // Rust's `&[u8]` and `&mut [u8]`: a slice borrows without a reference.
    if (t.tag == .amp) {
        const next = p.peekNext();
        const borrowed = p.isModeWord(next) and std.mem.eql(u8, p.text(next), "mut") and p.pos + 2 < p.tokens.len and p.tokens[p.pos + 2].tag == .l_bracket;
        if (next.tag == .l_bracket or borrowed) {
            _ = p.advance();
            if (borrowed) _ = p.advance();
            const node = try bracketType(p, depth, what, true);
            const written = p.src.text[t.start..p.tokens[p.pos - 1].end];
            const shown = try node.text(p.arena);
            const fix = if (borrowed) try p.diags.print("write `mut {s}` on the parameter, which borrows the items to change", .{shown}) else try p.diags.print("write `{s}`", .{shown});
            const code = try p.typeAfter(node, depth);
            try p.reportPiece(t.start, "reference-type", try p.diags.print("there are no references, as `{s}`: a slice is written `{s}`, and a parameter borrows it without one", .{ written, shown }), fix, .{ t.start, p.lastEnd() }, if (borrowed) try p.diags.print("mut {s}", .{code}) else code);
            return node;
        }
    }
    // Rust's `&Node`.
    if (t.tag == .amp) {
        _ = p.advance();
        const rest = try p.typePrefix(what);
        rest.depth += depth;
        // Rust's `&str`, read as the `String` it borrows.
        if (rest.kind == .name and isStringHabit(rest.kind.name)) {
            const written = p.src.text[t.start..p.tokens[p.pos - 1].end];
            rest.kind = .{ .name = "String" };
            if (p.field) |f| {
                try p.report(t.start, "reference-type", try p.diags.print("a field can't hold a reference, `{s}`: a `String` field owns its bytes", .{written}), try p.diags.print("write `{s}: {s}`", .{ f, try rest.text(p.arena) }));
            } else {
                try p.reportPiece(t.start, "reference-type", try p.diags.print("there are no references, as `{s}`: a `String` parameter borrows its bytes without one", .{written}), try p.diags.print("write `{s}`", .{try rest.text(p.arena)}), .{ t.start, p.lastEnd() }, try p.typeAfter(rest, depth));
            }
            return rest;
        }
        try pointerHabit(p, t.start, .reference, rest, depth, "");
        return rest;
    }
    if (t.tag == .l_bracket) return try bracketType(p, depth, what, false);
    if (t.tag == .kw_fn) return try p.fnType(depth, false);
    // A C function pointer's type of a package's, `export fn(?AnyPtr, []u8)`
    // (design/c-abi.md, C structs, unions and function pointers).
    if (p.isKeyword(t, "export") and p.peekNext().tag == .kw_fn) {
        _ = p.advance();
        return try p.fnType(depth, true);
    }
    // Rust's `extern "C" fn(…)`.
    if (p.isWord(t, "extern") and p.peekNext().tag == .string and p.pos + 2 < p.tokens.len and p.tokens[p.pos + 2].tag == .kw_fn) {
        _ = p.advance();
        _ = p.advance();
        const node = try p.fnType(depth, true);
        var bare = node.*;
        bare.depth = 0;
        const code = try bare.text(p.arena);
        try p.reportPiece(t.start, "c-habit", "a function C calls through a pointer has the type of an `export fn`, `export fn(…)`, and `extern \"C\" fn` is another language's spelling of it", try p.diags.print("write `{s}`", .{code}), .{ t.start, p.lastEnd() }, code);
        return node;
    }
    // `...u32`, a variadic parameter's habit, or `...Args`, a pack's: the checker
    // says which.
    if (t.tag == .ellipsis) {
        _ = p.advance();
        const item = try p.typePrefix("a type after `...`, as in `...u32`");
        const node = try p.arena.create(TypeNode);
        node.* = .{ .depth = depth, .kind = .{ .slice = item }, .dots = true };
        return node;
    }
    if (t.tag == .l_paren) {
        _ = p.advance();
        p.paren_depth += 1;
        const inner = try p.typeNode("a type after `(`");
        // `?(T: serde::Serialize)`: the item of a function `std` attaches to `?T`, with
        // the constraints the function adds (design/generics.md), kept in the spelling
        // for the checker, as `List<T: std::Order>` keeps them.
        if (depth == 1 and p.peek().tag == .colon and inner.depth == 0 and inner.kind == .name and inner.args.len == 0) {
            var spelled: std.ArrayList(u8) = .empty;
            try spelled.print(p.arena, "({s}", .{inner.kind.name});
            for (try p.parseConstraints(), 0..) |c, n| try spelled.print(p.arena, "{s}{s}", .{ if (n == 0) ": " else " & ", c.text });
            try spelled.append(p.arena, ')');
            inner.kind = .{ .name = spelled.items };
            _ = try p.expect(.r_paren, "`)` after the constraints");
            p.paren_depth -= 1;
            inner.depth = depth;
            return inner;
        }
        _ = try p.expect(.r_paren, "`)` after the type");
        p.paren_depth -= 1;
        // `?(u8!E)`, an optional of a `T!E`, is the checker's `result-place`.
        inner.depth += depth;
        return inner;
    }
    const node = try p.arena.create(TypeNode);
    if (t.tag == .keyword and std.mem.eql(u8, p.text(t), "Self")) {
        _ = p.advance();
        node.* = .{ .depth = depth, .kind = .{ .name = p.text(t) } };
        try cPointerAfter(p, t, node, depth);
        return node;
    }
    const name = try typePath(p, what, .type_name);
    node.* = .{ .depth = depth, .kind = .{ .name = name.text } };
    // Rust's `Box<Node>`, and `Box(Node)`.
    // Rust's `Pin<T>` too, and `std::Box<T>`, `std::Pin<T>`: a value at one address is
    // an `indirect` field's.
    const written = node.kind.name;
    const box = std.mem.eql(u8, written, "Box") or std.mem.eql(u8, written, "std::Box");
    const pin = std.mem.eql(u8, written, "Pin") or std.mem.eql(u8, written, "std::Pin");
    const declared = (std.mem.eql(u8, written, "Box") and p.declared.contains(.Box)) or (std.mem.eql(u8, written, "Pin") and p.declared.contains(.Pin));
    if ((box or pin) and ((p.peek().tag == .less and !declared) or (box and p.peek().tag == .l_paren))) {
        const angle = p.advance().tag == .less;
        if (!angle) p.paren_depth += 1;
        const inner = try p.typeNode(if (box) "a type after `Box`" else "a type after `Pin`");
        _ = try p.expect(if (angle) .greater else .r_paren, if (angle) "`>` after the type" else "`)` after the type");
        if (!angle) p.paren_depth -= 1;
        inner.depth += depth;
        try pointerHabit(p, t.start, if (angle) .box_angle else .box_paren, inner, depth, written);
        node.* = inner.*;
    } else if (std.mem.eql(u8, p.text(t), "Option") and p.peek().tag == .less and !p.declared.contains(.Option)) {
        _ = p.advance();
        const inner = try p.typeNode("a type after `Option<`");
        _ = try p.expect(.greater, "`>` after the type");
        inner.depth += 1;
        const code = try inner.text(p.arena);
        try p.reportPiece(t.start, "optional-type", "there is no `Option<T>`: an optional is written `?T`", try p.diags.print("write `{s}`", .{code}), .{ t.start, p.lastEnd() }, code);
        inner.depth += depth;
        node.* = inner.*;
    } else if (std.mem.eql(u8, p.text(t), "Result") and p.peek().tag == .less and !p.declared.contains(.Result)) {
        _ = p.advance();
        // Rust's `Result<(), E>`: no value, `!E`.
        const unit = p.peek().tag == .l_paren and p.peekNext().tag == .r_paren;
        const value = if (unit) unit: {
            _ = p.advance();
            _ = p.advance();
            break :unit try TypeNode.none(p.arena);
        } else try p.typeNode("a type after `Result<`");
        _ = try p.expect(.comma, "`,` and the error type after the value type");
        const err = try p.typeNode("the error type after `,`");
        _ = try p.expect(.greater, "`>` after the error type");
        const result = try TypeNode.result(p.arena, value, err);
        const code = try result.text(p.arena);
        try p.reportPiece(t.start, "result-type", "there is no `Result<T, E>`: a value or an error is written `T!E`", try p.diags.print("write `{s}`", .{code}), .{ t.start, p.lastEnd() }, code);
        result.depth = depth;
        node.* = result.*;
    } else if (p.peek().tag == .less and std.ascii.isUpper(lastSegment(node.kind.name)[0])) {
        node.args = try p.parseTypeArgs();
        // A raw pointer, `Ptr<T>`; `Ptr` with another count of type arguments is the
        // checker's.
        if (std.mem.eql(u8, node.kind.name, "Ptr") and node.args.len == 1) node.* = .{ .depth = node.depth, .kind = .{ .pointer = node.args[0] } };
    }
    while (p.peek().tag == .question) {
        const q = p.advance();
        node.depth += 1;
        try p.reportPiece(q.start, "optional-type", "`?` comes before the type it makes optional", try p.diags.print("write `{s}`", .{try node.text(p.arena)}), .{ t.start, q.end }, try p.typeAfter(node, depth));
    }
    try cPointerAfter(p, t, node, depth);
    return node;
}

/// An interface name in `implements`, `extends` or a constraint.
pub fn parsePath(p: *Parser, what: []const u8) Error!ast.Path {
    return typePath(p, what, .interface_name);
}

/// Read a type name through its last segment. Recover dots only in module-shaped paths
/// ending in a type, so the dot in an attached declaration such as `fn ?T.new` stays put.
pub fn typePath(p: *Parser, what: []const u8, place: enum { type_name, interface_name }) Error!ast.Path {
    const first = try p.expect(.ident, what);
    var part = first;
    var path: std.ArrayList(u8) = .empty;
    var segments: u32 = 1;
    var dotted_end: ?usize = null;
    while (true) {
        const sep = p.peek();
        const module = p.text(part);
        if (sep.tag == .dot and dotted_end == null and ast.isSnakeCase(module)) {
            dotted_end = dottedTypeEnd(p, p.pos, p.paren_depth > 0);
        }
        if (sep.tag != .colon_colon and (sep.tag != .dot or dotted_end == null)) break;
        _ = p.advance();
        const c_name = place == .type_name and sep.tag == .colon_colon and dotted_end == null and segments == 1 and std.mem.eql(u8, module, "c");
        if (c_name) p.found.uses_c = true;
        // `std::taskgroup`, read as a name for its error: the block's word is no type.
        part = if (c_name) try p.cWord() else if (place == .type_name and p.isKeyword(p.peek(), "taskgroup")) p.advance() else try p.expect(.ident, "a name after `::`");
        if (dotted_end == p.pos - 1) {
            const full = if (segments > 1) path.items else null;
            const repaired = try repairDottedType(p, first, part, module, full);
            if (place == .type_name and full == null and std.mem.eql(u8, module, "c")) p.found.uses_c = true;
            return repaired;
        }
        if (segments == 1) try path.appendSlice(p.arena, module);
        try path.print(p.arena, "::{s}", .{p.text(part)});
        segments += 1;
        if (c_name) break;
    }
    if (segments == 1 and place == .type_name and ast.isConstantName(p.text(first)))
        try p.found.constant_shaped_types.append(p.arena, first.start);
    return .{ .start = first.start, .text = if (segments == 1) p.text(first) else path.items, .segments = segments };
}

/// Use the name the import binds, or import a module whose full path was written.
/// A bare qualifier with no known binding does not say which module to import.
fn repairDottedType(p: *Parser, first: Token, last: Token, module: []const u8, full: ?[]const u8) !ast.Path {
    const message = diag.module_dot_type;
    var bound: ?[]const u8 = null;
    var taken = false;
    for (p.imports.items) |imp| {
        const binds = std.mem.eql(u8, imp.binds(), module);
        taken = taken or binds;
        if (if (full) |path| std.mem.eql(u8, imp.path, path) else binds) {
            bound = imp.binds();
            break;
        }
    }
    const short = bound orelse module;
    const code = try std.mem.concat(p.arena, u8, &.{ short, "::", p.text(last) });
    try p.found.qualified.append(p.arena, .{
        .at = first.start,
        .module = if (bound != null) short else full orelse short,
        .repair = if (bound != null) .separator else if (full != null and !taken) .add_import else .none,
    });
    if (bound == null) {
        if (full == null) {
            try p.report(first.start, "module-dot", message, try p.diags.print("if `{s}` is a module, import it and write `{s}`", .{ module, code }));
            return .{ .start = first.start, .text = code, .segments = 2 };
        }
        if (taken) {
            try p.report(first.start, "module-dot", message, try p.diags.print("if this path names an importable module, give it an alias and write that alias before `::{s}`", .{p.text(last)}));
            // Do not resolve the unimported path through a different module's binding.
            const path = full.?;
            const qualified = try std.mem.concat(p.arena, u8, &.{ path, "::", p.text(last) });
            return .{ .start = first.start, .text = qualified, .segments = @intCast(std.mem.count(u8, path, "::") + 2) };
        }
    }
    const replace: diag.Piece = .{
        .start = first.start,
        .end = last.end,
        .text = try dottedTypeReplacement(p, .{ first.start, last.end }, short, p.text(last), code),
    };
    if (bound != null) {
        try p.diags.addEdit(p.src, first.start, "module-dot", message, try p.diags.print("write `{s}`", .{code}), try p.arena.dupe(diag.Piece, &.{replace}));
    } else {
        const line = try p.diags.print("import {s}", .{full.?});
        const last_import = if (p.imports.getLastOrNull()) |imp| imp.start else null;
        const insert = try p.src.importPiece(p.arena, last_import, line);
        try p.diags.addEdit(p.src, first.start, "module-dot", message, try p.diags.print("add `{s}` and write `{s}`", .{ line, code }), try p.arena.dupe(diag.Piece, &.{ insert, replace }));
    }
    // The parser knows the spelling, not whether the import and type are valid.
    p.diags.items.items[p.diags.items.items.len - 1].verify_edit = .compile;
    return .{ .start = first.start, .text = code, .segments = 2 };
}

/// When collapsing a path to its binding, carry any interleaved line comments
/// across in order, before the final name. They can only occur inside parentheses.
fn dottedTypeReplacement(p: *Parser, span: [2]u32, short: []const u8, name: []const u8, code: []const u8) ![]const u8 {
    const path = p.src.text[span[0]..span[1]];
    if (std.mem.indexOf(u8, path, "//") == null) return code;
    const leading = p.src.text[p.src.lineSpan(span[0])[0]..span[0]];
    const indent = leading[0 .. leading.len - std.mem.trimStart(u8, leading, " \t").len];
    var out: std.ArrayList(u8) = .empty;
    try out.print(p.arena, "{s}::", .{short});
    var lines = std.mem.splitScalar(u8, path, '\n');
    while (lines.next()) |line| {
        const comment = std.mem.indexOf(u8, line, "//") orelse continue;
        if (line.ptr == path.ptr)
            try out.appendSlice(p.arena, "  ")
        else
            try out.print(p.arena, "\n{s}", .{indent});
        try out.appendSlice(p.arena, std.mem.trimEnd(u8, line[comment..], " \t\r"));
    }
    try out.print(p.arena, "\n{s}{s}", .{ indent, name });
    return out.items;
}

/// From the start of a name, find a dotted type, including a mixed path `a::b.Type`.
pub fn dottedPathEnd(p: *Parser, first: usize) ?usize {
    const multiline = p.paren_depth > 0;
    var part = first;
    while (p.tokens[part].tag == .ident) {
        const sep = if (multiline) p.tokenAfter(part) else part + 1;
        switch (p.tokens[sep].tag) {
            .dot => return if (ast.isSnakeCase(p.text(p.tokens[part]))) dottedTypeEnd(p, sep, multiline) else null,
            .colon_colon => {
                if (!ast.isSnakeCase(p.text(p.tokens[part])) or (part == first and p.isWord(p.tokens[part], "c"))) return null;
                part = if (multiline) p.tokenAfter(sep) else sep + 1;
            },
            else => return null,
        }
    }
    return null;
}

/// From a dot after a module name, find the final type in `module.Type` or `a.b.Type`.
/// A chain ending in a lowercase member is not a type.
pub fn dottedTypeEnd(p: *Parser, dot: usize, multiline: bool) ?usize {
    var sep = dot;
    while (true) {
        const i = if (multiline) p.tokenAfter(sep) else sep + 1;
        const part = p.tokens[i];
        if (part.tag != .ident) return null;
        if (ast.isTypeShaped(p.text(part))) return i;
        if (!ast.isSnakeCase(p.text(part))) return null;
        sep = if (multiline) p.tokenAfter(i) else i + 1;
        if (p.tokens[sep].tag != .dot and p.tokens[sep].tag != .colon_colon) return null;
    }
}

/// C's `void*` and `char*`, the `*` after `node`, the type written from `t` with `depth`
/// `?` before it, where a type ends: reported, and `node` made the pointer.
fn cPointerAfter(p: *Parser, t: Token, node: *TypeNode, depth: usize) !void {
    if ((p.peek().tag != .star and p.peek().tag != .star_star) or node.depth != depth or node.kind != .name) return;
    switch (p.peekNext().tag) {
        .r_paren, .comma, .equal, .l_brace, .greater, .newline, .eof, .bang => {},
        else => return,
    }
    const star = p.advance();
    const void_ = isVoidHabit(node.kind.name);
    const inner = if (void_) try TypeNode.anyPtr(p.arena, 0) else inner: {
        const n = try p.arena.create(TypeNode);
        n.* = node.*;
        n.depth = 0;
        // C's `char*`, `int*`: the type here of the same width, so one edit fixes both.
        for ([_][2][]const u8{ .{ "char", "u8" }, .{ "short", "i16" }, .{ "int", "i32" }, .{ "float", "f32" }, .{ "double", "f64" } }) |row| {
            if (std.mem.eql(u8, n.kind.name, row[0])) n.kind = .{ .name = row[1] };
        }
        const ptr = try p.arena.create(TypeNode);
        ptr.* = .{ .depth = 0, .kind = .{ .pointer = n } };
        break :inner ptr;
    };
    // C's `char**`: a pointer to one, each of which may be null.
    if (star.tag == .star_star) {
        inner.depth = 1;
        node.* = .{ .depth = depth + 1, .kind = .{ .pointer = inner } };
    } else {
        node.* = inner.*;
        node.depth = depth + 1;
    }
    const code = try node.text(p.arena);
    const message = if (star.tag == .star and void_) try p.diags.print("C's `void*` is written `?AnyPtr`, and `{s}` is C's spelling of it", .{p.src.text[t.start..star.end]}) else try p.diags.print("a pointer is written `Ptr<T>`, with `?` before it where it may be null, as C's may: `{s}`", .{code});
    try p.reportPiece(star.start, "c-habit", message, try p.diags.print("write `{s}`", .{code}), .{ t.start, star.end }, code);
}

/// Whether `t`, after `as`, starts a type a cast names: a pointer, written `Ptr<T>` or as
/// C writes one, an optional, a number type, or a bare or qualified type name.
pub fn castType(p: *Parser) bool {
    const multiline = p.paren_depth > 0;
    const first = if (multiline) p.tokenAfter(p.pos) else p.pos + 1;
    const t = p.tokens[first];
    if (t.tag == .star or t.tag == .star_star or t.tag == .question) return true;
    if (t.tag != .ident) return false;
    const name = p.text(t);
    if (std.ascii.isUpper(name[0])) return true;
    for ([_][]const u8{ "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "isize", "usize", "f32", "f64", "bool", "c" }) |n| if (std.mem.eql(u8, name, n)) return true;
    if (!ast.isSnakeCase(name)) return false;
    const sep = if (multiline) p.tokenAfter(first) else first + 1;
    return p.tokens[sep].tag == .colon_colon or dottedPathEnd(p, first) != null;
}

/// Whether `name`, written beside `*`, is C's `void` or another language's word for it.
fn isVoidHabit(name: []const u8) bool {
    for ([_][]const u8{ "void", "c_void", "anyopaque", "c::void", "std::ffi::c_void", "core::ffi::c_void", "libc::c_void", "std::os::raw::c_void" }) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// A type that starts with `[`, with `depth` `?` before it: a slice, `[]T`, or an array,
/// `[N]T`. Zig's `[]const T` is reported, and read as `[]T`; so is Rust's `[T]`, unless
/// `quiet`, as after `&`, which reports it; and Rust's `[T; N]`, read as `[N]T`.
fn bracketType(p: *Parser, depth: usize, what: []const u8, quiet: bool) Error!*TypeNode {
    const open = p.advance();
    const node = try p.arena.create(TypeNode);
    if (p.peek().tag == .r_bracket) {
        _ = p.advance();
        const c = p.peek();
        const is_const = c.tag == .keyword and std.mem.eql(u8, p.text(c), "const");
        if (is_const) _ = p.advance();
        const item = try p.typePrefix(what);
        node.* = .{ .depth = depth, .kind = .{ .slice = item } };
        if (is_const) {
            const shown = try node.text(p.arena);
            try p.reportPiece(c.start, "slice-const", try p.diags.print("a slice has no `const`: `{s}` is read-only already, and a parameter taken `mut {s}` borrows its items to change them", .{ shown, shown }), try p.diags.print("write `{s}`", .{shown}), .{ open.start, p.lastEnd() }, try p.typeAfter(node, depth));
        }
        return node;
    }
    // The `]` that closes the `[`, and what follows it: a type after it makes an array.
    var k = p.pos;
    var nested: usize = 0;
    while (k < p.tokens.len) : (k += 1) switch (p.tokens[k].tag) {
        .l_bracket => nested += 1,
        .r_bracket => if (nested == 0) break else {
            nested -= 1;
        },
        .newline, .eof => break,
        else => {},
    };
    const closed = k < p.tokens.len and p.tokens[k].tag == .r_bracket;
    const after = if (closed and k + 1 < p.tokens.len) p.tokens[k + 1] else p.tokens[p.tokens.len - 1];
    const typed = switch (after.tag) {
        .ident, .question, .l_bracket, .l_paren, .kw_fn, .star, .amp => true,
        .keyword => p.isKeyword(after, "Self") or (p.isKeyword(after, "export") and k + 2 < p.tokens.len and p.tokens[k + 2].tag == .kw_fn),
        else => false,
    };
    if (closed and !typed) {
        // Rust's `[u8]`, and `[u8; 4]`.
        const item = try p.typePrefix(what);
        if (p.peek().tag == .semicolon) {
            _ = p.advance();
            const len = try arrayLength(p);
            node.* = .{ .depth = depth, .kind = .{ .array = .{ .len = len, .item = item } } };
            const shown = try node.text(p.arena);
            try p.reportPiece(open.start, "array-type", try p.diags.print("an array is written with its length in `[]` before the type of its items, as `{s}`", .{shown}), try p.diags.print("write `{s}`", .{shown}), .{ open.start, p.lastEnd() }, try p.typeAfter(node, depth));
            return node;
        }
        _ = try p.expect(.r_bracket, "`]` after the type of the items");
        node.* = .{ .depth = depth, .kind = .{ .slice = item } };
        const shown = try node.text(p.arena);
        if (!quiet) try p.reportPiece(open.start, "slice-type", try p.diags.print("a slice is written with `[]` before the type of its items, as `{s}`", .{shown}), try p.diags.print("write `{s}`", .{shown}), .{ open.start, p.lastEnd() }, try p.typeAfter(node, depth));
        return node;
    }
    const len = try arrayLength(p);
    const item = try p.typePrefix(what);
    node.* = .{ .depth = depth, .kind = .{ .array = .{ .len = len, .item = item } } };
    return node;
}

/// The length of an array type and the `]` after it: an integer literal or a constant's
/// name. Anything else is reported, and read as `1`.
fn arrayLength(p: *Parser) Error![]const u8 {
    const t = p.peek();
    if ((t.tag == .int or t.tag == .ident) and p.peekNext().tag == .r_bracket) {
        _ = p.advance();
        _ = p.advance();
        // `[0644]`, `[0O10]`: as an integer literal anywhere; a span is the checker's.
        const bad = t.tag == .int and switch (lexer.parseInt(p.text(t))) {
            .value, .too_large => false,
            .leading_zero => true,
            .malformed => lexer.spanLiteral(p.text(t)) == .none,
        };
        if (bad) try p.badInt(t, p.text(t));
        return p.text(t);
    }
    while (p.peek().tag != .eof and p.peek().tag != .newline and p.peek().tag != .r_bracket) _ = p.advance();
    const written = p.src.text[t.start..p.tokens[p.pos - 1].end];
    _ = try p.expect(.r_bracket, "`]` after the length of an array");
    try p.report(t.start, "array-length", try p.diags.print("the length of an array is an integer literal or a constant's name, as in `[4]u8` or `[MAX_LEN]u8`, and `{s}` is neither", .{written}), try p.diags.print("declare a constant of it, as `const COUNT: usize = {s}`, and write `[COUNT]T`; for a length known only as the program runs, hold the items in a `List`", .{written}));
    return "1";
}

/// A function type, `fn(T, mut U) R`, from the `fn`, with `depth` `?` before it: the
/// mode and type of each parameter, without names, and the return type, on the line of
/// the `)`. A name before a parameter's type, as `fn(a: u32)`, is reported, and read
/// without it.
pub fn fnType(p: *Parser, depth: usize, exported: bool) Error!*TypeNode {
    _ = p.advance();
    const open = try p.expect(.l_paren, "`(` after `fn`, and the types of the parameters, as in `fn(u32, u32) bool`");
    p.paren_depth += 1;
    const place = p.type_place;
    const field = p.field;
    p.type_place = .other;
    p.field = null;
    var params: std.ArrayList(TypeNode.FnParam) = .empty;
    // The first parameter written with a name.
    var named: ?Token = null;
    while (p.peek().tag != .r_paren) {
        const first = p.peek();
        if (first.tag == .ident and p.peekNext().tag == .colon) {
            _ = p.advance();
            _ = p.advance();
            if (named == null) named = first;
        }
        var mode: ?[]const u8 = null;
        const m = p.peek();
        if (isModeWord(p, m)) {
            _ = p.advance();
            mode = p.text(m);
        }
        try params.append(p.arena, .{ .mode = mode, .type = try p.typeNode("a parameter's type") });
        const next = p.peek();
        if (next.tag != .comma) break;
        _ = p.advance();
    }
    _ = try p.closeParen(open);
    p.paren_depth -= 1;
    // The return type is on the line of the `)`: a newline ends the type.
    try p.returnArrow();
    var ret: ?*TypeNode = null;
    const r = p.tokens[p.pos];
    if (p.startsResult(r)) {
        ret = try p.typeNode("a type");
    }
    p.type_place = place;
    p.field = field;
    const node = try p.arena.create(TypeNode);
    node.* = .{ .depth = depth, .kind = .{ .func = .{ .params = params.items, .ret = ret, .exported = exported } } };
    if (named) |n| {
        var bare = node.*;
        bare.depth = 0;
        try p.report(n.start, "function-type-name", try p.diags.print("a function type has no parameter names, and `{s}` names one: it carries the mode and the type of each parameter", .{p.text(n)}), try p.diags.print("write `{s}`", .{try bare.text(p.arena)}));
    }
    return node;
}

/// Whether `r`, on the line of a function type's `)`, starts its result.
pub fn startsResult(p: *Parser, r: Token) bool {
    return r.tag == .ident or r.tag == .question or r.tag == .l_paren or r.tag == .l_bracket or r.tag == .kw_fn or r.tag == .bang or (r.tag == .keyword and (std.mem.eql(u8, p.text(r), "Self") or std.mem.eql(u8, p.text(r), "export")));
}

/// The last part of a name with a module, as `HandleMap` of `std::HandleMap`.
fn lastSegment(name: []const u8) []const u8 {
    const k = std.mem.lastIndexOf(u8, name, "::") orelse return name;
    return name[k + 2 ..];
}

/// Whether `name` is another language's name for the string type: Rust's `str` and
/// `String`, and the `string` of Go, C# and TypeScript.
fn isStringHabit(name: []const u8) bool {
    for ([_][]const u8{ "str", "String", "string" }) |n| {
        if (std.mem.eql(u8, name, n)) return true;
    }
    return false;
}

/// Whether `word` is another language's mode for a parameter whose value the function
/// takes, or a word for it: Swift's `consuming`, Mojo's `owned`, and `consume`, `sink`
/// and `move`.
pub fn isModeHabit(word: []const u8) bool {
    for ([_][]const u8{ "consume", "consuming", "owned", "sink", "move" }) |n| {
        if (std.mem.eql(u8, word, n)) return true;
    }
    return false;
}

/// Whether `t` can start a type: a name, `?`, `(` or `fn`.
pub fn startsType(t: Token) bool {
    return t.tag == .ident or t.tag == .question or t.tag == .l_paren or t.tag == .kw_fn;
}

/// Reports a reference or a box written as a type, at `at`, before or around
/// `node`, after `outer` of its `?`. In a field it is read as `indirect`, which is what
/// such a field needs.
fn pointerHabit(p: *Parser, at: u32, kind: enum { reference, box_angle, box_paren }, node: *const TypeNode, outer: usize, box: []const u8) !void {
    const shown = try node.text(p.arena);
    var inner = node.*;
    inner.depth -= outer;
    const in = try inner.text(p.arena);
    const q = shown[0..outer];
    const written = switch (kind) {
        .reference => try p.diags.print("{s}&{s}", .{ q, in }),
        .box_angle => try p.diags.print("{s}{s}<{s}>", .{ q, box, in }),
        .box_paren => try p.diags.print("{s}{s}({s})", .{ q, box, in }),
    };
    const code = switch (kind) {
        .reference => "reference-type",
        .box_angle, .box_paren => "box-type",
    };
    if (p.field) |f| {
        p.field_indirect = true;
        if (node.depth > 0) return p.optionalIndirect(at, node);
        const message = switch (kind) {
            .reference => try p.diags.print("a field can't hold a reference, `{s}`: a field that holds its value elsewhere is marked `indirect`, and owns it", .{written}),
            .box_angle, .box_paren => try p.diags.print("there is no `{s}`: a field that holds its value elsewhere is marked `indirect`, with no box to write or open", .{written}),
        };
        return p.report(at, code, message, try p.diags.print("write `{s}: indirect {s}`", .{ f, shown }));
    }
    const message = switch (kind) {
        .reference => try p.diags.print("there are no references, as `{s}`: a parameter borrows its value without one", .{written}),
        .box_angle, .box_paren => try p.diags.print("there is no `{s}`: a value is held in place, and only a field of a struct or a variant is marked `indirect` to hold its value elsewhere", .{written}),
    };
    const fix = if (kind == .reference)
        try p.diags.print("write `{s}`; a parameter the function changes is written `mut {s}`", .{ shown, shown })
    else
        try p.diags.print("write `{s}`", .{shown});
    try p.report(at, code, message, fix);
}

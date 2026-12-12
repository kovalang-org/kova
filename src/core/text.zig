//! Typed text recipes: select from value types and static formatting options,
//! then append to the destination String.
const declAt = @import("../checked.zig").declAt;
const std = @import("std");
const F = @import("../facts.zig");
const G = @import("graph.zig");
const V = @import("values.zig");
const D = @import("descriptor.zig");
const Types = @typeInfo(@TypeOf(V.layout)).@"fn".param_types[0].?;
const Error = std.mem.Allocator.Error;

pub fn isOutput(ty: F.ValueTypeId) bool {
    return ty.source == .string and ty.mode == .write_place;
}

pub const Style = struct {
    form: enum { plain, hex, upper_hex, octal, bin, exp, upper_exp, pointer, no_dot_zero } = .plain,
    align_: enum { none, left, center, right } = .none,
    fill: u21 = ' ',
    plus: bool = false,
    alt: bool = false,
    zero: bool = false,
    width: u32 = 0,
    places: ?u32 = null,
    literal: bool = false,

    pub fn of(spec: anytype) Style {
        return .{
            .form = std.meta.stringToEnum(@FieldType(Style, "form"), @tagName(spec.form)).?,
            .align_ = std.meta.stringToEnum(@FieldType(Style, "align_"), @tagName(spec.align_)).?,
            .fill = spec.fill,
            .plus = spec.plus,
            .alt = spec.alt,
            .zero = spec.zero,
            .width = spec.width,
            .places = spec.places,
            .literal = spec.literal,
        };
    }

    fn hexLiteral(s: Style) bool {
        return s.literal and (s.form == .hex or s.form == .upper_hex);
    }
};

pub const Recipe = union(enum) {
    bytes,
    columns,
    literal_string,
    integer,
    literal_integer,
    radix: struct { base: u8, flags: u8 },
    pointer,
    boolean,
    shortest,
    no_dot_zero,
    fixed,
    exponent: bool,
    integer_exponent: bool,
    aggregate_literal,
    optional: F.ValueTypeId,
    custom: u32,

    /// Whether what it writes is ASCII, a number or a `bool`, so a width counts its bytes;
    /// any other text's width counts terminal columns, which reads the runtime's Unicode
    /// tables.
    pub fn ascii(r: Recipe) bool {
        return switch (r) {
            .integer, .literal_integer, .radix, .pointer, .boolean, .shortest, .no_dot_zero, .fixed, .exponent, .integer_exponent => true,
            .bytes, .columns, .literal_string, .aggregate_literal, .optional, .custom => false,
        };
    }
};

/// Whether an interpolated piece is read at its turn (`V.atTurn`): a later
/// piece may change a primitive's place. A custom format takes its receiver
/// as its formal declares.
pub fn pieceAtTurn(types: Types, ty: F.ValueTypeId, style: Style, dynamic_places: bool) bool {
    const r = recipe(types, .{ .source = ty.source }, style, dynamic_places) orelse return false;
    return r != .custom;
}

pub fn recipe(types: Types, ty: F.ValueTypeId, style: Style, dynamic_places: bool) ?Recipe {
    const shape = F.layout(types, ty);
    if (shape == .address and F.layout(types, shape.address) == .string)
        return recipe(types, shape.address, style, dynamic_places);
    const places = style.places != null or dynamic_places;
    const form = if (style.hexLiteral()) .plain else style.form;
    if (shape == .lane and shape.lane == .scalar) {
        if (ty.source == .f64 or ty.source == .f32) return switch (form) {
            .plain => if (places) .fixed else .shortest,
            .no_dot_zero => if (!places) .no_dot_zero else null,
            .exp, .upper_exp => .{ .exponent = form == .upper_exp },
            else => null,
        };
        if (ty.source.isInt()) return switch (form) {
            .plain => if (places) null else if (style.literal) .literal_integer else .integer,
            .hex, .upper_hex, .octal, .bin => if (places or ty.source.isSigned()) null else .{ .radix = .{
                .base = switch (form) {
                    .bin => 2,
                    .octal => 8,
                    else => 16,
                },
                .flags = @as(u8, @intFromBool(form == .upper_hex)) | (@as(u8, @intFromBool(style.alt)) << 1),
            } },
            .exp, .upper_exp => .{ .integer_exponent = form == .upper_exp },
            else => null,
        };
        if (ty.source == .bool and form == .plain and !places) return .boolean;
    }
    if (shape == .lane and shape.lane == .vector) return if (form == .plain and !places) .aggregate_literal else null;
    if (shape == .raw_pointer and form == .pointer and !places) return .pointer;
    if (form != .plain) return null;
    if (shape == .string) return if (places) .columns else if (style.literal) .literal_string else .bytes;
    if (places) return null;
    if (shape == .optional) return .{ .optional = shape.optional.payload };
    if (shape == .address or shape == .result or shape == .unit or shape == .raw_pointer) return .aggregate_literal;
    if (ty.source.isOptional() or ty.source.isUnion()) return null;
    const decl = declAt(types, ty.source.namedIndex() orelse return null).*;
    if (!style.literal or decl.format_literal) {
        if (decl.format) |function| return .{ .custom = function };
    }
    return .aggregate_literal;
}

pub fn payloadStyle(types: Types, payload: F.ValueTypeId, style: Style) Style {
    return .{ .literal = style.literal or recipe(types, payload, .{}, false) == null };
}

pub const Scope = struct {
    start: ?G.Value = null,
    saved_hex: ?G.Value = null,

    pub fn begin(g: *G.Graph, out: G.Value, style: Style, width: ?G.Value) Error!Scope {
        var scope: Scope = .{};
        if (style.width != 0 or width != null or style.plus or (style.literal and style.alt))
            scope.start = try V.read(g, G.word, try V.itemAddress(g, out, 8)); // String length
        if (style.hexLiteral()) {
            const flags: u8 = 4 | @as(u8, @intFromBool(style.form == .upper_hex)) | (@as(u8, @intFromBool(style.alt)) << 1);
            scope.saved_hex = try result(g, V.signed32, .text_swap_hex, &.{try integer(g, V.signed32, flags)});
        }
        return scope;
    }

    /// `ascii`: what was written is ASCII (`Recipe.ascii`).
    pub fn end(scope: Scope, g: *G.Graph, out: G.Value, style: Style, width: ?G.Value, ascii: bool) Error!void {
        if (scope.saved_hex) |saved| _ = try result(g, V.signed32, .text_swap_hex, &.{saved});
        const start = scope.start orelse return;
        if (style.literal and style.alt) try call(g, .text_pretty, &.{ out, start }) else if (style.plus) try call(g, .text_plus, &.{ out, start });
        if (style.width == 0 and width == null) return;
        const n = width orelse try integer(g, G.word, style.width);
        if (style.zero) return call(g, .text_pad_zeros, &.{ out, start, n, try integer(g, G.word, if (style.alt or style.form == .pointer) 2 else 0) });
        var fill: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(style.fill, &fill) catch unreachable;
        const bytes = try g.a.dupe(u8, fill[0..len]);
        const side: u64 = switch (style.align_) {
            .left => 0,
            .right => 1,
            .center => 2,
            .none => unreachable,
        };
        try call(g, if (ascii) .text_pad else .text_pad_columns, &.{ out, start, n, try integer(g, V.signed32, side), try g.emit(.ptr, .{ .data_addr = bytes }), try integer(g, G.word, len) });
    }
};

pub const Precision = struct {
    static: ?u32 = null,
    dynamic: ?G.Value = null,
    site: ?G.Value = null,

    fn number(p: Precision, g: *G.Graph) Error!G.Value {
        return if (p.dynamic) |n| result(g, V.signed32, .text_places, &.{ n, p.site.? }) else integer(g, V.signed32, p.static orelse std.math.maxInt(u32));
    }
};

pub fn buffer(g: *G.Graph) Error!G.Value {
    return (try D.stringLiteral(g, "")).address;
}

pub fn append(g: *G.Graph, out: G.Value, bytes: []const u8) Error!void {
    try call(g, .text_put, &.{ out, try g.emit(.ptr, .{ .data_addr = bytes }), try integer(g, G.word, bytes.len) });
}

pub fn call(g: *G.Graph, callee: G.Runtime, args: []const G.Value) Error!void {
    try g.effect(.{ .runtime_call = .{ .callee = callee, .args = try g.a.dupe(G.Value, args) } });
}

fn result(g: *G.Graph, lane: G.Ty, callee: G.Runtime, args: []const G.Value) Error!G.Value {
    return g.emit(lane, .{ .runtime_call = .{ .callee = callee, .args = try g.a.dupe(G.Value, args) } });
}

fn integer(g: *G.Graph, lane: G.Ty, bits: u64) Error!G.Value {
    return g.emit(lane, .{ .iconst = bits });
}

pub fn format(g: *G.Graph, types: Types, out: G.Value, value: V.Value, how: Recipe, places: Precision) Error!void {
    switch (how) {
        .bytes => {
            const run = try D.layout(types, value.type).?.project(g, V.address(value));
            try call(g, .text_put, &.{ out, run.items, run.count });
        },
        .columns => try call(g, .text_columns, &.{ out, V.address(value), places.dynamic orelse try integer(g, G.word, places.static.?) }),
        .literal_string => try call(g, .text_lit_string, &.{ out, V.address(value) }),
        .integer, .literal_integer, .integer_exponent => {
            const lane = value.repr.lane;
            const source = g.ty(lane).int;
            const signed: G.Ty = .{ .int = .{ .bits = 64, .signed = true } };
            const word = try g.emit(if (source.signed) signed else G.word, .{ .convert = lane });
            switch (how) {
                .integer => try call(g, if (source.signed) .text_i64 else .text_u64, &.{ out, word }),
                .literal_integer => try call(g, .text_lit_int, &.{ out, try g.emit(G.word, .{ .convert = word }), try integer(g, V.enum_tag, source.bits), try integer(g, .bool_, @intFromBool(source.signed)) }),
                .integer_exponent => |upper| try call(g, .text_exp_int, &.{ out, try g.emit(G.word, .{ .convert = word }), try integer(g, .bool_, @intFromBool(source.signed)), try places.number(g), try integer(g, .bool_, @intFromBool(upper)) }),
                else => unreachable,
            }
        },
        .radix => |x| {
            const lane = value.repr.lane;
            const word = try g.emit(G.word, .{ .convert = lane });
            try call(g, .text_radix, &.{ out, word, try integer(g, V.enum_tag, x.base), try integer(g, V.signed32, x.flags) });
        },
        .pointer => try call(g, .text_pointer, &.{ out, value.repr.lane }),
        .boolean => try call(g, .text_bool, &.{ out, value.repr.lane }),
        .shortest, .no_dot_zero, .fixed, .exponent => {
            // The runtime takes an f32 widened exactly, plus whether its
            // shortest digits are those of an f32.
            const lane = value.repr.lane;
            const single = g.ty(lane) == .f32;
            const wide = if (single) try g.emit(.f64, .{ .numeric_convert = .{ .value = lane } }) else lane;
            const f32_digits = try integer(g, .bool_, @intFromBool(single));
            switch (how) {
                .shortest => if (single)
                    try call(g, .text_float, &.{ out, wide, f32_digits, try integer(g, .bool_, 0) })
                else
                    try call(g, .text_f64, &.{ out, wide }),
                .no_dot_zero => try call(g, .text_float, &.{ out, wide, f32_digits, try integer(g, .bool_, 1) }),
                .fixed => try call(g, .text_fixed, &.{ out, wide, try places.number(g) }),
                .exponent => |upper| try call(g, .text_exp, &.{ out, wide, f32_digits, try places.number(g), try integer(g, .bool_, @intFromBool(upper)) }),
                else => unreachable,
            }
        },
        .custom, .optional, .aggregate_literal => unreachable, // Uses a planned type recipe.
    }
}

pub fn parseFloat(g: *G.Graph, types: Types, dest: F.ValueTypeId, text: V.Value, at: G.Value) Error!V.Home {
    const value = try g.emit(.f64, .{ .runtime_call = .{ .callee = .parse_f64, .args = try g.a.dupe(G.Value, &.{ V.address(text), at }) } });
    // The runtime's NaN is a failed parse, not a present floating payload.
    const present = try g.emit(.bool_, .{ .compare = .{ .op = .eq, .operands = .{ value, value } } });
    return V.optionalLane(g, types, dest, .{ .condition = present }, .{ .value = value });
}

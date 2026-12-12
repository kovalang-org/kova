//! Byte encodings: other languages' functions, bytes formatted as a single number, and
//! numbers passed as a run of bytes. The encoder and decoder live in the encoding's module.

const std = @import("std");
const diag = @import("../../diag.zig");
const ast = @import("../../ast.zig");
const Type = @import("../../checked.zig").Type;
const Signature = @import("../tables.zig").Signature;
const Checker = @import("../../checker.zig").Checker;
const habits = @import("../habits.zig");
const helpers = @import("../helpers.zig");
const strip = helpers.stripParens;
const oneOf = helpers.isOneOf;
const ImportRow = @import("types.zig").ImportRow;

pub const import_rows = [_]ImportRow{
    .{ .names = &.{"std::encoding"}, .fix = .{ .advice = import_fix } },
};

const Codec = enum {
    hex,
    base32,
    base64,
    base64url,

    fn path(codec: Codec) []const u8 {
        return switch (codec) {
            .hex => "std::hex",
            .base32 => "std::base32",
            .base64 => "std::base64",
            .base64url => "std::base64url",
        };
    }
};

const Mode = enum { encode, decode, upper, raw_std, padded_url };
const Job = struct { codec: Codec, mode: Mode };

pub const call_rows = [_]habits.Row{
    .{ .module = "std::hex", .names = &.{ "encodetostring", "encodelower", "encodeupper", "decodestring", "decodetoslice" }, .loose = true, .handler = call },
    .{ .module = "std::base64", .names = &.{ "encodeconfig", "decodeconfig", "encodeurl", "decodeurl", "rawurlencoding" }, .loose = true, .handler = call },
    .{ .qualifiers = &.{ "", "binascii", "base64", "bytes" }, .names = &.{ "hexlify", "unhexlify", "fromhex", "b64encode", "b64decode", "b32encode", "b32decode", "urlsafeb64encode", "urlsafeb64decode", "btoa", "atob" }, .loose = true, .handler = call },
    .{ .qualifiers = &.{ "bytes", "Buffer", "std.fmt", "std.base64.standard.Encoder", "std.base64.standard.Decoder", "std.base64.standard_no_pad.Encoder", "std.base64.standard_no_pad.Decoder", "std.base64.url_safe.Encoder", "std.base64.url_safe.Decoder", "std.base64.url_safe_no_pad.Encoder", "std.base64.url_safe_no_pad.Decoder" }, .handler = call },
    .{ .qualifiers = &.{ "base64.StdEncoding", "base64.RawStdEncoding", "base64.URLEncoding", "base64.RawURLEncoding", "base32.StdEncoding", "STANDARD", "STANDARD_NO_PAD", "URL_SAFE", "URL_SAFE_NO_PAD" }, .names = &.{ "encode", "encodetostring", "decode", "decodestring" }, .loose = true, .handler = call },
};

/// Which encoding and direction the foreign name describes; `Buffer.from` says it in an argument.
fn job(c: *Checker, s: habits.Shape) ?Job {
    const q = if (s.module) |m| c.file.modules.path(m) else s.qualifier;
    const n = s.name;
    const loose = habits.eqlLoose;
    if (oneOf(q, &.{ "hex", "std::hex" })) {
        if (loose(n, "encodetostring") or loose(n, "encodelower")) return .{ .codec = .hex, .mode = .encode };
        if (loose(n, "encodeupper")) return .{ .codec = .hex, .mode = .upper };
        if (loose(n, "decodestring") or loose(n, "decodetoslice")) return .{ .codec = .hex, .mode = .decode };
    }
    if (std.mem.eql(u8, q, "Buffer") and std.mem.eql(u8, n, "from") and s.args.len == 2) {
        return .{ .codec = literalCodec(s.args[1]) orelse return null, .mode = .decode };
    }
    if (std.mem.eql(u8, q, "std.fmt")) {
        if (std.mem.eql(u8, n, "fmtSliceHexLower")) return .{ .codec = .hex, .mode = .encode };
        if (std.mem.eql(u8, n, "hexToBytes")) return .{ .codec = .hex, .mode = .decode };
    }
    if (loose(n, "hexlify")) return .{ .codec = .hex, .mode = .encode };
    if (loose(n, "fromhex") or loose(n, "unhexlify")) return .{ .codec = .hex, .mode = .decode };
    if (loose(n, "b64encode") or loose(n, "btoa")) return .{ .codec = .base64, .mode = .encode };
    if (loose(n, "b64decode") or loose(n, "atob")) return .{ .codec = .base64, .mode = .decode };
    if (loose(n, "b32encode")) return .{ .codec = .base32, .mode = .encode };
    if (loose(n, "b32decode")) return .{ .codec = .base32, .mode = .decode };
    if (loose(n, "urlsafeb64encode")) return .{ .codec = .base64url, .mode = .padded_url };
    if (loose(n, "urlsafeb64decode")) return .{ .codec = .base64url, .mode = .decode };
    if (oneOf(q, &.{ "base64", "std::base64" })) {
        if (loose(n, "encodeconfig")) return .{ .codec = .base64, .mode = .encode };
        if (loose(n, "decodeconfig")) return .{ .codec = .base64, .mode = .decode };
        if (loose(n, "encodeurl") or loose(n, "rawurlencoding")) return .{ .codec = .base64url, .mode = .encode };
        if (loose(n, "decodeurl")) return .{ .codec = .base64url, .mode = .decode };
    }
    if (!(loose(n, "encode") or loose(n, "encodetostring") or loose(n, "decode") or loose(n, "decodestring"))) return null;
    const decode = std.ascii.toLower(n[0]) == 'd';
    if (std.mem.eql(u8, q, "base32.StdEncoding")) return .{ .codec = .base32, .mode = if (decode) .decode else .encode };
    if (oneOf(q, &.{ "base64.StdEncoding", "STANDARD", "std.base64.standard.Encoder", "std.base64.standard.Decoder" })) return .{ .codec = .base64, .mode = if (decode) .decode else .encode };
    if (oneOf(q, &.{ "base64.RawStdEncoding", "STANDARD_NO_PAD", "std.base64.standard_no_pad.Encoder", "std.base64.standard_no_pad.Decoder" })) return .{ .codec = .base64, .mode = if (decode) .decode else .raw_std };
    if (oneOf(q, &.{ "base64.RawURLEncoding", "URL_SAFE_NO_PAD", "std.base64.url_safe_no_pad.Encoder", "std.base64.url_safe_no_pad.Decoder" })) return .{ .codec = .base64url, .mode = if (decode) .decode else .encode };
    if (oneOf(q, &.{ "base64.URLEncoding", "URL_SAFE", "std.base64.url_safe.Encoder", "std.base64.url_safe.Decoder" })) return .{ .codec = .base64url, .mode = if (decode) .decode else .padded_url };
    return null;
}

fn literalCodec(e: *const ast.Expr) ?Codec {
    const s = strip(e).kind;
    if (s != .string) return null;
    inline for (@typeInfo(Codec).@"enum".field_names) |name| {
        if (std.mem.eql(u8, s.string, name)) return @field(Codec, name);
    }
    return null;
}

fn call(c: *Checker, s: habits.Shape) habits.Error!bool {
    if (c.src.in_std) return false;
    const j = job(c, s) orelse return false;
    const buffer = std.mem.eql(u8, s.qualifier, "Buffer");
    var arg: ?[]const u8 = null;
    for (s.args, 0..) |a, i| {
        if (buffer and i == 1) continue;
        const t = try c.argAloneType(a);
        if (i == 0 and (s.args.len == 1 or buffer) and byteArg(a, c, t)) arg = c.source(a);
    }
    try report(c, s.e, s.missingAt(), try s.missing(c), j, arg);
    return true;
}

fn report(c: *Checker, e: *const ast.Expr, at: u32, missing: []const u8, j: Job, arg: ?[]const u8) !void {
    const path = j.codec.path();
    const bind = try c.file.fixModule(c.arena, c.file.modules.find(path).?);
    const name_of_job = if (j.mode == .decode) "decode" else "encode";
    const input = arg orelse if (j.mode == .decode) "text" else "bytes";
    const ordinary = try c.print("{s}::{s}({s})", .{ bind.name, name_of_job, input });
    const msg = try c.print("{s}: {s} lives in `{s}`", .{ missing, if (j.mode == .decode) "decoding text to bytes" else "encoding bytes as text", path });
    const import = try bind.hint(c.arena);
    switch (j.mode) {
        .raw_std => try c.report(at, "encoding-habit", msg, try c.print("write `let padded = {s}`, then `padded.trim_suffix(\"==\").trim_suffix(\"=\")` (add `.clone()` for an owner){s}; decoding already takes unpadded text", .{ ordinary, import })),
        .padded_url => try c.report(at, "encoding-habit", msg, try c.print("write `let t: String = {s}`, `let pad: String = \"=\".repeat((4 - t.len() % 4) % 4)`, then `\"${{t}}${{pad}}\"`{s}", .{ ordinary, import })),
        .upper => {
            const ascii = try c.file.fixModule(c.arena, c.file.modules.find("std::ascii").?);
            const text = try c.print("{s}::upper({s})", .{ ascii.name, ordinary });
            // An edit can add only one import; a recipe names both if neither is present.
            if (arg == null or (!bind.imported and !ascii.imported)) {
                try c.report(at, "encoding-habit", msg, try c.print("write `{s}`{s}{s}", .{ text, import, try ascii.hint(c.arena) }));
            } else {
                const needed = if (bind.imported) ascii else bind;
                try c.reportEdit(at, "encoding-habit", msg, .{ .start = e.start, .end = e.end, .text = text, .import = needed.path });
            }
        },
        .encode, .decode => {
            const note = if (j.mode == .decode) "; handle its `std::DecodeError` or pass it up with `try` where the function returns that error" else "";
            // Returning plain bytes needs a branch the writer supplies, not just a new call.
            const result_needs_handling = j.mode == .decode and if (c.statement.alone) |a| blk: {
                if (strip(a.e) != e) break :blk false;
                if (!a.ret) break :blk true;
                const result = if (c.sig) |sig| sig.ret orelse .void else .void;
                break :blk !result.isUnion() or !c.isStdType(result.unionError(), "std::DecodeError");
            } else false;
            if (arg == null or result_needs_handling) {
                return c.report(at, "encoding-habit", msg, try c.print("write `{s}`{s}{s}", .{ ordinary, import, note }));
            }
            const replacement: diag.Piece = .{ .start = e.start, .end = e.end, .text = ordinary };
            if (try bind.importLine(c.arena)) |line| if (try c.file.replaceUnusedImport(c.arena, replacement, line)) |swap| {
                return c.reportFix(at, "encoding-habit", msg, .{
                    .text = try c.print("write `{s}` and replace `{s}` with `{s}`{s}", .{ ordinary, swap.old_line, line, note }),
                    .edit = swap.edit,
                });
            };
            try c.reportEdit(at, "encoding-habit", msg, .{ .start = e.start, .end = e.end, .text = ordinary, .import = path, .note = note });
        },
    }
}

/// Node's `Buffer.from(b).toString("hex")` names the encoding in the outer call; catch it
/// before checking the receiver, which would reject `Buffer.from` on its own.
pub fn bufferString(c: *Checker, e: *const ast.Expr) !bool {
    if (c.src.in_std) return false;
    const m = e.kind.method_call;
    if (!std.mem.eql(u8, m.name.text, "toString") or m.args.len != 1) return false;
    const codec = literalCodec(m.args[0]) orelse return false;
    const inner = strip(m.object);
    if (inner.kind != .method_call) return false;
    const s = habits.Shape.dot(c, inner) orelse return false;
    if (!std.mem.eql(u8, s.qualifier, "Buffer") or c.file.bindsName("Buffer") or c.namesType("Buffer") or !std.mem.eql(u8, s.name, "from") or s.args.len != 1) return false;
    const t = try c.argAloneType(s.args[0]);
    try report(c, e, e.start, "there is no `Buffer.from(…).toString(…)`", .{ .codec = codec, .mode = .encode }, if (byteArg(s.args[0], c, t)) c.source(s.args[0]) else null);
    return true;
}

fn byteRun(c: *Checker, t: Type) bool {
    return (c.table.list.sliceItem(t) orelse c.table.list.itemsOf(t) orelse return false) == .u8;
}

fn byteArg(e: *const ast.Expr, c: *Checker, t: Type) bool {
    const kind = strip(e).kind;
    return kind != .borrow_mut and kind != .give and (t == .string or byteRun(c, t));
}

pub const value_rows = [_]habits.ValueRow{ .{ .handler = hexMethod }, .{ .handler = digestText, .found = true } };

fn hexMethod(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    if (c.src.in_std) return false;
    const m = e.kind.method_call;
    const name = m.name.text;
    if ((m.args.len == 0 and std.mem.eql(u8, name, "hex")) or (m.args.len == 1 and std.mem.eql(u8, name, "toString"))) {
        if (!byteRun(c, t) and t != .string) return false;
        const codec = if (m.args.len == 0) Codec.hex else literalCodec(m.args[0]) orelse return false;
        const receiver = c.source(m.object);
        try report(c, e, m.name.start, try c.print("`{s}` has no function `{s}`", .{ receiver, name }), .{ .codec = codec, .mode = .encode }, receiver);
        return true;
    }
    return false;
}

/// Python's `h.hexdigest()` and Node's `h.digest("hex")` on a value whose `digest()` gives
/// bytes: Node's is that function given an argument, so the row is tried on a found one.
fn digestText(c: *Checker, e: *const ast.Expr, t: Type) habits.Error!bool {
    if (c.src.in_std) return false;
    const m = e.kind.method_call;
    const name = m.name.text;
    const hexdigest = m.args.len == 0 and std.mem.eql(u8, name, "hexdigest");
    const digest_hex = m.args.len == 1 and std.mem.eql(u8, name, "digest") and literalCodec(m.args[0]) == .hex;
    if (!hexdigest and !digest_hex) return false;
    const named = t.namedIndex() orelse return false;
    const digest = c.table.findAttached(named, "digest") orelse return false;
    if (c.table.sigAt(digest).params.len != 1 or !byteRun(c, c.table.sigAt(digest).ret orelse return false)) return false;
    if (hexdigest and c.table.findAttached(named, name) != null) return false;
    const receiver = c.source(m.object);
    try report(c, e, m.name.start, "a byte digest and its text are separate", .{ .codec = .hex, .mode = .encode }, try c.print("{s}.digest()", .{receiver}));
    return true;
}

// An untyped literal would be rejected before it can reach the argument mismatch hook.
pub const args_rows = [_]habits.ArgsRow{.{ .functions = &.{"hex::encode"}, .handler = literalHex }};

fn literalHex(c: *Checker, a: habits.Args) habits.Error!bool {
    if (a.args.len != 1) return false;
    const arg = strip(a.args[0]);
    if (arg.kind != .int or arg.kind.int.c != null) return false;
    const n = arg.kind.int;
    const x = c.source(a.args[0]);
    const value = if (!n.negative)
        try c.print("u64({s})", .{x})
    else if (n.magnitude <= @as(u64, 1) << 63)
        try c.print("u64.wrap(i64({s}))", .{x})
    else {
        try c.report(arg.start, "hex-integer", hex_integer_message, "interpolate an integer that fits a type, as `\"${u64(42):x}\"`; this number is below `i64.MIN`");
        return true;
    };
    try reportInteger(c, a.e, arg, value, 16);
    return true;
}

/// An already-checked argument of `hex::encode` turned out to be one integer, not bytes.
pub fn integerHex(c: *Checker, e: *const ast.Expr, sig: Signature, arg: *const ast.Expr, t: Type) !bool {
    if (!t.isInt() or !sig.src.in_std or !std.mem.eql(u8, sig.name, "hex::encode")) return false;
    const x = c.source(arg);
    const u = switch (t) {
        .i8 => "u8",
        .i16 => "u16",
        .i32 => "u32",
        .i64 => "u64",
        .isize => "usize",
        else => null,
    };
    const value = if (u) |word| try c.print("{s}.wrap({s})", .{ word, x }) else x;
    const width: u8 = switch (t) {
        .u8, .i8 => 2,
        .u16, .i16 => 4,
        .u32, .i32 => 8,
        else => 16,
    };
    try reportInteger(c, e, arg, value, width);
    return true;
}

const hex_integer_message = "`hex::encode` takes bytes; an integer is written in hex by interpolation";

fn reportInteger(c: *Checker, e: *const ast.Expr, arg: *const ast.Expr, value: []const u8, width: u8) !void {
    try c.reportEdit(arg.start, "hex-integer", hex_integer_message, .{
        .start = e.start,
        .end = e.end,
        .text = try c.print("\"${{{s}:x}}\"", .{value}),
        .note = try c.print(", or `\"${{{s}:0{d}x}}\"` for the integer's full width", .{ value, width }),
    });
}

/// `:x` writes an integer; a run of bytes keeps two digits per byte via `hex::encode`.
pub fn formatHex(c: *Checker, e: *const ast.Expr, t: Type, at: u32, end: u32) !bool {
    if (!byteRun(c, t)) return false;
    const hex = try c.file.fixModule(c.arena, c.file.modules.find(Codec.hex.path()).?);
    const text = try c.print("{s}::encode({s})", .{ hex.name, c.source(e) });
    try c.reportEdit(at, "hex-bytes", "`x` writes one unsigned integer in hex; bytes are written two digits at a time by `hex::encode`", .{
        .start = e.start,
        .end = end,
        .text = text,
        .lead = "interpolate the result of ",
        .note = " inside `${…}`",
        .import = hex.path,
    });
    return true;
}

pub const import_fix = "import the encoding by name: `std::hex`, `std::base64`, `std::base64url` or `std::base32`, each with `encode(bytes)` and `decode(text)`";

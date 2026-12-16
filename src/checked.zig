//! The checked tree: what the checker produces and lowering consumes. Every expression
//! carries its type, and every operation that can panic carries its source location.

const std = @import("std");
const C = @This();
const c_header = @import("c_header_table.zig");
const pointer_bits = @import("target.zig").pointer_bits;
const max_size = @import("target.zig").max_size;
pub const BinOp = @import("ast.zig").BinOp;
pub const Spec = @import("ast.zig").Spec;

/// A number type, `bool`, `String`, or a struct or an enum of the module: type `i` of
/// `Module.types` is `Type.ofNamed(i)`, past the named values. Only `Module.types` gives its
/// name. Those the module declares come first, then the type parameters and the instances
/// of generic types. An optional of any of these is the same number with the count of its `?` in
/// the next byte, so `??u8` needs no table: its item is `?u8`, whose item is `u8`.
///
/// A value or an error, `T!E`, is `T` with the index of `E`, plus one, in the three bytes
/// above that, and an optional of it, as `?(T!E)`, has the count of its `?` in the top
/// byte. So no type needs a table, and a body can make any of them.
pub const Type = enum(u64) {
    u8,
    u16,
    u32,
    u64,
    usize,
    i8,
    i16,
    i32,
    i64,
    isize,
    f32,
    f64,
    bool,
    /// `String`: bytes it owns, or the bytes of a literal, which nothing owns.
    string,
    /// The SIMD vectors, lane type × count, 128 and 256 bits (design/expressions.md, SIMD
    /// vectors): plain data, as a number is, with operators lane by lane (`vectors`).
    f32x4,
    f32x8,
    f64x2,
    f64x4,
    i8x16,
    i8x32,
    u8x16,
    u8x32,
    i16x8,
    i16x16,
    u16x8,
    u16x16,
    i32x4,
    i32x8,
    u32x4,
    u32x8,
    i64x2,
    i64x4,
    u64x2,
    u64x4,
    /// A vector's comparison gives a mask, one `bool` per lane, named by the lane's width
    /// and the count: `f32x8`, `i32x8` and `u32x8` share `mask32x8`.
    mask8x16,
    mask8x32,
    mask16x8,
    mask16x16,
    mask32x4,
    mask32x8,
    mask64x2,
    mask64x4,
    /// The value side of `!E`, which holds none, and what an `AnyPtr` points to, C's
    /// `void`. Nothing is written with this type: it has no spelling.
    void,
    /// The type of an expression that already has an error. It meets every check silently,
    /// so one mistake gives one error. It never reaches lowering.
    err,
    _,

    const first_named = @backingInt(Type.err) + 1;
    const depth_shift = 24;
    const error_shift = 32;
    const outer_shift = 56;

    /// The most `?` a type has, around a `T!E` or not: each count is a byte. What makes a
    /// type checks it first, the type written (`Written.resolve`) and the type argument
    /// given (`Types.subst`), so `optional` never carries into the field above.
    pub const max_depth = 255;

    pub fn ofNamed(i: u32) Type {
        // Three bytes, as the index of an error type: 16 million types, which no module nears.
        std.debug.assert(first_named + i < 1 << depth_shift);
        return @fromBackingInt(first_named + i);
    }

    /// The index of a struct or an enum in `Module.types`, or null for any other type, an
    /// optional of a struct included.
    pub fn namedIndex(t: Type) ?u32 {
        const n = @backingInt(t);
        if (n >> depth_shift != 0 or n < first_named) return null;
        return @intCast(n - first_named);
    }

    /// Whether `T!E` is in it: it is one, or an optional of one.
    fn hasUnion(t: Type) bool {
        return (@backingInt(t) >> error_shift) & 0xFF_FFFF != 0;
    }

    /// Whether it is a value or an error, `T!E`, and not an optional of one.
    pub fn isUnion(t: Type) bool {
        return t.hasUnion() and !t.isOptional();
    }

    /// `value!E`, where `E` is the struct or enum `err`. A type with an error stays one.
    pub fn errorUnion(value: Type, err: Type) Type {
        if (value == .err or err == .err) return .err;
        std.debug.assert(!value.hasUnion());
        return @fromBackingInt(@backingInt(value) | (@as(u64, err.namedIndex().? + 1) << error_shift));
    }

    /// The `T` of a `T!E`.
    pub fn unionValue(t: Type) Type {
        std.debug.assert(t.isUnion());
        return @fromBackingInt(@backingInt(t) & ((1 << error_shift) - 1));
    }

    /// The `E` of a `T!E`.
    pub fn unionError(t: Type) Type {
        std.debug.assert(t.isUnion());
        return ofNamed(@intCast((@backingInt(t) >> error_shift) - 1));
    }

    /// The number of `?` before the type: 0 for a type that is not optional. For an
    /// optional of a `T!E`, those outside it.
    pub fn depth(t: Type) u8 {
        if (t.hasUnion()) return @intCast(@backingInt(t) >> outer_shift);
        return @intCast((@backingInt(t) >> depth_shift) & 0xFF);
    }

    pub fn isOptional(t: Type) bool {
        return t.depth() > 0;
    }

    fn shift(t: Type) u6 {
        return if (t.hasUnion()) outer_shift else depth_shift;
    }

    /// `?t`. The error type stays the error type.
    pub fn optional(t: Type) Type {
        if (t == .err) return .err;
        std.debug.assert(t.depth() < max_depth);
        return @fromBackingInt(@backingInt(t) + (@as(u64, 1) << t.shift()));
    }

    /// What an optional holds when it is not null: `?u8` for `??u8`.
    pub fn item(t: Type) Type {
        std.debug.assert(t.isOptional());
        return @fromBackingInt(@backingInt(t) - (@as(u64, 1) << t.shift()));
    }

    /// The type with every `?` taken off: `u8` for `??u8`, and `u8!E` for `?(u8!E)`.
    pub fn base(t: Type) Type {
        return @fromBackingInt(@backingInt(t) & ((@as(u64, 1) << t.shift()) - 1));
    }

    pub const integers = [_]Type{ .u8, .u16, .u32, .u64, .usize, .i8, .i16, .i32, .i64, .isize };

    pub const floats = [_]Type{ .f32, .f64 };

    pub const vectors = [_]Type{ .f32x4, .f32x8, .f64x2, .f64x4, .i8x16, .i8x32, .u8x16, .u8x32, .i16x8, .i16x16, .u16x8, .u16x16, .i32x4, .i32x8, .u32x4, .u32x8, .i64x2, .i64x4, .u64x2, .u64x4 };

    pub const masks = [_]Type{ .mask8x16, .mask8x32, .mask16x8, .mask16x16, .mask32x4, .mask32x8, .mask64x2, .mask64x4 };

    /// A type a name alone gives, with no declaration: a number type, `bool`, a vector or a
    /// mask.
    pub fn fromName(name: []const u8) ?Type {
        return by_name.get(name);
    }

    const by_name: std.StaticStringMap(Type) = .initComptime(by_name: {
        const all = integers ++ floats ++ [_]Type{.bool} ++ vectors ++ masks;
        var list: [all.len]struct { []const u8, Type } = undefined;
        for (all, &list) |t, *e| e.* = .{ @tagName(t), t };
        break :by_name list;
    });

    pub fn isInt(t: Type) bool {
        return switch (t) {
            .u8, .u16, .u32, .u64, .usize, .i8, .i16, .i32, .i64, .isize => true,
            else => false,
        };
    }

    pub fn isFloat(t: Type) bool {
        return t == .f32 or t == .f64;
    }

    /// An integer or a float.
    pub fn isNumber(t: Type) bool {
        return t.isInt() or t.isFloat();
    }

    /// A SIMD vector, as `f32x8`; not its mask.
    pub fn isVector(t: Type) bool {
        return @backingInt(t) >= @backingInt(Type.f32x4) and @backingInt(t) <= @backingInt(Type.u64x4);
    }

    /// The mask of a vector's comparison, as `mask32x8`.
    pub fn isMask(t: Type) bool {
        return @backingInt(t) >= @backingInt(Type.mask8x16) and @backingInt(t) <= @backingInt(Type.mask64x4);
    }

    /// A vector or a mask: what works lane by lane.
    pub fn isLanes(t: Type) bool {
        return t.isVector() or t.isMask();
    }

    /// The type of one lane of a vector, `f32` of `f32x8`; of a mask, the unsigned integer
    /// of its lane's width, which no program sees.
    pub fn lane(t: Type) Type {
        const name = @tagName(t);
        const x = std.mem.indexOfScalar(u8, name, 'x').?;
        if (t.isMask()) return switch (std.fmt.parseInt(u8, name["mask".len..x], 10) catch unreachable) {
            8 => .u8,
            16 => .u16,
            32 => .u32,
            else => .u64,
        };
        return fromName(name[0..x]).?;
    }

    /// The number of lanes of a vector or a mask: 8 of `f32x8`.
    pub fn laneCount(t: Type) u8 {
        const name = @tagName(t);
        return std.fmt.parseInt(u8, name[std.mem.indexOfScalar(u8, name, 'x').? + 1 ..], 10) catch unreachable;
    }

    /// The mask a comparison of vector `t` gives, one lane of the same width per lane:
    /// `mask32x8` of `f32x8`, `i32x8` and `u32x8`.
    pub fn maskOf(t: Type) Type {
        const width: u8 = switch (t.lane()) {
            .u8, .i8 => 8,
            .u16, .i16 => 16,
            .u32, .i32, .f32 => 32,
            else => 64,
        };
        var buf: [16]u8 = undefined;
        return fromName(std.fmt.bufPrint(&buf, "mask{d}x{d}", .{ width, t.laneCount() }) catch unreachable).?;
    }

    /// Of integers only: a float is neither signed nor unsigned here.
    pub fn isSigned(t: Type) bool {
        return switch (t) {
            .i8, .i16, .i32, .i64, .isize => true,
            else => false,
        };
    }

    /// The fixed-width integer of this width and sign, if Kova has one.
    pub fn intOf(width: u16, signed: bool) ?Type {
        return switch (width) {
            8 => if (signed) .i8 else .u8,
            16 => if (signed) .i16 else .u16,
            32 => if (signed) .i32 else .u32,
            64 => if (signed) .i64 else .u64,
            else => null,
        };
    }

    /// `usize` and `isize` are a pointer's width, `targets.pointer_bits`.
    pub fn bits(t: Type) u8 {
        return switch (t) {
            .u8, .i8 => 8,
            .u16, .i16 => 16,
            .u32, .i32 => 32,
            .u64, .i64 => 64,
            .usize, .isize => pointer_bits,
            else => unreachable,
        };
    }

    /// The type of `t`'s bits, or of the float made of them (`f64.to_bits(x)`,
    /// `f64.from_bits(n)`): a float and the unsigned integer of its width, `u64` and `f64`,
    /// `u32` and `f32`; null for any other type.
    pub fn bitsPair(t: Type) ?Type {
        return switch (t) {
            .u64 => .f64,
            .f64 => .u64,
            .u32 => .f32,
            .f32 => .u32,
            else => null,
        };
    }

    pub fn min(t: Type) i128 {
        if (!t.isSigned()) return 0;
        return -(@as(i128, 1) << @intCast(t.bits() - 1));
    }

    pub fn max(t: Type) i128 {
        if (!t.isSigned()) return (@as(i128, 1) << @intCast(t.bits())) - 1;
        return (@as(i128, 1) << @intCast(t.bits() - 1)) - 1;
    }

    /// Whether every value of `from` is a value of `to`.
    pub fn holdsAll(to: Type, from: Type) bool {
        return to.min() <= from.min() and from.max() <= to.max();
    }
};

test "optional types" {
    const t = std.testing;
    const p = Type.ofNamed(3);
    try t.expect(!Type.u8.isOptional());
    try t.expectEqual(Type.u8, Type.u8.optional().item());
    try t.expectEqual(2, Type.u8.optional().optional().depth());
    try t.expectEqual(Type.u8, Type.u8.optional().optional().base());
    try t.expect(Type.u8.optional() != Type.u8.optional().optional());
    try t.expectEqual(3, p.namedIndex().?);
    try t.expect(p.optional().namedIndex() == null);
    try t.expectEqual(3, p.optional().base().namedIndex().?);
    try t.expect(!Type.u8.optional().isInt());
    try t.expectEqual(Type.err, Type.err.optional());
    // `?u8!P` and `?(u8!P)`.
    const opt_value = Type.errorUnion(Type.u8.optional(), p);
    try t.expect(opt_value.isUnion() and !opt_value.isOptional());
    try t.expectEqual(Type.u8.optional(), opt_value.unionValue());
    try t.expectEqual(p, opt_value.unionError());
    try t.expect(opt_value.namedIndex() == null);
    const result = Type.errorUnion(.u8, p).optional();
    try t.expect(result.isOptional() and !result.isUnion());
    try t.expectEqual(1, result.depth());
    try t.expectEqual(Type.errorUnion(.u8, p), result.item());
    try t.expectEqual(Type.errorUnion(.u8, p), result.base());
    try t.expect(Type.errorUnion(.u8, p) != opt_value);
    try t.expectEqual(Type.err, Type.errorUnion(.err, p));
}

pub const Loc = @import("diag.zig").Loc;

pub const Module = struct {
    pack: ?*const @import("std_pack.zig").Installed = null,
    /// Every struct and enum of the module, in the order they are declared.
    types: Decls,
    /// Every function of the module. A call names one by its index here.
    functions: Functions,
    tests: []Test,
    /// `fn main`, by index in `functions`, which a program starts at; null
    /// when the module has none.
    main: ?u32 = null,
    /// The table of each type borrowed as each interface it implements.
    tables: []const Table = &.{},
    /// `std`'s hash helpers for lowering; null without `std`.
    hashing: ?Hashing = null,
    /// Each function value that stands for a function type taking with `own` what the
    /// function borrows, or borrowing what it takes with `own`, plain data of a type
    /// argument's: the function, by index in `functions`, and the type. Its value is the
    /// address of a function written for it, which calls the function, then drops each
    /// argument of the first kind; one of the second it gives a copy.
    thunks: []const Thunk = &.{},
    /// Each named function given an entry of an `export fn` type, once for each type.
    fn_entries: []const FnEntry = &.{},
    /// The `c.h` of each package that uses one.
    c_headers: []const CHeader = &.{},
    /// Each `export const` of a public module of the package, which the library's header
    /// defines, in the order declared.
    constants: []const ExportConst = &.{},

    pub inline fn functionAt(m: *const Module, i: usize) *const Function {
        return functionRow(&m.functions, i);
    }

    pub inline fn functionCount(m: *const Module) usize {
        return m.functions.count();
    }

    pub inline fn firstLocal(m: *const Module) usize {
        return m.functions.frozen.len;
    }
    pub inline fn localFunctions(m: *const Module) []const Function {
        return functionRows(&m.functions);
    }
    pub inline fn libraryFunctions(m: *const Module) []const Function {
        return m.functions.materialized();
    }

    pub inline fn typeAt(m: *const Module, i: usize) *const TypeDecl {
        return declAt(m.types, i);
    }

    /// Pass the slice on to layout and lowering helpers. Taking it isn't a
    /// read of every declaration: the helpers read individual rows via declAt.
    pub inline fn typeDecls(m: *const Module) Decls {
        return m.types;
    }
};

/// Checking and lowering are serial, even across a fresh stack (the calling
/// thread waits). The current key must follow that stack switch. Outside a
/// body, and when not auditing, there is no current key.
pub const Reads = struct {
    pub const Kind = enum { info, sig, constant, function, decl };
    pub const Proofs = std.EnumArray(Kind, std.ArrayList(?*const Reads));
    pub var current: ?*Reads = null;
    pub const cross_check = @import("builtin").mode == .debug;

    // Vertices in fingerprint order: types, signatures, constants.
    set: std.DynamicBitSetUnmanaged,
    eager: if (cross_check) std.DynamicBitSetUnmanaged else void = undefined,
    n_types: usize,
    n_sigs: usize,
    count: u64 = 0,
    // A proof of a construction is good for this scope only. Nested scopes
    // can displace it, never inherit it. Keep these separate from the graph:
    // a construction does not make its index a new root.
    proofs: *Proofs,
    // Pass one word even to the fallback: taking an optional by address
    // otherwise spills the index and its tag before the guard.
    fallback: *const fn (*Reads, Kind, usize) void,
    pub const scan = std.math.maxInt(usize);

    /// A null index means a scan. Only scans, constructed types, instances
    /// and possible misses need to consult the rest of the body key.
    pub inline fn note(comptime kind: Kind, i: ?usize) void {
        if (current) |r| {
            @branchHint(.unlikely);
            r.record(kind, i orelse scan);
        }
    }

    noinline fn record(r: *Reads, comptime kind: Kind, index: usize) void {
        r.count += 1;
        if (index != scan and r.covers(kind, index)) {
            if (cross_check) std.debug.assert(r.coveredBy(r.eager, kind, index));
            return;
        }
        if (cross_check or !r.proved(kind, index)) r.fallback(r, kind, index);
    }

    pub fn proved(r: *const Reads, kind: Kind, index: usize) bool {
        if (kind == .sig or kind == .constant) return false;
        const rows = r.proofs.get(kind).items;
        return index < rows.len and rows[index] == r;
    }

    pub fn covers(r: *const Reads, kind: Kind, index: usize) bool {
        return r.coveredBy(r.set, kind, index);
    }

    fn coveredBy(r: *const Reads, set: std.DynamicBitSetUnmanaged, kind: Kind, index: usize) bool {
        return switch (kind) {
            .info, .decl => index < r.n_types and set.isSet(index),
            .sig => set.isSet(r.n_types + index),
            .function => index < r.n_sigs and set.isSet(r.n_types + index),
            .constant => set.isSet(r.n_types + r.n_sigs + index),
        };
    }
};

/// A closed run has stable addresses even when first read out of order.
/// Source runs are already populated; an installed run fills each slot at
/// most once, shared across serial checks and speculative jobs.
pub fn Frozen(comptime T: type) type {
    return struct {
        ptr: [*]const T = &.{},
        len: usize = 0,
        demand: ?*const Demand = null,

        pub const Demand = struct {
            context: *anyopaque,
            ready: []bool,
            fill: *const fn (*anyopaque, usize, *T) void,
        };

        pub fn of(items: []const T) @This() {
            return .{ .ptr = items.ptr, .len = items.len };
        }

        pub fn until(rows: @This(), end: usize) @This() {
            std.debug.assert(end <= rows.len);
            return .{ .ptr = rows.ptr, .len = end, .demand = rows.demand };
        }

        pub inline fn get(rows: @This(), i: usize) *const T {
            const slot = &rows.ptr[0..rows.len][i];
            if (rows.demand) |d| if (!d.ready[i]) {
                d.fill(d.context, i, @constCast(slot));
                d.ready[i] = true;
            };
            return slot;
        }

        pub fn all(rows: @This()) []const T {
            if (rows.demand != null) for (0..rows.len) |i| {
                _ = rows.get(i);
            };
            return rows.ptr[0..rows.len];
        }
    };
}

/// Library stubs stay shared, including the parameter ABI of dispatch slots.
/// Only demanded bodies get a writable copy. Instances append in the same ID
/// space, without moving or copying the prefix.
pub const Functions = struct {
    frozen: Frozen(Function) = .{},
    changed: std.AutoArrayHashMapUnmanaged(u32, Function) = .empty,
    local: std.ArrayList(Function) = .empty,

    pub fn count(f: *const Functions) usize {
        return f.frozen.len + f.local.items.len;
    }
    pub fn materialized(f: *const Functions) []Function {
        Reads.note(.function, null);
        return f.changed.values();
    }
    pub fn edit(f: *Functions, a: std.mem.Allocator, i: usize) !*Function {
        Reads.note(.function, i);
        if (i >= f.frozen.len) return &f.local.items[i - f.frozen.len];
        const item = try f.changed.getOrPut(a, @intCast(i));
        if (!item.found_existing) item.value_ptr.* = f.frozen.get(i).*;
        return item.value_ptr;
    }
};

pub inline fn functionRow(functions: *const Functions, i: usize) *const Function {
    Reads.note(.function, i);
    if (i >= functions.frozen.len) return &functions.local.items[i - functions.frozen.len];
    return functions.changed.getPtr(@intCast(i)) orelse functions.frozen.get(i);
}

pub inline fn functionRows(functions: *const Functions) []Function {
    Reads.note(.function, null);
    return functions.local.items;
}

/// Shared layouts are complete before any package is collected. Only a
/// type used in this image needs a private row for its selected helpers.
pub const Decls = struct {
    frozen: Frozen(TypeDecl) = .{},
    local: []const TypeDecl = &.{},
    len: usize = 0,
    changed: ?*Changes = null,
    const Changes = std.AutoHashMapUnmanaged(u32, TypeDecl);

    pub fn init(rows: []const TypeDecl) Decls {
        return .{ .local = rows, .len = rows.len };
    }
    pub fn edit(d: *Decls, a: std.mem.Allocator, i: u32) !*TypeDecl {
        Reads.note(.decl, i);
        if (i >= d.frozen.len) return @constCast(&d.local[i - d.frozen.len]);
        if (d.changed == null) {
            d.changed = try a.create(Changes);
            d.changed.?.* = .empty;
        }
        const item = try d.changed.?.getOrPut(a, i);
        if (!item.found_existing) item.value_ptr.* = d.frozen.get(i).*;
        return item.value_ptr;
    }
};

pub inline fn declAt(types: Decls, i: usize) *const TypeDecl {
    Reads.note(.decl, i);
    if (i >= types.frozen.len) return &types.local[i - types.frozen.len];
    if (types.changed) |map| if (map.getPtr(@intCast(i))) |row| return row;
    return types.frozen.get(i);
}

/// An `export const` (design/c-abi.md, Being called from C): an integer of a fixed width,
/// which the header defines under its name, `#define RING_NO_BUFFER (-INT32_C(1))`.
pub const ExportConst = struct {
    name: []const u8,
    /// `i8` to `i64` or `u8` to `u64`.
    type: Type,
    value: i128,
    /// Written as a literal in hex, as `0xFF00`, which the header writes in hex too.
    hex: bool = false,
    /// The comment lines directly above the declaration, each from its `//`, which the
    /// header repeats.
    doc: []const []const u8,
};

/// A package's `c.h` in a build: one for each package a file of which imports `c`.
pub const Header = struct {
    /// What the C names of its functions start with, after `kova_c_`: the package's name,
    /// empty with no manifest.
    prefix: []const u8,
    /// Its path, absolute, which the side file includes.
    path: []const u8,
    /// As messages name it: `c.h`, or a dependency's `json@1.2.0/c.h`.
    shown: []const u8,
    /// The dependency it is of; null for the package being built's.
    dep: ?@import("diag.zig").PackageId = null,
    /// Null when the package has none.
    table: ?c_header.Table,
    /// Each `c::` name the side file asserts, in the order first used. False for a
    /// name reached only by a named adapter in the side file: no program extern.
    used: std.StringArrayHashMapUnmanaged(bool) = .empty,
    /// Each field the program reaches through a `#define` of `c.h`, `st.st_mtime`: the side
    /// file asserts it through the macro's own name. The checker adds to it.
    macro_fields: std.ArrayListUnmanaged(MacroField) = .empty,
    /// Each `export fn`, by its index in the checker's signatures, passed where C takes a
    /// pointer to a function of `type`, once for each: the image defines its entry of
    /// that type (see `checker/c_callbacks.zig`). The checker adds to it.
    callbacks: std.ArrayListUnmanaged(Callback) = .empty,
    pointer_calls: std.ArrayListUnmanaged(PointerCall) = .empty,

    /// The header as read, for another check: none of what a check adds (`used`,
    /// `macro_fields`, `callbacks`, `pointer_calls`; a callback's index is of its own check's signatures), over
    /// the same `table`, which a check only reads.
    pub fn fresh(h: *const Header) Header {
        return .{ .prefix = h.prefix, .path = h.path, .shown = h.shown, .dep = h.dep, .table = h.table };
    }
};

/// A field reached through macro `name`, of record `holder` as C writes it, `struct stat`:
/// where C puts it, and its size.
pub const MacroField = struct { holder: []const u8, name: []const u8, offset: u64, size: u64, at: c_header.Where };

/// A package's `c.h`, as the program uses it. Native calls link to the declared symbols
/// or to wrappers in a side file that includes `c.h` and checks it against the table.
pub const CHeader = struct {
    /// Its path, absolute.
    path: []const u8,
    /// As messages name it, and its dependency (see `Header`).
    shown: []const u8,
    dep: ?@import("diag.zig").PackageId,
    /// `std`'s own, whose C a build has only where it calls it (`std_c.zig`).
    in_std: bool = false,
    /// The first `import c` of it: where an error of its C with no line of its own is shown.
    asked: c_header.Where,
    table: *const c_header.Table,
    /// Each `c::` name used that the table holds, each once.
    names: []const []const u8,
    externs: []const Extern,
    /// Each field reached through a macro, asserted through the macro's name.
    macro_fields: []const MacroField = &.{},
    /// Each `export fn` passed where a C function pointer of the header's is taken, once for
    /// each C type.
    callbacks: []const Callback = &.{},
    /// The side file calls imported functions and function pointers at their native C type.
    pointer_calls: []const PointerCall = &.{},
};

pub const PointerCall = struct {
    symbol: []const u8,
    type: *const c_header.FnType,
    /// For a named adapter, the function's name in `c.h`; otherwise the first ABI argument is its address.
    native: ?[]const u8 = null,
    params: []const ExternType,
    ret: ExternType,
};

/// An `export fn` passed where C takes a pointer to a function of type `type`: the image
/// defines `symbol`, an entry of that exact type which calls the function, so C calls through
/// a pointer of the exact function type. See design/c-abi.md, C structs, unions and function
/// pointers. `func` indexes `Module.functions`.
pub const Callback = struct { func: u32, type: *const c_header.FnType, symbol: []const u8 };

/// A named function's C-callable entry, with the ABI of this `export fn` type.
pub const FnEntry = struct {
    target: Target,
    symbol: []const u8,
    type: *const ExportFn,

    pub const Target = union(enum) {
        kova: u32,
        imported: struct { name: []const u8, bridge: []const u8 },
        /// An import already of this C type: declare its actual symbol, not an adapter.
        extern_alias: struct { name: []const u8, symbol: []const u8 },
    };
};

/// An `export fn` type, `export fn(?AnyPtr, []u8)` (design/c-abi.md, C structs, unions and
/// function pointers): the `CRecord` of a function type a package writes, whose `?*` is
/// `?export fn(…)`, held as C's function pointer. One for each set of parameter types,
/// modes and result written: two written the same are one type.
pub const ExportFn = struct {
    /// The function type it points to, `fn(?AnyPtr, []u8)`: the language writes it `export`
    /// and that, its types as each file names them (`typeNameIn`).
    func: Type,
    params: []const Param,
    ret: ?Type,
    /// How C passes each parameter and is given the result, as an `export fn` of this
    /// signature's entry takes and gives them (`Export`).
    kinds: []const Export.Param,
    ret_kind: Export.Ret,
    /// The pointer to it as the header writes it: `void (*)(void *, const uint8_t *, size_t)`.
    header: []const u8,

    pub const Param = struct { type: Type, mode: Mode };
};

/// A C struct or union's layout from a package's `c.h`. Lowering uses C's byte offsets,
/// size and alignment, and ABI classification accounts for every member, including
/// bit-fields and members not accessible from Kova. An opaque record such as `FILE`
/// has no value layout (`unbuilt`); only a pointer can reach it.
pub const CRecord = struct {
    /// As C writes it, `struct timespec` or `div_t`, and the `c.h` it is of.
    spelling: []const u8,
    header: []const u8,
    /// In bytes, as the table has them.
    size: u64,
    alignment: u64,
    /// Before its own alignment attribute (see `c_header.Record.natural_alignment`).
    natural_alignment: u64,
    members: []const Member,
    /// Of one not built: why, as an error says it, before "not built yet".
    unbuilt: ?[]const u8 = null,
    /// The name a `?*` to it is shown by, a typedef of the pointer, `c::gzFile`, where no
    /// typedef names the struct itself (see `c_structs.shownName`).
    pointer_shown: ?[]const u8 = null,
    /// A union: its members share their bytes.
    @"union": bool = false,
    /// Not a struct but a C function's type, which only a pointer reaches: `?*` to it is a
    /// C function pointer, held as a `void *`.
    function: ?*const c_header.FnType = null,
    /// Of a function's type, one a package writes, an `export fn` type, `function` its C
    /// signature; null for one of `c.h`.
    export_fn: ?*const ExportFn = null,

    /// A C member, including ones not accessible as Kova fields. `field` is the
    /// member's index in the checked type's fields, if accessible.
    pub const Member = struct {
        name: []const u8,
        offset: u64,
        field: ?u32,
        /// Of one held: why no body reaches it, as an error says it, before "not built yet",
        /// or for a bit-field or a type with no form here, what it is.
        why: []const u8 = "",
        /// A bit-field's width; `name` is empty for one with no name.
        bits: ?u32 = null,
        /// The bit-field's start within the byte at `offset`.
        bit_shift: u3 = 0,
        /// Of a C `long double` member, or an array of them, which has no form here: its
        /// size, and one's bytes, as the target's data model has it.
        long_double: ?struct { size: u64, item: u8 } = null,
        /// The C type's spelling, as in `unsigned int`, for diagnostics on inaccessible fields.
        c_type: []const u8 = "",
        /// Kova cannot access this bit-field or unsupported member as a field.
        no_form: bool = false,
    };
};

/// A C function's checked name, link symbol and ABI types. `wraps` names the function
/// in `c.h` when the symbol belongs to a wrapper (for example, for a `static inline`).
pub const Extern = struct {
    name: []const u8,
    symbol: []const u8,
    params: []const ExternType,
    ret: ExternType,
    variadic: bool,
    wraps: ?[]const u8 = null,
    declaration: ?ForeignDeclaration = null,
};

pub const ForeignDeclaration = struct {
    /// Logical header namespace, not the absolute path that C naming uses.
    package: []const u8,
    header: []const u8,
    name: []const u8,
    prototype: *const c_header.Function,
};

/// A value, C integer or pointer in a C call. A C integer keeps its rank, sign and
/// plain `char` even when Kova holds it as a fixed-width value (or `usize` for `size_t`).
/// A caller widens a small integer by its declared C type.
pub const ExternType = union(enum) { value: Type, int: c_header.CType.Int, pointer: struct { read_only: bool } };

/// An argument of a C function's call (design/c-abi.md, Calling C): a
/// number by value, or what C receives for a pointer, borrowed for the call.
pub const CArg = union(enum) {
    /// A number, by value.
    value: *Expr,
    /// `null`: C's `NULL`.
    null,
    /// A raw pointer, `Ptr<T>` or `?Ptr<T>`: the pointer as it is.
    pointer: *Expr,
    /// A number or an `export struct` C reads through a `const T*`: the address of a copy.
    read: *Expr,
    /// A place borrowed with `mut`, a `ref`: its address.
    borrowed: *Expr,
    /// One of our structs or enums borrowed to read as a callback's context: the address of
    /// its own place, as with `mut`, so a pointer C keeps stays valid while it lives.
    context: *Expr,
    /// A slice, `[]T`, of a `List`, an array or a slice, to read or borrowed with `mut`: the
    /// address of its first item. Never `NULL`: an empty one's is an address with nothing
    /// behind it (design/c-abi.md, Calling C).
    items: *Expr,
    /// A `String` whose bytes end in a NUL, as a C string: the address of its first byte.
    string: *Expr,
    /// A `String` or a slice an `export fn` type takes: two of C's arguments, the address of
    /// its first byte or item, as it is, and its length. `by_ref`: borrowed with `mut`, the value
    /// is its address.
    counted: struct { value: *Expr, by_ref: bool },
};

pub const Thunk = struct { func: u32, type: Type };

/// `std`'s hashes (`std/map.kova`), by index in `Module.functions`: of an integer or a `bool`,
/// `int`; of a `String`, `string`; the mix of a field's hash into a struct's or an enum's,
/// `mix`. `seed` and `bytes` are `std::os`'s `hash_seed` and `hash_bytes`, the two that read
/// the seed: either reached, start-up reads the seed. The checker has them compiled where a
/// body hashes.
pub const Hashing = struct { int: u32, string: u32, mix: u32, seed: u32, bytes: u32 };

/// The functions of type `impl` that interface `iface` calls through the table: `fns[k]`
/// is slot `k` of the interface (see `TypeDecl.Interface`), by index in
/// `Module.functions`, or null for the `format` the C writes for `impl`, its own or the
/// compiler's, which every interface has. After them the table holds what writes `impl`'s
/// literal form, always the compiler's. `bases[k]` is the table of
/// the same type for the interface's ancestor `k`, so a value of it can be passed on as
/// that one.
pub const Table = struct {
    iface: u32,
    impl: Type,
    fns: []const ?u32,
    bases: []const u32,
};

/// A struct, with its fields, or an enum, with its variants and no fields of its own. An
/// instance of a generic struct or enum, as `Pair<u32, u8>`, is one of its own, with the
/// fields for its type arguments.
///
/// A new field goes beside the fields it is related to, never at the end: two tasks that each
/// add one at the end conflict.
pub const TypeDecl = struct {
    /// Canonical structural type key, absent for open or synthetic test fixtures.
    identity: ?[]const u8 = null,
    /// As the language writes it, as `Pair<u32, String>`.
    name: []const u8,
    /// It holds a type parameter, or is one: only a generic body or declaration names it,
    /// and it is never compiled.
    generic: bool = false,
    /// An `export struct` (design/c-abi.md): C's layout, its fields in order. `header`: of a
    /// public module of the package being built, so the library's header defines it.
    exported: bool = false,
    header: bool = false,
    fields: []Field,
    /// An enum's variants, in order: variant `i` is the number `i`. Null for a struct.
    variants: ?[]const Variant,
    /// For an interface, its functions and ancestors. A value of it is the address of a
    /// value of any type that implements it, and the address of that type's table.
    interface: ?Interface = null,
    /// It has `==`: it implements `std::Equality`, and an instance's type arguments have
    /// what its `==` needs.
    equality: bool = false,
    /// The function `==` calls, by index in `Module.functions`, for a type that implements
    /// `std::Equality`: its own `==`. Null for the compiler's, which compares field by field.
    eq: ?u32 = null,
    /// The declared `<` used for order by a type that implements `std::Order`.
    lt: ?u32 = null,
    /// The function `.hash()` calls, for a type that implements `std::Hash`: its own `hash`.
    hash: ?u32 = null,
    /// The `format` the type writes, for one that names `std::Format`, which gives its text;
    /// null for the compiler's, which writes the value in its literal form.
    format: ?u32 = null,
    /// Its own `format` writes its literal form too: a type of `std` that is no error, as a
    /// `Map` or a `std::Duration`. The literal form of any other type is the compiler's.
    format_literal: bool = false,
    /// It implements `std::Hash` with the compiler's `hash`, which hashes every field, and
    /// every field hashes; or it is an array whose items hash.
    derived_hash: bool = false,
    /// For a raw pointer, `Ptr<T>`, what it points to. It is `void *` in C.
    pointee: ?Type = null,
    /// For an `export fn` type, a pointer to which is an `export fn`'s parameter: its C, as
    /// the header writes it, `void (*)(void *, const uint8_t *, size_t)`, and the types of
    /// ours it names.
    export_fn: ?*const ExportFn = null,
    /// For a function type, as `fn(u32, mut Point) bool`, its parameters and its return
    /// type. A value of it is the address of a function, a C function pointer.
    func: ?Func = null,
    /// A `std::Mutex` or a `std::ReadWriteMutex`, which the checker lets be formatted only
    /// where it can't see one, as a value borrowed as `std::Format` or a type parameter's: its
    /// `format` writes the type's name, never its state nor its data, which only `lock`
    /// reaches.
    mutex: bool = false,
    /// A compiled body holds a value of it, or of a type that holds it, so its functions
    /// are written: its `==`, its drop and its clone. A type only named, as `List<u8>`
    /// in the signature of a generic function of `std`, has its declaration alone.
    used: bool = false,
    /// It implements `std::Cleanup`: it is not plain data, and its drop is `cleanup`, its own,
    /// and its clone `clone`, its own, by index in `Module.functions`.
    drops: bool = false,
    drop: ?u32 = null,
    clone: ?u32 = null,
    /// The std types whose cleanup owns values behind raw pointers. Native
    /// destruction enumerates that storage in place instead of moving items
    /// out through the written cleanup hook. Lists use the metadata below.
    drop_storage: enum { none, table_entries, handle_slots, mutex, rwmutex, sender, receiver } = .none,
    /// A C handle, a struct or an enum of a package's that holds a raw pointer
    /// (design/c-abi.md, A C handle), which has no `clone` of the compiler's: one reached
    /// through a generic body panics, as one of a type that implements `std::Cleanup` and
    /// writes none does.
    handle: bool = false,
    /// A value of it needs a drop: it is not plain data, which copies with `=` and owns
    /// nothing (the checker's `isPlainIn`), nor a slice, a view, which owns nothing either.
    /// So it implements `std::Cleanup`, or holds a `String`, an `indirect` field or a value of
    /// such a type, in place or in what it holds in place. Of a type that holds a type
    /// parameter, false: it is never compiled.
    needs_drop: bool = false,
    /// It is a primitive, as the checker's `primitive` says: a function type, or an array of
    /// primitives, as `[4]u8`. A number and a `bool` are too, and an optional of one.
    primitive: bool = false,
    /// For a `List`, the fields the compiler reads: `items`, a `Ptr<T>`, and `count`, by
    /// index in `fields` (see `Index`).
    list: ?struct { items: u32, count: u32 } = null,
    /// For an array `[N]T`, the length `N`. The `items` field gives the element type `T`.
    array: ?u64 = null,
    /// Declaration-based copy-view class, independent of ABI transport.
    copies_view: bool = false,
    /// For a slice, `[]T`, the type of its items, `T`.
    slice: ?Type = null,
    /// A field, by index in `fields`, that no value of the type holds 0 in: a
    /// `std::Handle`'s `generation`, odd in every handle a handle map gives. An optional of
    /// the type then needs no flag: 0 there is null.
    null_field: ?u32 = null,
    /// A struct of a package's `c.h` (design/c-abi.md, C structs, unions and function
    /// pointers): the checked `fields` are those a body can reach. `c_record` retains the
    /// full layout for the C ABI.
    c_record: ?*const CRecord = null,
    /// Opaque C function types have no object layout but keep their prototype.
    c_signature: ?*const c_header.FnType = null,
    /// Its size and alignment in C (see `layOut`), null until laid out.
    layout: ?Layout = null,

    /// `slots[k]`, by index in `Module.functions`, calls function `k` of the table.
    /// `ancestors` are the interfaces it extends, directly or not, by index in
    /// `Module.types`: the table holds the address of the type's table for each.
    pub const Interface = struct { slots: []const u32, ancestors: []const u32 };

    /// An `indirect` field holds its value on the heap, and the value that holds it owns it.
    /// `c_at`: of a C struct's field, its offset in its holder and its type's alignment (see
    /// `offAlign`).
    pub const Field = struct { name: []const u8, type: Type, indirect: bool = false, c_at: ?struct { offset: u64, alignment: u64 } = null };
    pub const Variant = struct { name: []const u8, fields: []const Field };

    /// Whether this is an enum with a variant that has fields.
    pub fn hasPayload(t: TypeDecl) bool {
        for (t.variants orelse return false) |v| {
            if (v.fields.len > 0) return true;
        }
        return false;
    }
};

/// Whether C passes a read-only parameter of type `t` by its address, `const T *`, rather
/// than a copy: a value of more than 16 bytes, which the x86-64 and AArch64 C ABIs pass
/// in memory, so a copy costs a store per field at each call, while one of 16 bytes or
/// fewer goes in two registers, cheaper than through memory. A primitive stays a copy: the
/// checker lets a call borrow one with `mut` and read-only too, `add(mut a, a)`, or change it
/// in a later argument, `sum(a, bump(mut a))`, since the borrow is a copy taken as its turn
/// comes, and an address would see the change. A `T!E` stays a copy too: a view of one held
/// by address is a struct of its own, written only for a call marked `in` that returns one.
/// The checker marks each such parameter `Local.by_ref` and `read_only`.
pub fn byPointer(types: Decls, t: Type) bool {
    if (t.isUnion() or primitive(types, t)) return false;
    return layout(types, t).size > 16;
}

/// Whether a value of type `t` is a primitive (see `TypeDecl.primitive`).
fn primitive(types: Decls, t: Type) bool {
    const b = t.base();
    if (b.isUnion() or b == .string) return false;
    const i = b.namedIndex() orelse return true;
    return declAt(types, i).primitive;
}

/// Whether `t` needs no separate presence flag. A null `?String` or `?Ptr<T>` has a
/// zero pointer; other flagless types use a zero in `TypeDecl.null_field`. Nested
/// optionals need a flag because the inner null already uses that representation.
pub fn flagless(types: Decls, t: Type) bool {
    if (t.depth() != 1) return false;
    if (t.item() == .string) return true;
    const i = t.item().namedIndex() orelse return false;
    const d = declAt(types, i);
    return d.null_field != null or d.pointee != null;
}

/// A value's size and alignment for lowering, with pointers of `targets.pointer_bits`.
/// Sizes saturate at `targets.max_size` before the checker reports `type-too-big`.
const Layout = struct {
    size: u64,
    @"align": u64,

    pub const pointer: Layout = .{ .size = pointer_bits / 8, .@"align" = pointer_bits / 8 };

    /// A C struct of `parts`, in order.
    pub fn of(parts: []const Layout) Layout {
        var s: Layout = .{ .size = 0, .@"align" = 1 };
        for (parts) |p| s.add(p);
        return s.end();
    }

    /// `size` and `align` stopped at `targets.max_size`.
    fn capped(size: u64, @"align": u64) Layout {
        return .{ .size = @min(size, max_size), .@"align" = @min(@"align", max_size) };
    }

    fn add(s: *Layout, p: Layout) void {
        s.* = capped(std.mem.alignForward(u64, s.size, p.@"align") + p.size, @max(s.@"align", p.@"align"));
    }

    /// The size padded to the alignment; GNU C leaves an empty struct at size zero.
    pub fn end(s: Layout) Layout {
        return capped(std.mem.alignForward(u64, s.size, s.@"align"), s.@"align");
    }
};

/// Whether a value of `t`, of `types` laid out (`layOut`), takes `targets.max_size` bytes
/// or more, too many to make.
pub fn tooBig(types: Decls, t: Type) bool {
    return layout(types, t).size >= max_size;
}

/// The size of `t` in C, of `types` laid out (`layOut`), at most `targets.max_size`.
pub fn sizeOf(types: Decls, t: Type) u64 {
    return layout(types, t).size;
}

/// Lays out each type of `types` (`TypeDecl.layout`), once, so `layout` reads a named
/// type's: a type holds a type it names by value at each field or type argument that names
/// it, `pair: Duo<P, Maybe<P>>` twice, so laying out each afresh where it is held is
/// exponential in how deep they nest. A by-value cycle, only in a module with an
/// error, ends at size zero.
pub fn layOut(types: Decls) void {
    for (types.frozen.len..types.len) |i| _ = layout(types, Type.ofNamed(@intCast(i)));
}

/// The layout of `t`, of `types` laid out (`layOut`), or, a `Decls` in `layOut`, laying
/// out each named type it reaches first.
fn layout(types: Decls, t: Type) Layout {
    if (flagless(types, t)) return layout(types, t.item());
    if (t.isOptional()) return Layout.of(&.{ .{ .size = 1, .@"align" = 1 }, layout(types, t.item()) });
    if (t.isUnion()) {
        const err = layout(types, t.unionError().optional());
        if (t.unionValue() == .void) return err;
        return Layout.of(&.{ err, layout(types, t.unionValue()) });
    }
    const n: u64 = switch (t) {
        .u8, .i8, .bool => 1,
        .u16, .i16 => 2,
        .u32, .i32, .f32 => 4,
        .u64, .i64, .f64 => 8,
        .usize, .isize => return .pointer,
        .string => return Layout.of(&.{ .pointer, .pointer, .{ .size = 1, .@"align" = 1 } }),
        // Of a module with an error, which is never compiled, but still lowered (see the
        // checker's `lowerBorrows`).
        .err, .void => return .{ .size = 0, .@"align" = 1 },
        else => 0,
    };
    if (n > 0) return .{ .size = n, .@"align" = n };
    // A vector or a mask is aligned as its lane is.
    if (t.isLanes()) {
        const lane = layout(types, t.lane());
        return Layout.capped(lane.size * t.laneCount(), lane.@"align");
    }
    const i = t.namedIndex().?;
    if (declAt(types, i).layout) |l| return l;
    const row = @constCast(&types.local[i - types.frozen.len]);
    row.layout = .{ .size = 0, .@"align" = 1 };
    row.layout = named(types, row.*);
    return row.layout.?;
}

fn named(types: Decls, d: TypeDecl) Layout {
    if (d.c_record) |r| return Layout.capped(r.size, r.alignment);
    if (d.pointee != null or d.func != null) return .pointer;
    if (d.interface != null) return Layout.of(&.{ .pointer, .pointer });
    if (d.variants) |variants| {
        const k: u64 = if (variants.len <= 1 << 8) 1 else if (variants.len <= 1 << 16) 2 else 4;
        const tag: Layout = .{ .size = k, .@"align" = k };
        if (!d.hasPayload()) return tag;
        var u: Layout = .{ .size = 0, .@"align" = 1 };
        for (variants) |v| {
            const f = fieldsLayout(types, v.fields);
            u = .{ .size = @max(u.size, f.size), .@"align" = @max(u.@"align", f.@"align") };
        }
        return Layout.of(&.{ tag, u.end() });
    }
    if (d.array) |count| {
        const item = layout(types, d.fields[0].type);
        return Layout.capped(item.size *| count, item.@"align").end();
    }
    return fieldsLayout(types, d.fields);
}

fn fieldsLayout(types: Decls, fields: []const TypeDecl.Field) Layout {
    var s: Layout = .{ .size = 0, .@"align" = 1 };
    for (fields) |f| s.add(if (f.indirect) .pointer else layout(types, f.type));
    return s.end();
}

test "GNU C layout of empty structs and arrays of them" {
    const empty = Type.ofNamed(0);
    const array = Type.ofNamed(1);
    const pair = Type.ofNamed(2);
    var items = [_]TypeDecl.Field{.{ .name = "items", .type = empty }};
    var fields = [_]TypeDecl.Field{ .{ .name = "a", .type = .u64 }, .{ .name = "empty", .type = empty }, .{ .name = "b", .type = .u64 } };
    var decls = [_]TypeDecl{
        .{ .name = "Empty", .fields = &.{}, .variants = null },
        .{ .name = "[3]Empty", .fields = &items, .variants = null, .array = 3 },
        .{ .name = "Pair", .fields = &fields, .variants = null },
    };
    const types = Decls.init(&decls);
    layOut(types);
    try std.testing.expectEqual(Layout{ .size = 0, .@"align" = 1 }, layout(types, empty));
    try std.testing.expectEqual(Layout{ .size = 0, .@"align" = 1 }, layout(types, array));
    try std.testing.expectEqual(Layout{ .size = 16, .@"align" = 8 }, layout(types, pair));
    try std.testing.expect(!byPointer(types, pair));
}

test "a layout past the size limit stops at it, without overflow" {
    const huge = Type.ofNamed(0);
    const pair = Type.ofNamed(1);
    const fits = Type.ofNamed(2);
    var items = [_]TypeDecl.Field{.{ .name = "items", .type = .u64 }};
    var fields = [_]TypeDecl.Field{ .{ .name = "a", .type = huge }, .{ .name = "b", .type = huge } };
    var bytes = [_]TypeDecl.Field{.{ .name = "items", .type = .u8 }};
    var decls = [_]TypeDecl{
        .{ .name = "[4611686018427387904]u64", .fields = &items, .variants = null, .array = 1 << 62 },
        .{ .name = "Pair", .fields = &fields, .variants = null },
        .{ .name = "[1125899906842623]u8", .fields = &bytes, .variants = null, .array = max_size - 1 },
    };
    const types = Decls.init(&decls);
    layOut(types);
    try std.testing.expect(tooBig(types, huge));
    try std.testing.expect(tooBig(types, pair));
    try std.testing.expectEqual(max_size, sizeOf(types, pair));
    try std.testing.expect(!tooBig(types, fits));
}

/// Whether place `x`, read from a local through fields, items and payloads, is a field C
/// put off its alignment or an item of one: the checker's `c_structs.offAlign`, which
/// decides what is borrowed as a copy and what is refused, worked out again on the checked
/// place, so the C reads and borrows these through a copy and no other place.
pub fn offAlign(types: Decls, x: *const Expr) bool {
    var need: u64 = 1;
    const known = offAlignKnown(types, x, &need) orelse return false;
    return known < need;
}

/// What the address of place `x` is known to be a multiple of, inside the outermost C
/// struct that holds it; null outside one. Sets `need` to its type's alignment there.
fn offAlignKnown(types: Decls, x: *const Expr, need: *u64) ?u64 {
    switch (x.kind) {
        .field => |f| {
            const known = offAlignKnown(types, f.object, need);
            const d = declAt(types, f.object.type.namedIndex() orelse return null);
            const r = d.c_record orelse return null;
            const at = d.fields[f.index].c_at orelse return null;
            need.* = at.alignment;
            return gcd(known orelse r.alignment, at.offset);
        },
        .list_index => |li| {
            const known = offAlignKnown(types, li.object, need) orelse return null;
            const d = declAt(types, li.object.type.namedIndex() orelse return known);
            if (d.array == null) return known;
            const item = layout(types, d.fields[0].type);
            need.* = item.@"align";
            return gcd(known, item.size);
        },
        else => return null,
    }
}

/// The greatest power of two dividing both `a`, a power of two, and `b`; `a` for `b` 0.
fn gcd(a: u64, b: u64) u64 {
    if (b == 0) return a;
    return @min(a, b & (~b +% 1));
}

/// How a function takes a parameter: read-only, with `mut`, or with `own`; the first two borrow.
pub const Mode = enum { borrow, mut, own };

/// The parameters and the return type of a function type, null when it returns nothing.
pub const Func = struct {
    params: []const Param,
    ret: ?Type,

    pub const Param = struct { type: Type, mode: Mode };
};

/// What a function marked `in` hands out, by `mut` on its result's type (design/memory.md,
/// Names for places): no place, a view read-only; `whole`, `mut V` or `mut ?V`, a place of
/// the result's type (of a `T!E`, of its value), whose address C returns; `maybe`, `?mut V`,
/// a place of what the optional result holds, whose address C returns, `NULL` for null.
pub const Place = enum { none, whole, maybe };

pub const Function = struct {
    pack_flags: ?@import("std_pack.zig").Flags = null,
    /// Checker declaration/instance identity, independent of all C spellings.
    identity: ?[]const u8 = null,
    /// The type the function is attached to, as the language writes it (`TypeDecl.name`):
    /// `Point` in `Point.new`, `Pair<u32, String>` in an instance's method; or a built-in
    /// receiver's spelling, `string` in `std`'s `String.trim`, `optional` for `?T`. Text
    /// to show, as in a trace, never a link name.
    owner: ?[]const u8,
    name: []const u8,
    /// Parameter zero is the checked method receiver, not a static argument.
    on_value: bool = false,
    declared_operator: bool = false,
    /// Generated writable counterpart of a read-only declaration (see `#also_mut`).
    twin: bool = false,
    file: []const u8,
    /// The parameters are the first `params` locals of the body.
    params: u32,
    loc: ?Loc = null,
    /// Null when the function returns nothing.
    ret: ?Type,
    /// Its result is a view, marked `in`: it owns nothing, and the caller never drops it.
    /// Of a `T!E`, only the value is a view, and an error is an owner.
    view: bool = false,
    /// Its result is a place, `mut V in m` (see `Place`): C returns the place's address,
    /// with `view` set too.
    place: Place = .none,
    /// A test or `main` reaches it, through calls. Every build compiles only such functions.
    reached: bool = true,
    /// It has type parameters: only its instances, which follow it in the module's list
    /// of functions, are compiled.
    generic: bool = false,
    /// A function of an interface: its body calls the function of its name in the table
    /// of the value it is called on. Its locals are its parameters; it has no statements.
    dispatch: bool = false,
    /// Declaration-level value types for a bodyless dispatch entry. These are
    /// independent of the locals used by the protocol backend.
    dispatch_signature: ?DispatchSignature = null,
    /// Declared in `std`'s source: its panics name the line of the call from outside `std`.
    in_std: bool = false,
    /// In `std`'s module that `--internals=` names (`diag.Source.own_lines`): it takes the
    /// line of the call as `in_std` says, but its panics name its own lines, and a
    /// development build's trace names it, as a function of the program.
    own_lines: bool = false,
    /// A standard-library declaration whose body is supplied by the compiler.
    runtime: ?Runtime = null,
    /// For a plain function of a module of `std`'s source, the module's last name, as
    /// `testing`, which its C name holds.
    module: ?[]const u8 = null,
    /// Written `export` in the package being built: C calls it by its name too.
    exported: ?Export = null,
    /// Declared `iterator`: `ret` is the type of its items.
    iterator: bool = false,
    /// Implementation of `std::Reader.read`: check its returned piece against `buf`.
    reader_read: ?struct { name: []const u8, loc: Loc } = null,
    /// A C wrapper's declared mark. The threaded runtime runs every kind in place.
    c_call_mark: ?@import("ast.zig").CCallMark = null,
    c_mark_site: ?MarkSite = null,
    body: Body,

    pub const DispatchSignature = struct {
        formals: []const value_types.ValueTypeId,
        result: value_types.ValueTypeId,
    };

    /// Trace and comment text only; never part of a symbol or identity.
    pub fn traceSuffix(f: Function) []const u8 {
        return if (f.twin) "__twin" else "";
    }

    /// The internal C name of an `export fn`'s entry point. The public C ABI
    /// still uses the source spelling (an assembler alias where needed).
    pub fn entry(f: Function) Entry {
        return .{ .f = f };
    }

    /// The byte-order primitives in std's String module have no checked body
    /// dependencies. The checker uses these unsigned signatures for signed and
    /// floating-point conversions too.
    pub const Endian = struct {
        operation: Kind,
        integer: Type,

        pub const Kind = enum {
            from_little_endian,
            from_big_endian,
            to_little_endian,
            to_big_endian,

            pub fn reads(k: Kind) bool {
                return k == .from_little_endian or k == .from_big_endian;
            }

            pub fn big(k: Kind) bool {
                return k == .from_big_endian or k == .to_big_endian;
            }
        };
    };

    pub fn endianIntrinsic(f: Function) ?Endian {
        if (!f.in_std or !std.mem.eql(u8, f.file, "std/string.kova")) return null;
        const integer = Type.fromName(f.owner orelse return null) orelse return null;
        switch (integer) {
            .u16, .u32, .u64 => {},
            else => return null,
        }
        return .{ .operation = std.meta.stringToEnum(Endian.Kind, f.name) orelse return null, .integer = integer };
    }

    /// `math`: compiler-known scalar math; `simd`: vector and mask methods
    /// (`std/vectors`); `lanes`: lane-wise functions (`std::simd`). `os` and
    /// slice `sum` can bind to runtime entry points.
    pub const Runtime = enum { os, math, simd, sum, lanes };

    /// The generic `std::math` declarations whose bodies the compiler supplies.
    /// All other math functions are ordinary Kova or C library functions.
    pub const MathIntrinsic = enum {
        abs,
        sqrt,
        floor,
        ceil,
        round,
        round_even,
        trunc,
        copysign,
        fma,
        is_nan,
        is_inf,
        is_finite,
        checked_add,
        checked_sub,
        checked_mul,
        checked_div,
        rotate_left,
        rotate_right,

        pub fn arity(k: MathIntrinsic) usize {
            return switch (k) {
                .copysign, .checked_add, .checked_sub, .checked_mul, .checked_div, .rotate_left, .rotate_right => 2,
                .fma => 3,
                else => 1,
            };
        }

        pub fn isChecked(k: MathIntrinsic) bool {
            return switch (k) {
                .checked_add, .checked_sub, .checked_mul, .checked_div => true,
                else => false,
            };
        }

        pub fn isPredicate(k: MathIntrinsic) bool {
            return switch (k) {
                .is_nan, .is_inf, .is_finite => true,
                else => false,
            };
        }
    };

    pub const Entry = struct {
        f: Function,

        pub fn format(e: Entry, w: *std.Io.Writer) std.Io.Writer.Error!void {
            const symbol = @import("c_symbols.zig");
            try symbol.write(w, .export_, .{ e.f.module orelse "", e.f.name });
        }
    };
};

/// The C ABI entry for an `export fn` (design/c-abi.md, Being called from C).
pub const Export = struct {
    /// The comment lines directly above the declaration, each from its `//`, which the
    /// header repeats.
    doc: []const []const u8,
    /// Declared in a public module of the package (a directory with no `kova.toml` is one):
    /// the header lists it.
    header: bool,
    /// How C passes each parameter, in order: the function's first `params.len`.
    params: []const Param,
    /// Its last parameter is the `io` C's call gives it, the real one, which C doesn't pass.
    io: bool = false,
    /// Where its name is: running out of memory for a handle it returns panics there.
    at: Loc,
    /// The text of `at`'s line, for a diagnostic of the link.
    line_text: []const u8,
    /// What C is given: a number, a `bool`, an `export struct` or nothing, as it is; or a
    /// handle, one of our types moved to the heap, its address, which for `?T` is NULL
    /// for null.
    ret: Ret = .value,

    pub const Param = struct {
        /// Where it is named: a NULL C passes for it panics there.
        at: Loc,
        kind: Kind,
        /// Of a slice, the type of its items.
        item: Type = .u8,
        /// Of a handle, how C passes it: borrowed to read or to change, or given up.
        mode: Mode = .borrow,
        /// Of a handle, `?T`: NULL is null.
        optional: bool = false,
    };

    pub const Kind = enum {
        /// A number, a `bool` or an `export struct`, as it is.
        value,
        /// A number, a `bool` or an `export struct` borrowed with `mut`: its address, never NULL.
        pointer,
        /// A `String`: `const char *` and its length, `<name>_len`.
        string,
        /// `[]T`, `mut []T`: a pointer to the first item and the count, `<name>_len`.
        slice,
        mut_slice,
        /// One of our types, a struct or an enum C sees as an opaque struct: the address of a
        /// value on the heap, which a result of the library's made (see `ret`).
        handle,
        /// A raw pointer, `Ptr<T>` or `?Ptr<T>`, as it is: NULL panics for a `Ptr<T>`, and is null for
        /// a `?Ptr<T>` (`optional`).
        raw,
    };

    pub const Ret = enum { value, handle, optional };
};

pub const Test = struct {
    loc: ?Loc = null,
    /// Checker package/module-qualified test identity.
    identity: ?[]const u8 = null,
    name: []const u8,
    file: []const u8,
    body: Body,
    c_call_mark: ?@import("ast.zig").CCallMark = null,
    c_mark_site: ?MarkSite = null,
    /// Which formal, if any, the test runner passes as the first local.
    io: TestIo = .none,
    /// `panics "…"`: the start of the message it must panic with (see `ast.Test`).
    panics: @FieldType(@import("ast.zig").Test, "panics") = null,
};

/// Entry classification: no formal, a real `std::Io`, or a seeded `testing::World`.
pub const TestIo = enum { none, real, simulated };

/// The private checks in std's heap source, both parameterized by the heap's item type.
pub const HeapCheck = enum {
    item,
    items,

    pub fn of(in_std: bool, file: []const u8, name: []const u8) ?HeapCheck {
        if (!in_std or !std.mem.eql(u8, file, "std/heap.kova")) return null;
        if (std.mem.eql(u8, name, "check_nan_item")) return .item;
        if (std.mem.eql(u8, name, "check_nan_items")) return .items;
        return null;
    }
};

pub const StdRoots = struct {
    instances: std.ArrayList(Call) = .empty,
    recipes: std.ArrayList(Recipe) = .empty,
    witnesses: std.ArrayList(struct { iface: u32, impl: Type }) = .empty,

    pub const Recipe = struct {
        op: enum { drop, clone, equal, hash, literal, text },
        ty: facts.ValueTypeId,
    };
};

/// The planner consumes these requests without borrowing parser or checker state.
pub const Replay = struct {
    pub const Id = enum(u32) { _ };
    pub const Summaries = std.AutoHashMapUnmanaged(facts.BodyKey.Root, Summary);

    pub const Summary = struct {
        id: Id,
        drops: []const facts.ValueTypeId,
        recipes: []const Recipe,
        /// Filled by the checker as it replays the specialization events.
        calls: []u32,
    };

    /// Discovery requests interleave with direct calls. Store the operand type,
    /// not the choice of built-in, written operator or generated implementation.
    pub const Recipe = struct {
        operation: enum(u8) { equal, clone },
        ty: Type,
        calls_before: u32,
    };
};

pub const Body = struct {
    facts: ?*const facts.Body = null,
    locals: []Local,
    stmts: []Stmt,
    /// The body's `}`, where it drops its locals: the line a cleanup's frame names.
    end: ?Loc = null,
    /// The types the body formats; specialization uses this to reach their formatters.
    formats: []const Type = &.{},
    /// The anonymous functions written in the body, outside those written in them, which
    /// an expression names by index here (see `Expr.Kind.anon`).
    anons: []const Anon = &.{},
    /// Whether it calls a C function, outside its anonymous functions: `std`'s C is linked
    /// only where a reached function of `std` does (`std_c.called`).
    calls_c: bool = false,
    /// First actual C call in this lexical body, including either ABI form of `ptr::call`.
    foreign_call: ?ForeignCall = null,
};

pub const ForeignCall = struct {
    at: u32,
    /// `null` for `ptr::call`; otherwise the name as spelled after `c::`.
    name: ?[]const u8,
};

pub const MarkSite = struct {
    src: *const @import("diag.zig").Source,
    at: u32,
    name: []const u8,
};

pub const Local = struct {
    name: []const u8,
    type: Type,
    mutable: bool,
    /// A `let` declared without a value, and assigned once on each path after it.
    once: bool = false,
    /// A `mut` parameter: the caller's place, reached through its address. With
    /// `read_only`, a borrow reached the same way, so that a view taken through it lies
    /// where the value does, not in a copy that dies first: the parameter `in` names, and a
    /// name a `match` binds or a loop gives that isn't a copy (see the checker's
    /// `checkedLocals`); and a read-only parameter C passes by address (see `byPointer`),
    /// which the checker marks last (its `lowerBorrows`). The parameter `in` names, of a
    /// type a view of which C holds by address, is held as such a view, which for `?T` is
    /// the address of the `T`.
    by_ref: bool = false,
    read_only: bool = false,
    /// An `own` parameter: the caller gave its value away, and the body drops it as it
    /// drops a local. Of a slice, `own []T`, the value is the items it views, and the body
    /// drops each, unless it passes them on.
    own: bool = false,
    /// The parts of it that the body moves out somewhere, each by its path from the
    /// local (see `Expr.taken`), so lowering can skip its drop if it was moved.
    parts: []const []const Part = &.{},
    /// A parameter of a function type, borrowed: it may hold an anonymous
    /// function, so its lowered representation carries a code address and a context
    /// address. Such a parameter is only called or passed on. A generic parameter
    /// instantiated to a function type, or an `own` function parameter, still holds
    /// a plain function value.
    callback: bool = false,
    /// A `taskgroup` block (see `Group`), whose type is `void`.
    group: bool = false,
    /// The copy of a mutex's state that a `lock` holds (see `Lock`), whose end unlocks it,
    /// by how it holds it.
    lock: ?LockKind = null,
};

/// A step from a struct to its field `field`, or from an enum, known to hold variant
/// `variant`, to that variant's field `field`.
pub const Part = struct {
    variant: ?u32 = null,
    field: u32,

    pub fn eql(a: Part, b: Part) bool {
        return a.variant == b.variant and a.field == b.field;
    }

    pub fn eqlPath(a: []const Part, b: []const Part) bool {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!x.eql(y)) return false;
        return true;
    }
};

pub const Call = struct {
    func: u32,
    args: []*Expr,
    /// Of a generic function: the type argument for each of its type parameters, in the
    /// caller's types. Once the module is checked, each call names the instance instead.
    type_args: []const Type = &.{},
    /// Where the call is written, which a function of `std` names when it panics.
    loc: ?*const Loc = null,
    /// A call of a function value: the value, of a function type, evaluated before the
    /// arguments. `func` names no function then.
    through: ?*Expr = null,
    /// Resolved type for a result consumed by a statement or the task record.
    facts_result: ?Type = null,

    /// Operands stay in evaluation order even when they feed the two formals in reverse.
    reversed: bool = false,

    pub fn formal(c: Call, operand: u32) u32 {
        return if (c.reversed) 1 - operand else operand;
    }

    pub fn location(c: Call) ?Loc {
        return if (c.loc) |loc| loc.* else null;
    }
};

/// `walk.Walk` visits each statement kind by reflection.
pub const Stmt = union(enum) {
    local: LocalInit,
    assign: Assign,
    /// A call whose result, if it has one, is dropped.
    call: Call,
    /// A value computed and dropped: a `try` on a line of its own.
    eval: *Expr,
    /// `return`, with a value in a function that returns one. In an iterator, it has none,
    /// and ends the iteration.
    ret: Return,
    /// `yield v`, in an iterator: the loop's body runs once with `v`, an item as a `return` of
    /// the iterator's signature gives it, a view of what `in` names or a value moved out.
    yield: Yield,
    @"if": If,
    match: Match,
    loop: Loop,
    range: Range,
    each: Each,
    iterate: Iterate,
    /// Leaves the nearest loop; its location names the drops it makes.
    @"break": Loc,
    /// Starts the next pass of the nearest loop; its location names the drops it makes.
    @"continue": Loc,
    /// Stops the program, printing `reason`, or the string `message` gives, and the
    /// location of the `panic`.
    panic: struct { reason: []const u8, message: ?*Expr = null, loc: Loc },
    /// `debug_print(…)`: `line`, a `String` that ends in `\n`, written to the real
    /// standard error.
    debug_print: *Expr,
    /// The statements of a block of their own, as `unsafe { … }`'s, read after its error, or a
    /// `hold`'s: it drops its locals as it ends.
    block: Scope,
    /// `ptr::write(ptr, value)`: `value` moves into the place `ptr` points to, which is
    /// taken to hold nothing, so nothing is dropped.
    ptr_write: struct { ptr: *Expr, value: *Expr },
    /// `ptr::free(ptr)`: the allocation `ptr` points to is freed, and nothing in it dropped.
    ptr_free: *Expr,
    /// `ptr::move_items(to, from, count)`: the `count` items `from` points to are copied over the
    /// `count` that `to` points to, bit for bit, as C's `memmove`, so the two may overlap;
    /// nothing is dropped or cloned.
    ptr_copy: struct { to: *Expr, from: *Expr, count: *Expr },
    /// `xs[a..<b] = src`: the items of `src` copied over a run of a place's.
    copy_run: CopyRun,
    /// Adopt the whole item run into reserved List storage, without taking the backing.
    adopt_run: struct { destination: u32, run: u32, loc: Loc },
    /// `taskgroup (cap) { … }`.
    group: Group,
    /// `spawn f(args)`, with what its line does with the result at the block's `}`.
    spawn: Spawn,
    /// `lock m { … }` or `lock mut m { … }`.
    lock: Lock,

    /// Where the statement is written, or its first expression is: null for a
    /// `break`, a `continue` or a block, which take their enclosing statement's.
    pub fn location(s: *const Stmt) ?*const Loc {
        return switch (s.*) {
            .local => |l| if (l.value) |x| x.location() else null,
            .call => |c| c.loc,
            .eval, .debug_print, .ptr_free => |x| x.location(),
            .yield => |y| y.value.location(),
            .ret => |*r| &r.loc,
            .@"if" => |i| if (i.conds.len != 0) i.conds[0].location() else null,
            .match => |m| m.subject.location(),
            .loop => |l| if (l.cond) |x| x.location() else null,
            .range => |r| r.start.location(),
            .each => |*e| if (e.loc) |*at| at else e.list.location(),
            .ptr_write => |p| p.ptr.location(),
            .ptr_copy => |p| p.to.location(),
            .iterate => |i| i.call.loc,
            inline .assign, .copy_run, .adopt_run, .panic, .group, .spawn, .lock => |*p| &p.loc,
            .@"break", .@"continue" => |*at| at,
            .block => null,
        };
    }

    comptime {
        // Every statement takes the size of the largest kind (now `iterate` and `spawn`), so a
        // field added to that kind costs memory in each statement of the build.
        if (@sizeOf(Stmt) > 176) @compileError(std.fmt.comptimePrint("checked.Stmt grew to {d} bytes, past 176: every statement takes the size of its largest kind; keep what that kind adds out of line, behind a pointer saved in the checker's arena, as `Iterate.body_end` (`?*const Loc`, `Loc.save`)", .{@sizeOf(Stmt)}));
    }
};

/// How a `lock` holds its mutex: a `std::Mutex`, either form; a `std::ReadWriteMutex`, shared
/// by `lock`, `read`, or exclusive by `lock mut`, `write`.
pub const LockKind = enum { mutex, read, write };

/// A `lock`'s block (design/concurrency.md, Mutexes). `mutex` is the mutex, a place,
/// captured in local `hold` and locked through its field `state`,
/// a switch point under a simulated world, at `loc`, as the local's `lock` says; `item` is
/// the address of the data, the field `value`, for `body`. The block's end, as every exit
/// from it, unlocks, as it drops a local.
pub const Lock = struct {
    hold: u32,
    item: u32,
    mutex: *Expr,
    state: u32,
    value: u32,
    read_only: bool,
    body: []Stmt,
    loc: Loc,
    /// The block's `}`, where it drops what it declared: the line a cleanup's frame names.
    end: ?Loc = null,
};

/// A `return`, at `loc`, with its value, if it has one.
pub const Return = struct {
    value: ?*Expr = null,
    loc: Loc,
};

/// `yield v`: `loc` is the `yield`'s own, which names the producer's frame while the
/// loop's body runs; the statement's location, as its drops name it, is `value`'s.
pub const Yield = struct {
    value: *Expr,
    loc: Loc,
};

/// A block of its own (`Stmt.block`).
pub const Scope = struct {
    stmts: []Stmt,
    /// The block's `}`, where it drops what it declared: the line a cleanup's frame names.
    end: ?Loc = null,
};

/// A `taskgroup` block (design/concurrency.md). `local` is the block's group, which the
/// lowering opens with `cap`, a `std::Capability`, before `body`, and closes at every exit
/// from the block, as it drops a local. At its `}` it waits for every task; then, if no
/// task under `try` failed, it makes the writes of the `spawn` lines in it (see `Spawn`), in
/// the order the tasks were spawned, and ends; else it ends and propagates the first
/// failure. Any other exit drops every result.
pub const Group = struct {
    local: u32,
    cpu: bool,
    cap: *Expr,
    limit: ?*Expr,
    loc: Loc,
    body: []Stmt,
    /// The block's `}`, where it drops what it declared: the line a cleanup's frame names.
    end: ?Loc = null,
    /// The `try` of `group_error` for a single error type. In a mixed group, only
    /// its closing-brace location is used; the selected error keeps its own type.
    fail: ?*Expr = null,
    /// Distinct `try spawn` error types, in lexical order. Only tests can have more than one.
    errors: []const Type = &.{},
};

/// A task of the block whose group is in local `group`: `call`'s arguments are evaluated
/// here, into a record of the task's, and the call runs on the block's capability. An
/// argument the function takes with `own`, or written `own x`, moves into the record; plain
/// data, a function value and a capability are copied into it; the task borrows any other until the
/// block's `}`, and the record holds what the call would be given.
/// `loc` is the `spawn`, where running out of memory for the record panics.
pub const Spawn = struct {
    group: u32,
    call: Call,
    /// For each argument, whether it was written `own x`: the record owns it, and the task
    /// passes it to the function, then drops it.
    given: []const bool,
    /// For each argument, whether it is a capability, which the record holds narrowed by
    /// the block: a copy whose stop stops with the block's too.
    caps: []const bool,
    loc: Loc,
    /// `try spawn`: the task's error cancels the block, and the function returns it at the
    /// `}`.
    fails: bool = false,
    /// What the line does with the result at the `}`: an assignment, or a call of a method
    /// that gives nothing, whose value or argument is the `task_result`, and each index on
    /// the way to its place a `task_slot`. Null for a call that gives nothing.
    write: ?*const Stmt = null,
    /// The value of each `task_slot`, evaluated on the line into the record.
    slots: []const *Expr = &.{},
};

/// The declaration of a local, with its value.
/// A `let` or `var` and its value; a `let` declared without one has none here, and is
/// assigned later.
pub const LocalInit = struct { local: u32, value: ?*Expr };

/// `x = value`, or `x op= value`, which panics where `x op value` would, at `loc`. `x` is
/// a local, then each step of `path` from it, outermost first: a field of a struct, what
/// an optional holds, or an item of a list. `type` is the type of `x`. With `=`, the value
/// is worked out before the place, an item's index included; with `op=`, the place is
/// read first, and the index checked again as the result is written.
/// With `func`, `place op= value` is `place = func(place, value)`, the function of `std` that
/// works it out where no C operator does, as `std::Timestamp`'s for `t += d`.
/// With `bind`, `local` is a place a call hands out, changed where it stands, as
/// `tree->at(k).n += v` (see `Place`): `value` is worked out first, then `bind`, the call,
/// whose address the local holds, then the rest of the place.
pub const Assign = struct {
    local: u32,
    path: []const Step = &.{},
    type: Type,
    op: ?BinOp,
    value: *Expr,
    loc: Loc,
    func: ?u32 = null,
    type_args: []const Type = &.{},
    bind: ?*Expr = null,

    /// A plain store evaluates the value before looking up the place. A
    /// compound update reads the old value first, unless its place is made by a call.
    pub fn rhsFirst(a: Assign) bool {
        return a.op == null or a.bind != null;
    }
};

/// `xs[a..<b] = src`: the items of `src`, a slice of plain data, copied over the run
/// `start..<end` (`..=` when `inclusive`, a bound left out as in a slice) of the place that
/// local `local` and `path` reach, of `type`, a `List`, an array or a slice, bit for bit, as
/// one C `memmove`, so the two may overlap. `src` is worked out first, then the place and
/// the bounds, checked as a slice's at `loc`; lengths that differ panic at `at` before
/// anything is written, with `fix`, the run as long as `src`, as written.
pub const CopyRun = struct { local: u32, path: []const Step, type: Type, start: ?*Expr, end: ?*Expr, inclusive: bool, src: *Expr, fix: []const u8, loc: Loc, at: Loc };

/// A narrowing in one match arm. Its address identifies the narrowing, not just the variant.
pub const VariantArm = struct {
    index: u32,
};

pub const FieldAccess = struct {
    object: *Expr,
    index: u32,
    arm: ?*const VariantArm = null,

    pub fn step(m: FieldAccess) Step {
        return if (m.arm) |arm| .{ .variant_field = .{ .arm = arm, .index = m.index } } else .{ .field = m.index };
    }
};

pub const VariantMember = struct { arm: *const VariantArm, index: u32 };

/// One step to a part of a value: a field (including a narrowed variant's field),
/// a narrowed payload, a result's error, or an item of a `List` or array.
pub const Step = union(enum) { field: u32, variant_field: VariantMember, payload, error_of, index: Index };

/// Item `index`, a `usize`, of a `List`, whose fields `items` and `count` are the
/// pointer to its items and their number, or of an array, which holds its items in place:
/// an index past the last item panics at `loc`.
pub const Index = struct {
    index: *Expr,
    of: union(enum) { list: struct { items: u32, count: u32 }, array },
    loc: Loc,
};

/// A loop whose condition is evaluated before each pass. An endless `for {}` has none.
pub const Loop = struct {
    cond: ?*Expr = null,
    body: []Stmt,
    /// The body's `}`, where a pass drops what it declared: the line a cleanup's frame names.
    body_end: ?Loc = null,
};

/// `for counter in start..<end` (or `..=` when `inclusive`). The bounds are evaluated once,
/// start first, and the counter counts up by one; it is null for `_`. A range whose start
/// is past its end runs zero times.
pub const Range = struct {
    counter: ?u32,
    type: Type,
    start: *Expr,
    end: *Expr,
    inclusive: bool,
    reversed: bool = false,
    body: []Stmt,
    /// The body's `}`, where a pass drops what it declared: the line a cleanup's frame names.
    body_end: ?Loc = null,
    /// This pass consumes exactly the next item of this owning run before
    /// entering the rest of its body. The range counter indexes the run.
    prefix_run: ?u32 = null,
};

/// `for item in list`: `list`, a `List`, is evaluated once, and the body runs for each
/// of its items in turn, with local `item` reading it in place: a view, which owns nothing,
/// or a copy of a primitive; for `for item in mut list`, the item's address (`Local.by_ref`).
/// It is null for `_`. `items` and `count` are the list's fields (see `Index`). The body
/// can't change the list, so its items stay where they are.
pub const Each = struct {
    item: ?u32,
    list: *Expr,
    items: u32,
    count: u32,
    body: []Stmt,
    /// The body's `}`, where a pass drops what it declared: the line a cleanup's frame names.
    body_end: ?Loc = null,
    /// `n` of `for part in list.chunks(n)`, evaluated once, before the first pass: `item` is
    /// then a slice of the next `n` items each pass, the last run shorter, held by value.
    chunk: ?*Expr = null,
    reversed: bool = false,
    /// List expression (or `chunks` name, where `n == 0` panics).
    loc: ?Loc = null,
    /// `i` of `for i, x in xs`: the index of the item, a `usize`.
    index: ?u32 = null,
};

/// `for item in c.name(args)`, a loop over an iterator (design/control-flow.md, Loops over
/// items): `call`'s receiver and arguments are worked out once, before the first pass, and
/// held to the loop's end; the iterator runs, and each of its `yield`s runs `body` with local
/// `item` its value (null for `_`), a view or a value the pass owns, by the iterator's `view`.
/// `captures` names the enclosing locals used by `body`, not by `call` alone.
pub const Iterate = struct {
    /// Occurrence in the checker body or enclosing iterator-loop body, even
    /// if a backend delegates this loop instead of outlining a callback.
    occurrence: u32,
    call: Call,
    item: ?u32,
    /// `i` of `for i, x in …`: the count of the passes from 0, the loop's own.
    index: ?u32,
    /// The first local declared by the loop: the item, the count, then the body's.
    first: u32,
    captures: []const Capture,
    body: []Stmt,
    /// The item name or `_`, where the pass drops a discarded item, not the iterator call.
    item_loc: Loc,
    /// The body's `}`, where a pass drops what it declared: the line a cleanup's frame names.
    /// Out of line: `Iterate` is one of the largest kinds of `Stmt`.
    body_end: ?*const Loc = null,

    pub const Capture = struct {
        local: u32,
        uses: Uses,
    };

    /// A local can be used in several ways, including through different projections.
    /// A writable borrow is a possible write, even without an explicit store.
    pub const Uses = packed struct(u8) {
        read: bool = false,
        write: bool = false,
        borrow: bool = false,
        move: bool = false,
        padding: u4 = 0,

        pub fn merge(a: Uses, b: Uses) Uses {
            return @bitCast(@as(u8, @bitCast(a)) | @as(u8, @bitCast(b)));
        }
    };
};

/// The statements of a block, and the value it gives if it is a block of an `if` or a
/// `match` that gives one. A block that leaves with `return` gives none.
pub const Block = struct {
    stmts: []Stmt,
    value: ?*Expr = null,
    /// The block's `}`, where it drops what it declared: the line a cleanup's frame names.
    end: ?Loc = null,
};

/// `if conds[0] { blocks[0] } else if conds[1] { blocks[1] } … else { blocks[n] }`: there is
/// one more block than conditions when there is an `else`. Each condition is evaluated only
/// if those before it are false.
pub const If = struct {
    conds: []*Expr,
    blocks: []Block,
};

/// A `match` on an enum, a number or a `String`: `subject` is evaluated once, and the
/// block of the value that holds it runs, or the last block when none does. One block per
/// arm, however many values it lists, in the arms' order: the last block is the `_` arm, or
/// the last arm when the arms cover every value. Arms that can never match are left out.
pub const Match = struct {
    subject: *Expr,
    values: []const Values,
    /// Per value: the index of its arm's block. Values of the last block's arm need no test.
    arms: []const u32,
    blocks: []Block,
    /// On an optional: the block that runs where `subject` is null. `values` and `blocks`
    /// then match what it holds.
    null_block: ?Block = null,
    /// On a `String`: the bytes value `i` stands for, compared as `==` compares.
    strings: []const []const u8,
};

/// The values from `min` to `max`, both included, of a number type, or of an enum, whose
/// variant `i` is the number `i`, or one string, `Match.strings[min]`.
pub const Values = struct { min: i128, max: i128 };

/// A part of an interpolation (see `Expr.Kind.interp`): bytes, or a value written as `spec`
/// says, with the `usize` of a width or places from a name, `w$` or `.p$`. Places of a
/// number past 100 panic at `loc`, the spec, or without one the value, where a development
/// build's stack trace names a type's own `format` called.
pub const Piece = union(enum) {
    bytes: []const u8,
    value: struct { expr: *Expr, spec: Spec, width: ?*Expr = null, places: ?*Expr = null, loc: ?Loc = null },
};

/// A number type's constant a generic body names on a type parameter, as `T.MAX`
/// (design/expressions.md, Numeric constraints).
pub const TypeConst = enum {
    min,
    max,
    inf,
    nan,
    epsilon,

    /// Its value as a literal of the number type `t`: `MIN` and `MAX` of an integer type,
    /// `INF`, `NAN`, `MAX` (the largest finite) and `EPSILON` (the gap above 1.0) of a float.
    pub fn of(k: TypeConst, t: Type) Expr.Kind {
        if (t.isInt()) return .{ .int = if (k == .min) t.min() else t.max() };
        const f32_ = t == .f32;
        return .{ .float = switch (k) {
            .inf => std.math.inf(f64),
            .nan => std.math.nan(f64),
            .max => if (f32_) std.math.floatMax(f32) else std.math.floatMax(f64),
            .epsilon => if (f32_) std.math.floatEps(f32) else std.math.floatEps(f64),
            .min => unreachable,
        } };
    }
};

pub const Expr = struct {
    type: Type,
    kind: Kind,
    /// A read of a declared constant folded to an array literal.
    constant_array: bool = false,
    /// An explicit std take of the next item, not a raw load.
    run_item: ?RunItem = null,
    intent: Intent = .{},
    /// Source position for a kind that does not already carry one.
    origin: ?*const Loc = null,

    pub const RunItem = struct {
        run: u32,
        index: u32,
    };

    pub const Intent = packed struct(u16) {
        /// Backing and item transfer for an owning slice formal.
        items: enum(u2) { snapshot, array, list, forward } = .snapshot,
        /// Delivery at the checked return or yield edge.
        output: enum(u2) { by_value, borrow, borrow_success, forward } = .by_value,
        /// A non-owning String descriptor backed by static bytes.
        static_string: bool = false,
        write_back: bool = false,
        /// A checked take, including a narrowed arm of a taken sum.
        take: bool = false,
        /// The backing field read confined to a checked run take's address.
        run_base: bool = false,
        /// A primitive operand that another operand of its call or comparison changes or
        /// frees, or an earlier `mut` one changes in the call: it was let go because a
        /// primitive is copied at its turn, so a read-only formal that would read it where
        /// it lies reads that copy.
        copied_at_turn: bool = false,
        _: u7 = 0,
    };

    /// A literal part of a folded constant. A record carries the active arm
    /// when it is a variant, with only that arm's fields.
    pub const Constant = union(enum) {
        array: []const *Expr,
        record: struct { fields: []const *Expr, variant: ?u32 = null },
        int: i128,
        float: f64,
        bool: bool,
        string: []const u8,
    };

    pub fn constantValue(x: *const Expr) ?Constant {
        return switch (x.kind) {
            .array_lit => |items| .{ .array = items },
            .struct_lit => |r| .{ .record = .{ .fields = r.fields } },
            .variant => |v| .{ .record = .{ .fields = v.fields, .variant = v.index } },
            .int => |n| .{ .int = n },
            .float => |f| .{ .float = f },
            .bool => |b| .{ .bool = b },
            .string => |s| .{ .string = s },
            else => null,
        };
    }

    pub fn location(x: *const Expr) ?*const Loc {
        return switch (x.kind) {
            .call => |c| c.loc orelse x.origin,
            inline else => |*p| switch (@typeInfo(@TypeOf(p.*))) {
                .@"struct" => if (@hasField(@TypeOf(p.*), "loc")) loc: {
                    if (@TypeOf(p.loc) == Loc) break :loc &p.loc;
                    break :loc if (p.loc) |*at| at else x.origin;
                } else x.origin,
                else => x.origin,
            },
        };
    }

    /// `walk.Walk` visits ordinary expression kinds by reflection.
    pub const Kind = union(enum) {
        /// The value always fits `type`.
        int: i128,
        /// A string literal, a `String` that owns nothing: its bytes are in the binary.
        string: []const u8,
        /// Evaluate all holes, then write the pieces in order. The result is a new `String`
        /// unless `out` is set (`String.append`), in which case it writes into that place.
        interp: struct { out: ?*Expr = null, pieces: []const Piece },
        /// `x.format(mut out)` for a type that doesn't write its own: `value` written at the
        /// end of `out`, a `ref` to a `String`.
        format: struct { value: *Expr, out: *Expr, loc: Loc },
        /// `String.from(own list)`: the string that takes over the bytes of `list`,
        /// a `List<u8>` moved in.
        list_str: *Expr,
        /// The length of `operand`, a `String`, in bytes: a `usize`.
        str_len: *Expr,
        /// An item of `object`, a `List`, read in place: a view, which owns nothing.
        list_index: struct { object: *Expr, at: Index },
        /// `object[start..<end]`, or `..=` when `inclusive`, a view of the bytes of
        /// `object`, a `String`, that owns nothing. A bound left out is null: the start
        /// is then 0, and the end the length. A bound past the length, or a start past the
        /// end, panics at `loc`.
        str_slice: struct { object: *Expr, start: ?*Expr, end: ?*Expr, inclusive: bool, loc: Loc },
        /// `object[start..<end]`, or `..=` when `inclusive`, of `object`, a `List` or a
        /// slice: the slice `type` of its items from `start`, which owns nothing. Bounds as
        /// for `str_slice`, checked against the number of items.
        list_slice: struct { object: *Expr, start: ?*Expr, end: ?*Expr, inclusive: bool, loc: Loc },
        /// `operand`, a `List`, borrowed where the slice `type` is taken: a view of all its
        /// items, which owns nothing.
        as_slice: *Expr,
        /// `operand`, an array, viewed as the slice `type` of all its items, which owns
        /// nothing: where a slice is taken, sliced, looped over or called on. The items
        /// are those of the place `operand` reads, not of a copy.
        array_slice: *Expr,
        /// `operand`, an array or a `List` moved in where `own []T` takes the items
        /// (the slice `type`): a view of them, which the callee owns. The storage stays the
        /// caller's: an array's in its temporary, and a list's allocation is freed at the end
        /// of the statement, after the call, with no item in it dropped.
        own_items: *Expr,
        /// `[a, b, c]`, the array `type`, with a value for each item, in order, which is
        /// the order they are evaluated in.
        array_lit: []*Expr,
        /// `[a, b, c]` where a call or loop borrows the items read-only. As `array_lit`, but
        /// the array doesn't own its items: a place is read where it lies, and a new value is
        /// dropped when the statement ends, or on any exit from the loop.
        borrowed_items: []*Expr,
        /// `[N]T.filled(value)`: the array `type` of `N` copies of `value`, borrowed, each
        /// a clone at `loc` for a type that isn't plain data.
        array_filled: struct { value: *Expr, loc: Loc },
        /// `operand.bytes()`: the bytes of `operand`, a `String`, as a `[]u8` that owns
        /// nothing.
        str_bytes: *Expr,
        /// `String.over(operand)`: the bytes of `operand`, a `[]u8` (a `List<u8>` or a
        /// `[N]u8` borrowed as one), as a `String` that owns nothing, which lies where they do.
        bytes_str: *Expr,
        /// `operand`, a slice, borrowed with `mut` where the place it views has another type, a
        /// `List`, or is a slice of one: its address, as a `mut` parameter takes it,
        /// of a copy of it held for the call.
        borrowed_slice: *Expr,
        /// `f64.parse(text)`: the value of `text`, a `String`, as a `?f64`, null when it is
        /// no number of the grammar or rounds to an infinity. An integer type's `parse` is
        /// `std`'s (`std/string.kova`).
        parse: *Expr,
        /// `T.checked(operand)`, of a number: the optional `type` of the integer `T`, null
        /// where the conversion `T(operand)` would fail its check.
        checked_convert: *Expr,
        /// `T.wrap(operand)`, of an integer: the integer `type` with the operand's low bits,
        /// two's complement, whatever the width of either.
        wrap_convert: *Expr,
        /// `f64.to_bits(operand)` or `f64.from_bits(operand)` (and `f32`'s): the operand's
        /// bits as `type`, a float and the unsigned integer of its width (`Type.bitsPair`).
        bits_convert: *Expr,
        /// A float of `type`. For an `f32`, the value is one an `f32` holds.
        float: f64,
        /// A float literal of `type`, a type parameter under `std::Float`: the literal
        /// rounded once to each float type, of which an instance takes its type
        /// argument's as a `float` (`instances.zig`). An `int` of such a type is made a
        /// `float` there too.
        param_float: struct { f64: f64, f32: f64 },
        /// `T.MIN`, `T.MAX`, `T.INF`, `T.NAN` or `T.EPSILON` of `type`, a type parameter
        /// under a numeric constraint: an instance takes its type argument's as a literal
        /// (`TypeConst.of`).
        type_const: TypeConst,
        bool: bool,
        /// An index into the body's locals: its value, read where it is.
        local: u32,
        /// Local `i`'s value, moved out of it here: the local no longer owns it, and the
        /// value it is moved into does.
        moved: u32,
        /// The part of local `local` that `path` reaches, moved out of it here: a field, a
        /// field of a field, or a field of the variant a `match` found. The local no longer
        /// owns that part, and drops only the rest. What an `indirect` field pointed to is
        /// taken off the heap, and the allocation is freed.
        taken: struct {
            local: u32,
            path: []const Part,
            /// The checked field expression when its path goes through a variant.
            projection: ?*Expr = null,
        },
        /// The part of `object`, a new value that nothing names, such as a call's result,
        /// that `path` reaches through fields of structs, moved out of it here. The rest of
        /// the value is dropped at the end of the statement, as any temporary is. What an
        /// `indirect` field pointed to is taken off the heap, and the allocation is freed.
        taken_from: struct { object: *Expr, path: []const Part },
        neg: struct { operand: *Expr, loc: Loc },
        not: *Expr,
        /// `~x`, the bits of an integer flipped.
        bit_not: *Expr,
        binary: struct { op: BinOp, lhs: *Expr, rhs: *Expr, loc: Loc },
        /// `mask.select(a, b)`: lane by lane, `a`'s where `mask`'s is true, else `b`'s, two
        /// vectors of `type` whose mask `mask` is (design/expressions.md, SIMD vectors).
        select: struct { mask: *Expr, a: *Expr, b: *Expr },
        /// A conversion to `type`.
        convert: struct { operand: *Expr, loc: Loc },
        /// A call of a function that returns `type`.
        call: Call,
        /// A call of a C function of a package's `c.h`, by its checked name (see `CHeader`).
        c_call: struct { name: []const u8, args: []const CArg },
        /// `ptr::call(f, args…)`: a call through `through`, a C function pointer, never null,
        /// called through its export type or through a wrapper in C's side file.
        c_pointer_call: struct { through: *Expr, target: union(enum) { export_fn: *const ExportFn, side: []const u8 }, args: []const CArg },
        /// The address of a C function, of `type`, a `?*` to a C function: `symbol`, an entry
        /// of an `export fn` the image defines, of C's exact type (see `Callback`), or
        /// a C function of `c.h`, by its checked name.
        c_function: []const u8,
        /// `c::T.zero()` of a C struct: a value of it with every byte zero, its padding
        /// included.
        c_zero,
        /// Field `index` of a struct value.
        field: FieldAccess,
        /// A value of struct `type`, with a value for each field, in the order of the
        /// declaration, which is the order they are evaluated in. The value of an
        /// `indirect` field is moved to the heap, and `loc` is where that is reported if
        /// there is no memory. With `view`, a field is given a view: the value is a view,
        /// which owns nothing (design/memory.md, Returning a view).
        /// With `borrowed`, given where a read-only parameter takes it, the call borrows its fields,
        /// as `borrowed_items` its items, and owns none of them; no field is `indirect`.
        struct_lit: struct { fields: []*Expr, loc: Loc, view: bool = false, borrowed: bool = false },
        /// An `if` that gives a value: every block either gives one of `type` or returns.
        @"if": If,
        /// Variant `index` of the enum `type`, with a value for each of its fields, in the
        /// order of the declaration, which is the order they are evaluated in. `loc` is as
        /// for `struct_lit`, for a variant with fields, and so is `borrowed`.
        variant: struct { index: u32, fields: []*Expr = &.{}, loc: ?Loc = null, borrowed: bool = false },
        /// `operand.clone()`, the deep copy of a value that is not plain data, which
        /// allocates, at `loc`.
        clone: struct { operand: *Expr, loc: Loc },
        /// The optional `type` that is null.
        null,
        /// The optional `type` holding a value of its item type.
        wrap: *Expr,
        /// What an optional holds, read in place with no check: a test for null has
        /// narrowed it, so the checker has proved it is not null here. Of a `T!E`, the
        /// `T`, which a test of its error has proved it holds.
        payload: *Expr,
        /// The error of a `T!E`, read in place: a `?E`, null when it holds a value.
        error_of: *Expr,
        /// The `T!E` `type` holding a value of `T`, or for `!E`, none. For `!E` it
        /// may hold a `try` of type `void`, which is evaluated first, for its error.
        ok: ?*Expr,
        /// The `T!E` `type` holding an error, of `E`.
        fail: *Expr,
        /// `try operand`: `operand`, a `T!E`, is evaluated, and when it holds an error, that
        /// error leaves. In a function, which returns the `T!E` `ret` of the same `E`, it is
        /// returned; in a test (`ret` null), it is printed with `loc` and fails the test.
        /// Otherwise the value is the `T`, of `type`, or for `!E`, none.
        @"try": struct { operand: *Expr, ret: ?Type, loc: Loc },
        /// `optional ?? alt`: the item `optional` holds, of `type`, or when it is null,
        /// `alt`, which is evaluated only then.
        default: struct { optional: *Expr, alt: *Expr },
        /// The place `local`, then each step of `path` (see `Assign`), of `type`, borrowed by a
        /// `mut` parameter: its address, which is taken when its turn comes.
        /// `copied`: the place is a field C put off its alignment, so the callee borrows a
        /// copy, written back once the call returns.
        ref: struct { local: u32, path: []const Step, copied: bool = false },
        /// The place a call hands out, `call` (see `Place`), made where it is borrowed: local
        /// `local` is given its address, then `then` computes the value (a projection or a
        /// view such as a slice of its items). The scoped binding does not change that value's mode.
        place_bound: struct { local: u32, call: *Expr, then: *Expr },
        /// `operand`, a struct or an enum, borrowed as the interface `type`: its address and
        /// table `table` of `Module.tables`, which the instances give. With `borrowed`, the
        /// operand is a `ref`, and the result is the address of the interface value, as a
        /// `mut` parameter takes it.
        dyn: struct { operand: *Expr, table: u32 = 0, borrowed: bool },
        /// `operand`, of an interface that extends interface `type`, borrowed as that one: its
        /// value's address, and the table its own holds for `type`. With `borrowed`, the
        /// operand is the address of the interface value, and so is the result.
        upcast: struct { operand: *Expr, borrowed: bool },
        /// In a `Spawn`'s `write`: the result of the task whose write is being made, moved
        /// out of its record; with `value`, the value of its `T!E`, which holds no error.
        task_result: struct { value: bool },
        /// In a `Spawn`'s `write`: slot `k` of the task's record, an index evaluated on the
        /// `spawn`'s line (see `Spawn.slots`).
        task_slot: u32,
        /// Synthetic `!E` operand of `Group.fail`. Lowering takes the error
        /// from the group at its closing brace.
        group_error,
        /// `operand.hash()`, a `u64`, of an integer, a `bool` or a `String`, which the
        /// compiler hashes, or of a type that implements `std::Hash`, whose `hash` it calls.
        hash: struct { operand: *Expr, loc: Loc },
        /// `ptr::nowhere()`: the raw pointer `type` that points nowhere, C's `NULL`.
        ptr_null,
        /// `ptr::add(ptr, index)`: the raw pointer `index` items past `ptr`, unchecked.
        /// `wraps`: a package's, any `index`, which C's `p + i` can't take past one beyond the
        /// end of what `ptr` points into even where nothing follows it, so the C works it out
        /// on the address as a number. `std`'s keep inside what they point into, and stay C's
        /// own `p + i`, which its optimisers see through (design/memory.md, Raw pointers).
        ptr_add: struct { ptr: *Expr, index: *Expr, wraps: bool = false },
        /// `ptr::item(ptr, index)`: item `index` of those `ptr` points to, read in place and
        /// unchecked: a view, which owns nothing.
        ptr_at: struct { ptr: *Expr, index: *Expr },
        /// `ptr::of(mut place)`: the address of `place`, a `ref`, as the raw pointer `type`; or of
        /// `s[i]`, a `list_index` of a `String`'s bytes, where its checked index finds it.
        ptr_of: *Expr,
        /// A raw pointer, `Ptr<T>` or `?Ptr<T>`, where an `AnyPtr` or a `?AnyPtr`, `type`, is expected:
        /// the same pointer.
        as_void: *Expr,
        /// `ptr::read(ptr)`: the value `ptr` points to, moved out: the place no longer owns
        /// it, and the result does.
        ptr_read: *Expr,
        /// `ptr::read_string(ptr)`, a `?String`: the bytes at `ptr`, a `Ptr<u8>` or a `?Ptr<u8>`, up
        /// to the NUL, copied into a `String` the result owns; null for a null `ptr`.
        ptr_read_string: *Expr,
        /// A `List<u8>` copied from `count` bytes at `ptr`.
        ptr_read_bytes: struct { ptr: *Expr, count: *Expr, loc: Loc },
        /// `ptr::copy(dst, src)`, of type `void`: the items of a slice copied to or from the
        /// place a raw pointer points to, bit for bit, as C's `memmove`, so the two may
        /// overlap. `args` are the two as written, destination first: one `.items`, the
        /// slice (borrowed with `mut` where it is the destination), and one `.pointer`, a
        /// `Ptr<T>` or `?Ptr<T>` (`AnyPtr` for a byte slice). The count is the slice's; a null
        /// pointer with a nonempty slice panics at `loc`.
        ptr_copy_items: struct { args: []const CArg, loc: Loc },
        /// `ptr::resize(ptr, count)`: the allocation `ptr` points to, or none for a null one,
        /// moved to one with room for `count` items; out of memory panics at `loc`.
        ptr_resize: struct { ptr: *Expr, count: *Expr, loc: Loc },
        /// Initialize `count` reserved items only if a repeated byte represents `seed`.
        /// False leaves the storage untouched. This is private to std.
        ptr_try_fill_bytes: struct { ptr: *Expr, count: *Expr, seed: *Expr, loc: Loc },
        /// `ptr::drops(ptr)`, a `bool`: whether a value of type `ptr_drops`, what `ptr` points
        /// to, has anything to drop, known for each instance; `ptr` isn't evaluated.
        ptr_drops: Type,
        /// The address of function `func`, a value of the function type `type`. Of a
        /// generic function, `type_args` are its type arguments, as a call's are, until the
        /// module is checked and `func` names the instance. Where `type` takes with `own` a
        /// value the function borrows, it is the address of the function `Module.thunks`
        /// gives for the two.
        func: struct { func: u32, type_args: []const Type = &.{} },
        /// An anonymous function, by index in the body's `anons`: a value of the function
        /// type `type` given to a parameter of that type for the call, a callback, whose
        /// context holds what it reads of the body it is written in.
        anon: u32,
    };
};

/// `fn(a: u32, b: u32) bool { … }`, an anonymous function (see `Expr.Kind.anon`). Its body's first
/// `first_param` locals are those of the body it is written in, by the same index; its
/// `params` parameters follow, then its own locals. Of the first, it reads only those of
/// `captures`, each what `value` reads where the anonymous function is evaluated.
/// It borrows them read-only; the receiving call cannot change or take them. A function it calls panics at `loc`, its
/// line, when it is in `std`'s source.
pub const Anon = struct {
    body: Body,
    /// The original expression's half-open byte span, retained through specialization.
    span: [2]u32 = .{ 0, 0 },
    first_param: u32,
    params: u32,
    ret: ?Type,
    captures: []const Capture,
    file: []const u8,
    in_std: bool,
    /// As `Function.own_lines`.
    own_lines: bool = false,

    pub const Capture = struct { local: u32, value: *Expr };
};

/// Canonical checked value types and their target-independent shapes.
pub const value_types = struct {
    pub const Access = enum { read, write };
    pub const Ownership = enum { copy, own };

    /// A structural type key. Reuse the checked type interner for leaves and for
    /// the order of wrappers; the semantic constructor describes the success
    /// leaf, except for places of whole objects. No target pointer type is interned.
    pub const ValueTypeId = struct {
        source: C.Type,
        mode: ValueTypeId.Mode = .value,

        pub const Mode = enum(u8) {
            value,
            copy,
            read_view,
            write_view,
            read_place,
            write_place,
            read_place_leaf,
            write_place_leaf,
            write_place_success,
            callback,
            item_run,
            group_handle,
        };

        pub const Type = union(enum) {
            unit,
            data: struct { source: C.Type, ownership: Ownership },
            view: struct { source: C.Type, access: Access },
            place: struct { stored: ValueTypeId, access: Access },
            optional: ValueTypeId,
            result: struct { ok: ValueTypeId, err: ValueTypeId },
            callback: C.Type,
            item_run: C.Type,
            group_handle,
        };

        /// A read-only return origin carries any optional tags around the
        /// payload's place; the caller need not have a stored optional cell.
        pub fn readOriginMode(source: C.Type) ValueTypeId.Mode {
            return if (source.isOptional()) .read_place_leaf else .read_place;
        }

        pub fn with(v: ValueTypeId, source: C.Type) ValueTypeId {
            return .{ .source = source, .mode = v.mode };
        }

        pub fn withMode(v: ValueTypeId, mode: ValueTypeId.Mode) ValueTypeId {
            return .{ .source = v.source, .mode = mode };
        }

        /// `write_place_success` names a result whose success is a place; of a
        /// type that isn't a result (the success `try` hands on), it is that place.
        pub fn canonical(v: ValueTypeId) ValueTypeId {
            return if (v.mode == .write_place_success and !v.source.isUnion()) v.withMode(.write_place) else v;
        }

        pub fn unpack(id: ValueTypeId, types: C.Decls) ValueTypeId.Type {
            const v = id.canonical();
            switch (v.mode) {
                .read_place, .write_place => return .{ .place = .{
                    .stored = .{ .source = v.source },
                    .access = if (v.mode == .read_place) .read else .write,
                } },
                .group_handle => return .group_handle,
                else => {},
            }
            const t = v.source;
            if (t.isOptional()) return .{ .optional = v.with(t.item()) };
            if (t.isUnion()) return .{ .result = .{ .ok = v.with(t.unionValue()), .err = .{ .source = t.unionError() } } };
            if (t == .void) return .unit;
            const d = declaration(types, t);
            return switch (v.mode) {
                .value, .copy => if (d != null and d.?.slice != null)
                    .{ .view = .{ .source = t, .access = .read } }
                else
                    .{ .data = .{ .source = t, .ownership = if (v.mode == .value and owns(types, t)) .own else .copy } },
                .read_view, .write_view => .{ .view = .{ .source = t, .access = if (v.mode == .read_view) .read else .write } },
                .read_place_leaf, .write_place_leaf => .{ .place = .{
                    .stored = .{ .source = t },
                    .access = if (v.mode == .read_place_leaf) .read else .write,
                } },
                .callback => .{ .callback = t },
                .item_run => .{ .item_run = if (d) |decl| decl.slice orelse t else t },
                .read_place, .write_place, .write_place_success, .group_handle => unreachable,
            };
        }

        pub fn needsDrop(v: ValueTypeId, types: C.Decls) bool {
            return switch (v.unpack(types)) {
                .data => |d| d.ownership == .own,
                .item_run => |t| owns(types, t),
                .optional => |inner| inner.needsDrop(types),
                .result => |r| r.ok.needsDrop(types) or r.err.needsDrop(types),
                else => false,
            };
        }
    };

    fn declaration(types: C.Decls, t: C.Type) ?*const C.TypeDecl {
        return if (t.namedIndex()) |i| declAt(types, i) else null;
    }

    fn owns(types: C.Decls, t: C.Type) bool {
        const leaf = t.base();
        if (leaf.isUnion()) return owns(types, leaf.unionValue()) or owns(types, leaf.unionError());
        if (leaf == .string) return true;
        return if (declaration(types, leaf)) |d| d.needs_drop else false;
    }

    /// The address lane belongs to the lowered form rather than the checker's
    /// source types. Realizing its width and classifying it at calls are separate.
    pub const Lane = union(enum) { scalar: C.Type, vector: C.Type, ptr };
    pub const Niche = union(enum) { none, null_ptr, zero_field: u32 };

    pub const Shape = union(enum) {
        unit,
        lane: Lane,
        raw_pointer: C.Type,
        function: C.Type,
        address: ValueTypeId,
        object: C.Type,
        copy_view: C.Type,
        c_object: *const C.CRecord,
        string: enum { owned, non_owning },
        slice: C.Type,
        optional: struct { payload: ValueTypeId, niche: Niche },
        result: struct { ok: ValueTypeId, err: ValueTypeId },
        interface: C.Type,
        callback: C.Type,
        item_run: C.Type,
        group_handle,

        fn niche(shape: Shape, types: C.Decls) Niche {
            return switch (shape) {
                // A raw pointer's optional is C's `T *`: null is absent, so wrapping a
                // null `Ptr<T>` (`ptr::nowhere()`) gives `null`.
                .string, .address, .function, .raw_pointer, .group_handle => .null_ptr,
                .object, .copy_view => |t| if (declaration(types, t).?.null_field) |f| .{ .zero_field = f } else .none,
                else => .none,
            };
        }
    };

    /// Children are symbolic type keys, not flattened byte layouts. The type
    /// declaration supplies field order, variant arms, array length and C contract.
    pub fn layout(types: C.Decls, id: ValueTypeId) Shape {
        return switch (id.unpack(types)) {
            .unit => .unit,
            .data => |d| leafLayout(types, d.source, false, d.ownership),
            .view => |v| leafLayout(types, v.source, true, .copy),
            .place => |p| .{ .address = p.stored },
            .optional => |p| .{ .optional = .{ .payload = p, .niche = value_types.layout(types, p).niche(types) } },
            .result => |r| .{ .result = .{ .ok = r.ok, .err = r.err } },
            .callback => |f| .{ .callback = f },
            .item_run => |t| .{ .item_run = t },
            .group_handle => .group_handle,
        };
    }

    /// Descriptor leaf layout needs only the source type and its declared slice
    /// item, so the facts producer can query it before checked declarations exist.
    pub fn descriptorLayout(t: C.Type, slice_item: ?C.Type, ownership: Ownership) ?Shape {
        if (t == .string) return .{ .string = if (ownership == .own) .owned else .non_owning };
        return if (slice_item) |item| .{ .slice = item } else null;
    }

    /// A read view of a number, `bool` or vector is a copy of its lanes: it
    /// keeps nothing of the storage it was read from.
    pub fn laneView(t: C.Type) bool {
        return t.isNumber() or t == .bool or t.isLanes();
    }

    fn leafLayout(types: C.Decls, t: C.Type, view: bool, ownership: Ownership) Shape {
        const d = declaration(types, t);
        if (d) |decl| std.debug.assert(!decl.generic and t != .err);
        if (descriptorLayout(t, if (d) |decl| decl.slice else null, ownership)) |shape| return shape;
        if (t.isLanes()) return .{ .lane = .{ .vector = t } };
        const decl = d orelse return .{ .lane = .{ .scalar = t } };
        if (decl.interface != null) return .{ .interface = t };
        if (decl.func != null) return .{ .function = t };
        if (decl.pointee != null or decl.c_signature != null or decl.export_fn != null) return .{ .raw_pointer = t };
        if (view) {
            if (decl.copies_view) return .{ .copy_view = t };
            return .{ .address = .{ .source = t } };
        }
        if (decl.c_record) |record| return .{ .c_object = record };
        return .{ .object = t };
    }

    test "optional wrappers preserve presence independently of places and views" {
        const addressed: C.Type = .ofNamed(0);
        const record: C.Type = .ofNamed(1);
        const types: C.Decls = .init(&.{
            .{ .name = "Addressed", .fields = &.{}, .variants = null, .needs_drop = true },
            .{ .name = "Record", .fields = &.{}, .variants = null, .copies_view = true },
        });
        const view: ValueTypeId = .{ .source = addressed.optional().optional(), .mode = .read_view };
        const outer = value_types.layout(types, view).optional;
        try std.testing.expect(outer.niche == .none);
        const inner = value_types.layout(types, outer.payload).optional;
        try std.testing.expect(inner.niche == .null_ptr);
        try std.testing.expect(value_types.layout(types, inner.payload) == .address);
        const place = value_types.layout(types, .{ .source = addressed.optional(), .mode = .write_place });
        try std.testing.expect(place == .address and place.address.source.isOptional());
        try std.testing.expect(value_types.layout(types, .{ .source = record, .mode = .read_view }) == .copy_view);
        try std.testing.expect(value_types.layout(types, .{ .source = record }) == .object);
        const opt_string: C.Type = C.Type.string.optional();
        const opt = value_types.layout(types, .{ .source = opt_string, .mode = .read_view }).optional;
        try std.testing.expect(opt.niche == .null_ptr and value_types.layout(types, opt.payload).string == .non_owning);
        try std.testing.expect(value_types.layout(types, .{ .source = C.Type.u64.optional() }).optional.niche == .none);
        const result = value_types.layout(types, .{ .source = C.Type.errorUnion(opt_string, addressed), .mode = .read_view }).result;
        try std.testing.expect(!result.ok.needsDrop(types) and result.err.needsDrop(types));
    }
};

/// Immutable body facts.
pub const facts = struct {
    const V = value_types;

    pub const ValueTypeId = V.ValueTypeId;
    pub const layout = V.layout;

    pub const OccId = enum(u32) { root, _ };
    pub const BindingId = enum(u32) { _ };
    pub const PlaceId = enum(u32) { _ };

    /// Module-local declaration identity. Specialization supplies its interned
    /// function index, which identifies the canonical substitution in this module.
    pub const BodyKey = struct {
        root: Root,
        instance: u32 = template,
        lexical: ?*const Frame = null,

        pub const template = std.math.maxInt(u32);
        pub const Root = packed struct(u32) { ordinal: u31, test_: bool = false };
        pub const Frame = struct { parent: ?*const Frame, ordinal: u32 };

        pub fn nested(key: BodyKey, a: std.mem.Allocator, ordinal: u32) !BodyKey {
            const frame = try a.create(Frame);
            frame.* = .{ .parent = key.lexical, .ordinal = ordinal };
            var out = key;
            out.lexical = frame;
            return out;
        }

        pub fn hash(key: BodyKey) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(std.mem.asBytes(&key.root));
            h.update(std.mem.asBytes(&key.instance));
            var rest = key.lexical;
            while (rest) |frame| : (rest = frame.parent) h.update(std.mem.asBytes(&frame.ordinal));
            return h.final();
        }

        pub fn eql(a: BodyKey, b: BodyKey) bool {
            if (@as(u32, @bitCast(a.root)) != @as(u32, @bitCast(b.root)) or a.instance != b.instance) return false;
            var left = a.lexical;
            var right = b.lexical;
            while (left != right) {
                const l = left orelse return false;
                const r = right orelse return false;
                if (l.ordinal != r.ordinal) return false;
                left = l.parent;
                right = r.parent;
            }
            return true;
        }
    };

    /// A home is not necessarily a place. In particular, materializing a snapshot
    /// does not give it the storage identity of the value it snapshots.
    pub fn TypedValue(comptime Repr: type) type {
        return struct {
            type: ValueTypeId,
            repr: Repr,
            place: ?PlaceId = null,
        };
    }

    pub const Signature = struct {
        formals: facts.Range,
        result: ValueTypeId,
        result_role: enum { returned, yielded } = .returned,
        in_formal: ?u32 = null,
        convention: union(enum) { kova, indirect: C.Type, interface: u32, foreign: *const C.ExportFn } = .kova,
    };

    pub const Role = enum(u3) { root, binding, expression, statement, block, call, destination };

    pub const Occurrence = extern struct {
        parent: OccId,
        /// Exclusive end in the original template, including any omitted children.
        end: u32,
        meta: packed struct(u32) { role: Role, value: u29 },

        // Reserve an index for untyped rows; even a body with a billion bytes of
        // checked nodes is far below this limit. Never silently truncate an ID.
        const no_value = std.math.maxInt(u29);

        pub fn init(parent: OccId, end: u32, role: Role, value: ?u32) Occurrence {
            return .{ .parent = parent, .end = end, .meta = .{ .role = role, .value = if (value) |i| @intCast(i) else no_value } };
        }

        pub fn valueIndex(row: Occurrence) ?u32 {
            return if (row.meta.value == no_value) null else row.meta.value;
        }
    };

    pub const Value = struct { type: ValueTypeId, place: ?PlaceId = null };
    /// An operand base describes transient or unknown backing. A place base can
    /// also be a path-dependent selection; its projections are not owner homes.
    pub const Projection = struct {
        base: union(enum) { place: PlaceId, operand: OccId },
        step: Projection.Step,
        result: ?OccId = null,

        pub const Step = union(enum) {
            field: u32,
            variant_field: struct { variant: u32, field: u32 },
            payload,
            error_arm,
            item: OccId,
            item_any,
            indirection,
            raw_item: OccId,
        };
    };

    pub const Place = union(enum) {
        /// The direct home, not a path-dependent read selection.
        binding: BindingId,
        selection: BindingId,
        synthetic: Synthetic,
        projected: Projection,
    };

    pub const BindingOwner = struct { binding: u32, mode: ValueTypeId.Mode };
    pub const OwnerHome = struct { place: PlaceId, type: ValueTypeId };
    pub const Synthetic = struct {
        value: OccId,
        role: enum { pending_owner, match_subject, argument_home, item_backing, text_builder, task_result, task_argument },
    };
    pub const TemporaryHome = struct { site: u32, place: PlaceId };

    pub const Extent = enum { caller, scope, expression, call, iterator_pass, task_group, lock, match_ };
    pub const Range = struct {
        start: u32 = 0,
        len: u32 = 0,

        pub fn slice(r: facts.Range, items: anytype) @TypeOf(items) {
            return items[r.start..][0..r.len];
        }
    };

    pub const Boundary = struct {
        // Adjacent words, with the ordinal in the low half of the lookup key.
        ordinal: u32 = 0,
        site: OccId,
        role: enum { binding, argument, foreign_argument, store, returned, yielded, join_input, projection, null_test },
        input: OccId,
        destination: union(enum) { binding: BindingId, place: OccId, mode: ValueTypeId.Mode, join: OccId },
        adjustment: enum { pass, copy, take, borrow, adapt_callback, unwrap, inject_optional, inject_success, inject_error, erase_interface } = .pass,
        /// For a selected binding, choose the installed home or the adapted
        /// operand (which need not have a statically known backing place).
        select: ?enum { home, operand } = null,
        write_back: bool = false,
        /// A primitive read through a place that another argument changes or frees, or an
        /// earlier `mut` one changes in the call: the checker let the call go because a
        /// primitive is copied at its turn, so a formal that would read it where it lies
        /// reads a copy made then.
        copied_at_turn: bool = false,
        /// Authorizes a call-scoped home when the operand has no place. An `in`
        /// result may borrow the original backing carried by a copied descriptor,
        /// never bytes in the argument home itself.
        materialize_argument: bool = false,
        borrow_group: ?BindingId = null,
        borrow_result: ?OccId = null,
        foreign: ?ForeignOperand = null,
        items: ?ItemAdaptation = null,

        /// Eager preparation is at the operand's acquisition point. Item
        /// transfer is at invocation; backing stays with the caller.
        pub const ItemAdaptation = union(enum) {
            snapshot: PlaceId,
            list: ListItems,
            array: struct { source: OccId, owner: ?PlaceId },
            forward: PlaceId,
        };

        pub const ListItems = struct {
            owner: PlaceId,
            backing: PlaceId,
            /// The whole List in the task record, not the parent's operand home.
            record: ?PlaceId = null,
        };

        pub const ForeignOperand = enum { value, null_pointer, pointer, snapshot_address, place_address, callback_context, items, string, counted, counted_address };
    };

    /// Typed acquisition instruction, independent of any release instruction.
    /// The source type is recovered from the occurrence (including overlays).
    pub const Storage = struct {
        place: PlaceId,
        begin: Point,
        extent: Extent,
        acquisition: Acquisition = .cell,

        pub const Acquisition = union(enum) {
            cell,
            owned_value: OccId,
            item_run: OccId,
            snapshot_backing: OccId,
            text_builder: OccId,
            error_payload: OccId,
            task_result: OccId,
            task_argument: PlaceId,
            list_backing: PlaceId,
        };
    };

    /// Only a checked std primitive can change an owning run through a raw
    /// storage boundary. The run keeps responsibility for its remaining suffix
    /// after a prefix take; the taken value has its own ordinary duty.
    pub const RunEffect = struct {
        point: Point,
        run: BindingId,
        effect: union(enum) {
            adopt: BindingId,
            take_prefix: struct { traversal: OccId, index: BindingId },
        },
    };

    /// Component-specific transfer of backing. Join alternatives remain separate
    /// Boundary rows; storage for a copied aggregate isn't backing evidence.
    pub const Component = struct {
        object: OccId,
        input: OccId,
        step: union(enum) { field: u32, variant_field: struct { variant: u32, field: u32 } },
    };

    pub const Capture = struct {
        source: union(enum) { binding: BindingId, operand: OccId },
        role: union(enum) { iterator, lexical: BindingId, worker: u32, callee, saved_operand: u32 },
        type: ValueTypeId,
        action: enum { snapshot, share_cell, forward, take, narrow },
        uses: C.Iterate.Uses,
        delivery: enum { direct, retained_by_task, passed_to_worker } = .direct,
    };

    pub const CaptureSite = struct { site: OccId, entries: facts.Range };

    /// Lexical pass of an iterator call. The pass exit unwinds up to the
    /// caller's retained prefix; the caller status-2 edge unwinds the prefix.
    pub const IteratorPass = struct {
        site: OccId,
        call: OccId,
        scope: OccId,
        item: ?BindingId,
        index: ?BindingId,
        item_mode: ValueTypeId.Mode,
        caller: TailId,

        pub fn itemType(pass: IteratorPass, body: facts.Body) ?ValueTypeId {
            const value_ = body.value(pass.call) orelse return null;
            return value_.type.withMode(pass.item_mode);
        }
    };

    pub const TaskRecord = struct {
        site: OccId,
        call: OccId,
        publication: ?OccId,
        result_home: ?PlaceId = null,
        group: BindingId,
        propagates_error: bool,

        /// Ordinal zero is the record-wide checkpoint. Argument instructions
        /// at a phase are visited in operand order, reversed for cleanup.
        pub fn argumentPoint(site: OccId, role: Point.Role, ordinal: u32) Point {
            return .{ .site = site, .role = role, .ordinal = ordinal + 1 };
        }

        pub const Outcome = enum { unstarted, group_success, group_failure, selected_failure, crossed };
        pub const Disposition = enum { uninitialized, publish, take_error, dispose };

        /// One disposition per record. Failure selection is a property of the
        /// group, not a test of a local initiation flag. A non-propagating
        /// result union publishes both arms as an ordinary value.
        pub fn disposition(record: TaskRecord, outcome: Outcome) Disposition {
            return switch (outcome) {
                .unstarted => .uninitialized,
                .group_success => if (record.publication != null) .publish else .dispose,
                .selected_failure => if (record.propagates_error) .take_error else .dispose,
                .group_failure, .crossed => .dispose,
            };
        }

        pub fn resultType(record: TaskRecord, body: facts.Body) ?ValueTypeId {
            return if (body.value(record.call)) |v| v.type else null;
        }
    };

    /// Call-edge borrows separate reservation (when an operand is evaluated)
    /// from simultaneous activation, and from end/write-back after invocation.
    pub const CallBorrow = struct {
        reserve: Point,
        activate: Point,
        end: union(enum) { call: Point, group: BindingId, result: OccId },
        write_back: bool,
    };
    pub const Point = struct {
        site: OccId,
        role: @This().Role,
        ordinal: u32 = 0,

        fn order(lhs: Point, rhs: Point) std.math.Order {
            if (lhs.site != rhs.site) return std.math.order(@backingInt(lhs.site), @backingInt(rhs.site));
            if (lhs.role != rhs.role) return std.math.order(@backingInt(lhs.role), @backingInt(rhs.role));
            return std.math.order(lhs.ordinal, rhs.ordinal);
        }

        pub const Role = enum {
            entry,
            begin_expression,
            acquisition,
            expression_finish,
            call_invoke,
            call_return,
            install,
            take,
            before_replace,
            expression_end,
            scope_end,
            returned,
            failed_try,
            break_,
            continue_,
            loop_exhausted,
            iterator_returned,
            loop_backedge,
            yielded,
            resumed,
            stopped,
            present,
            absent,
            bypass,
            fatal,
            group_success,
            group_failure,
            task_enqueue,
            task_unstarted,
            task_invoked,
            task_completed,
        };
    };

    pub const Target = union(enum) { binding: BindingId, part: PartId, temporary: OccId, projection: PlaceId, storage: PlaceId };

    pub const PartId = struct { root: PlaceId, ordinal: u32 };

    /// Tracking for a store into a strict subplace. Descendant flag ordinals use
    /// the root's part table and apply to the old value before the new install.
    pub const PartialReplacement = struct {
        site: OccId,
        target: PlaceId,
        root: PlaceId,
        exact: ?u32,
        descendants: facts.Range,
        rebuild_indirect: bool,
    };
    pub const Action = struct {
        target: facts.Target,
        kind: enum { drop, drop_remainder, release_storage, transfer, set_live, clear_live, advance_cursor, end_storage, end_borrow, unlock, wait, cancel, publish, take_error, close },
        guard: enum { always, live } = .always,
    };

    pub const Cleanup = struct {
        point: Point,
        actions: facts.Range = .{},
        /// A persistent stack of cleanup obligations. The edge unwinds [head, stop).
        head: TailId = .empty,
        stop: TailId = .empty,
        after: facts.Range = .{},
    };

    pub const TailId = enum(u32) { empty, _ };
    pub const Tail = struct { parent: TailId, actions: facts.Range };

    pub const TypeEdit = struct { value: u32, type: C.Type };
    pub const Override = struct {
        types: []const TypeEdit = &.{},
        holes: []const facts.Range = &.{},
    };

    pub const Template = struct {
        occurrences: []const Occurrence,
        /// Dense, indexed by the owning occurrence's value index.
        values: []const ValueRow,
        binding_count: u32,
        signature: Signature = .{ .formals = .{}, .result = .{ .source = .void } },
        tracked_parts: []const Parts = &.{},
        /// Sorted by site.
        replacements: []const PartialReplacement = &.{},
        replacement_parts: []const u32 = &.{},
        owners: []const BindingOwner = &.{},
        places: []const facts.Place = &.{},
        temporary_homes: []const TemporaryHome = &.{},
        boundaries: []const Boundary = &.{},
        /// Sorted by place, preserving acquisition order for a repeated place.
        storage: []const Storage = &.{},
        run_effects: []const RunEffect = &.{},
        components: []const Component = &.{},
        capture_sites: []const CaptureSite = &.{},
        task_records: []const TaskRecord = &.{},
        iterator_passes: []const IteratorPass = &.{},
        captures: []const Capture = &.{},
        /// Sorted by (site, role, ordinal).
        points: []const Cleanup = &.{},
        /// In a stored template, consecutive offsets bound each site's point range.
        point_starts: []const u32 = &.{},
        tails: []const Tail = &.{},
        actions: []const Action = &.{},
    };

    /// One allocation per template. The body header and all nonempty columns
    /// travel together; specialized bodies borrow the template and add edits.
    const Packet = struct {
        entry: facts.Body,
        template: Template,

        const alignment: std.mem.Alignment = blk: {
            var max_align: usize = @alignOf(Packet);
            for (@typeInfo(Template).@"struct".field_names) |name| {
                const T = @FieldType(Template, name);
                if (@typeInfo(T) == .pointer) max_align = @max(max_align, @alignOf(@typeInfo(T).pointer.child));
            }
            break :blk .fromByteUnits(max_align);
        };

        fn pack(template: Template, bytes: ?[]align(alignment.toByteUnits()) u8) usize {
            const out = if (bytes) |space| &@as(*Packet, @ptrCast(space.ptr)).template else null;
            var size: usize = @sizeOf(Packet);
            inline for (@typeInfo(Template).@"struct".field_names) |name| {
                const T = @FieldType(Template, name);
                if (comptime @typeInfo(T) == .pointer) {
                    const from = @field(template, name);
                    // Fill the derived column after sorting the points in the packet.
                    const derived = comptime std.mem.eql(u8, name, "point_starts");
                    const count = if (derived) (if (template.points.len != 0) template.occurrences.len + 1 else 0) else from.len;
                    if (count != 0) {
                        const Element = @typeInfo(T).pointer.child;
                        size = std.mem.alignForward(usize, size, @alignOf(Element));
                        const len = count * @sizeOf(Element);
                        if (bytes) |space| {
                            const target = std.mem.bytesAsSlice(Element, @as([]align(@alignOf(Element)) u8, @alignCast(space[size..][0..len])));
                            if (!derived) @memcpy(target, from);
                            @field(out.?, name) = target;
                        }
                        size += len;
                    } else if (out) |dst| {
                        // An empty column can still point into a reusable list.
                        @field(dst, name) = &.{};
                    }
                } else if (out) |dst| @field(dst, name) = @field(template, name);
            }
            return size;
        }
    };

    /// A caller still needs formal modes and places when the body comes from
    /// a cache or the standard library archive.
    pub fn boundary(a: std.mem.Allocator, root: BodyKey.Root, values: []ValueRow, sig: Signature) !*const facts.Body {
        const n = sig.formals.len;
        const rows = try a.alloc(Occurrence, n + 1);
        rows[0] = .init(.root, n + 1, .root, null);
        for (values, 0..) |*value, i| {
            rows[i + 1] = .init(.root, @intCast(i + 2), .binding, @intCast(i));
            value.setPlace(@fromBackingInt(@intCast(i)));
        }
        return store(a, .{ .occurrences = rows, .values = values, .binding_count = n, .signature = sig }, .{ .root = root });
    }

    pub fn store(a: std.mem.Allocator, template: Template, key: BodyKey) !*const facts.Body {
        const size = Packet.pack(template, null);
        const bytes = try a.alignedAlloc(u8, Packet.alignment, size);
        const packet: *Packet = @ptrCast(bytes.ptr);
        _ = Packet.pack(template, bytes);
        std.mem.sort(Cleanup, @constCast(packet.template.points), {}, struct {
            fn less(_: void, lhs: Cleanup, rhs: Cleanup) bool {
                return lhs.point.order(rhs.point) == .lt;
            }
        }.less);
        const starts = @constCast(packet.template.point_starts);
        if (starts.len != 0) {
            var filled: usize = 0;
            for (packet.template.points, 0..) |*row, i| {
                const through = @as(usize, @backingInt(row.point.site)) + 1;
                if (through == filled) continue;
                if (through >= starts.len) @panic("internal compiler error: cleanup site outside its body");
                @memset(starts[filled..through], @intCast(i));
                filled = through;
            }
            @memset(starts[filled..], @intCast(packet.template.points.len));
        }
        std.mem.sort(PartialReplacement, @constCast(packet.template.replacements), {}, struct {
            fn less(_: void, lhs: PartialReplacement, rhs: PartialReplacement) bool {
                return @backingInt(lhs.site) < @backingInt(rhs.site);
            }
        }.less);
        std.mem.sort(Storage, @constCast(packet.template.storage), {}, struct {
            fn less(_: void, lhs: Storage, rhs: Storage) bool {
                return @backingInt(lhs.place) < @backingInt(rhs.place);
            }
        }.less);
        packet.entry = .{ .template = &packet.template, .key = key };
        return &packet.entry;
    }

    pub fn packetBytes(template: Template) usize {
        return Packet.pack(template, null);
    }

    pub const Parts = struct { root: PlaceId, paths: []const []const C.Part };

    /// A template's type, mode and backing place travel together. Keep the
    /// presence flag beside the mode so the place keeps its full ID width.
    pub const ValueRow = struct {
        source: C.Type,
        mode: ValueTypeId.Mode = .value,
        place_id: PlaceId = @fromBackingInt(0),
        backing: enum(u8) { none, place, raw_source } = .none,

        pub fn place(row: ValueRow) ?PlaceId {
            return if (row.backing == .place) row.place_id else null;
        }

        pub fn rawSource(row: ValueRow) ?PlaceId {
            return if (row.backing == .raw_source) row.place_id else null;
        }

        pub fn setPlace(row: *ValueRow, backing: PlaceId) void {
            std.debug.assert(row.backing == .none);
            row.place_id = backing;
            row.backing = .place;
        }

        /// A raw read has source storage for immediate projections, but that
        /// storage is not a place the resulting value can borrow from.
        pub fn setRawSource(row: *ValueRow, source: PlaceId) void {
            std.debug.assert(row.backing == .none);
            row.place_id = source;
            row.backing = .raw_source;
        }
    };

    pub const Body = struct {
        template: *const Template,
        overlay: Override = .{},
        key: BodyKey = .{ .root = .{ .ordinal = 0 } },

        pub fn occurrence(b: facts.Body, id: OccId) ?Occurrence {
            const i = @backingInt(id);
            if (i >= b.template.occurrences.len) return null;
            for (b.overlay.holes) |hole| {
                if (i < hole.start) break;
                if (i - hole.start < hole.len) return null;
            }
            return b.template.occurrences[i];
        }

        pub fn value(b: facts.Body, id: OccId) ?Value {
            const meta = (b.occurrence(id) orelse return null).meta;
            const i = meta.value;
            // Test the packed sentinel directly instead of materializing a ?u32.
            if (i == Occurrence.no_value) return null;
            const row = &b.template.values[i];
            const source = if (find(TypeEdit, "value", b.overlay.types, i)) |edit| edit.type else row.source;
            var mode = row.mode;
            const place_id = row.place();
            if (mode == .read_place and source.isOptional() and b.readsOrigin(place_id)) mode = ValueTypeId.readOriginMode(source);
            return .{ .type = .{ .source = source, .mode = mode }, .place = place_id };
        }

        pub fn rawSource(b: facts.Body, id: OccId) ?PlaceId {
            const i = (b.occurrence(id) orelse return null).valueIndex() orelse return null;
            return b.template.values[i].rawSource();
        }

        // A read-only origin formal carries presence around the payload's
        // place. The actual need not have a stored optional cell at all.
        // Normalize after specialization, including narrowed reads of it.
        noinline fn readsOrigin(b: facts.Body, place_id: ?PlaceId) bool {
            const origin = b.formal(b.template.signature.in_formal orelse return false);
            var rest = place_id;
            while (rest) |p| switch (b.place(p)) {
                .binding, .selection => |local| return local == origin,
                .projected => |projection| {
                    if (projection.step != .payload or projection.base != .place) return false;
                    rest = projection.base.place;
                },
                .synthetic => return false,
            };
            return false;
        }

        pub fn binding(b: facts.Body, id: BindingId) Value {
            return b.value(@fromBackingInt(@backingInt(id) + 1)).?;
        }

        pub fn ownerHome(b: facts.Body, id: BindingId) ?OwnerHome {
            const key = @backingInt(id);
            const owner = find(BindingOwner, "binding", b.template.owners, key) orelse return null;
            return .{ .place = @fromBackingInt(key), .type = b.binding(id).type.withMode(owner.mode) };
        }

        /// The semantic home of a pending operand or held match subject, not an
        /// incidental home chosen by layout or register allocation.
        pub fn temporaryHome(b: facts.Body, site: OccId) ?PlaceId {
            _ = b.occurrence(site) orelse return null;
            return (find(TemporaryHome, "site", b.template.temporary_homes, @backingInt(site)) orelse return null).place;
        }

        pub fn place(b: facts.Body, id: PlaceId) facts.Place {
            const index = @backingInt(id);
            const n = b.template.binding_count;
            return if (index < n) .{ .binding = @fromBackingInt(index) } else b.template.places[index - n];
        }

        pub fn placeType(b: facts.Body, id: PlaceId, types: C.Decls) ?C.Type {
            const p = switch (b.place(id)) {
                .binding, .selection => |local| return b.binding(local).type.source,
                .synthetic => |home| return (b.value(home.value) orelse return null).type.source,
                .projected => |p| p,
            };
            if (p.result) |site| return (b.value(site) orelse return null).type.source;
            const parent = switch (p.base) {
                .place => |base| b.placeType(base, types) orelse return null,
                .operand => |base| (b.value(base) orelse return null).type.source,
            };
            return switch (p.step) {
                .payload => if (parent.isOptional()) parent.item() else if (parent.isUnion()) parent.unionValue() else null,
                .error_arm => if (parent.isUnion()) parent.unionError() else null,
                else => blk: {
                    const d = declAt(types, parent.namedIndex() orelse return null).*;
                    break :blk switch (p.step) {
                        .field => |field| d.fields[field].type,
                        .variant_field => |f| d.variants.?[f.variant].fields[f.field].type,
                        .indirection, .raw_item => d.pointee,
                        .item, .item_any => if (d.array != null) d.fields[0].type else if (d.slice) |t| t else if (d.list) |l| declAt(types, d.fields[l.items].type.namedIndex() orelse return null).pointee else null,
                        else => unreachable,
                    };
                },
            };
        }

        pub fn signature(b: facts.Body, result: C.Type) Signature {
            var out = b.template.signature;
            out.result.source = result;
            return out;
        }

        pub fn formal(b: facts.Body, ordinal: u32) BindingId {
            const formals = b.template.signature.formals;
            std.debug.assert(ordinal < formals.len);
            return @fromBackingInt(formals.start + ordinal);
        }

        pub fn partPaths(b: facts.Body, root: PlaceId) []const []const C.Part {
            var lo: usize = 0;
            var hi = b.template.tracked_parts.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const row = b.template.tracked_parts[mid];
                if (row.root == root) return row.paths;
                if (@backingInt(row.root) < @backingInt(root)) lo = mid + 1 else hi = mid;
            }
            return &.{};
        }

        pub fn partPath(b: facts.Body, target: PartId) []const C.Part {
            return b.partPaths(target.root)[target.ordinal];
        }

        pub fn targetPlace(b: facts.Body, target: facts.Target) ?PlaceId {
            return switch (target) {
                .binding => |id| @fromBackingInt(@backingInt(id)),
                .part => |id| id.root,
                .temporary => |id| b.temporaryHome(id),
                .projection, .storage => |id| id,
            };
        }

        pub fn replacementAt(b: facts.Body, site: OccId) ?PartialReplacement {
            _ = b.occurrence(site) orelse return null;
            const rows = b.template.replacements;
            const first = lowerId(PartialReplacement, "site", rows, @backingInt(site));
            return if (first < rows.len and rows[first].site == site) rows[first] else null;
        }

        pub fn storageAt(b: facts.Body, place_id: PlaceId) ?Storage {
            const rows = b.template.storage;
            const first = lowerId(Storage, "place", rows, @backingInt(place_id));
            for (rows[first..]) |row| {
                if (row.place != place_id) break;
                if (b.occurrence(row.begin.site) != null) return row;
            }
            return null;
        }

        fn boundaryKey(site: OccId, ordinal: u32) u64 {
            return @as(u64, @backingInt(site)) << 32 | ordinal;
        }

        pub inline fn boundaryAt(b: facts.Body, site: OccId, ordinal: u32) ?Boundary {
            // The search returns a nullable pointer; materialize the row at its use.
            const row = b.findBoundary(site, ordinal) orelse return null;
            return row.*;
        }

        noinline fn findBoundary(b: facts.Body, site: OccId, ordinal: u32) ?*const Boundary {
            _ = b.occurrence(site) orelse return null;
            const key = boundaryKey(site, ordinal);
            const rows = b.template.boundaries;
            var lo: usize = 0;
            var hi = rows.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                const row = &rows[mid];
                const candidate = boundaryKey(row.site, row.ordinal);
                if (candidate == key) return if (b.occurrence(row.input) != null) row else null;
                if (candidate < key) lo = mid + 1 else hi = mid;
            }
            return null;
        }

        /// The consecutive boundaries starting at ordinal zero, stopping at the
        /// first missing ordinal or omitted input, like repeated `boundaryAt` calls.
        pub fn boundaryPrefix(b: *const facts.Body, site: OccId) BoundaryPrefix {
            const rows = b.template.boundaries;
            return .{
                .body = b,
                .site = site,
                .rest = if (b.occurrence(site) != null) rows[lowerId(Boundary, "site", rows, @backingInt(site))..] else &.{},
            };
        }

        pub const BoundaryPrefix = struct {
            body: *const facts.Body,
            site: OccId,
            rest: []const Boundary,
            ordinal: u32 = 0,

            pub fn next(it: *BoundaryPrefix) ?Boundary {
                if (it.rest.len == 0) return null;
                const row = it.rest[0];
                if (row.site != it.site or row.ordinal != it.ordinal or it.body.occurrence(row.input) == null) return null;
                it.rest = it.rest[1..];
                it.ordinal += 1;
                return row;
            }
        };

        pub fn destinationType(b: facts.Body, row: Boundary) ValueTypeId {
            return switch (row.destination) {
                .binding => |binding_id| if (row.select == .home) b.ownerHome(binding_id).?.type else b.binding(binding_id).type,
                .place, .join => |site| b.value(site).?.type,
                .mode => |mode| .{ .source = if (b.value(row.input)) |v| v.type.source else .void, .mode = mode },
            };
        }

        pub fn callBorrow(b: facts.Body, site: OccId, ordinal: u32) ?CallBorrow {
            const row = b.boundaryAt(site, ordinal) orelse return null;
            if (row.role != .argument or row.adjustment != .borrow) return null;
            return .{
                .reserve = .{ .site = row.input, .role = .acquisition },
                .activate = .{ .site = site, .role = .call_invoke, .ordinal = ordinal },
                .end = if (row.borrow_group) |group|
                    .{ .group = group }
                else if (row.borrow_result) |result|
                    .{ .result = result }
                else
                    .{ .call = .{ .site = site, .role = .call_return, .ordinal = ordinal } },
                .write_back = row.write_back,
            };
        }

        pub fn iteratorPassAt(b: facts.Body, site: OccId) ?IteratorPass {
            _ = b.occurrence(site) orelse return null;
            for (b.template.iterator_passes) |pass| if (pass.site == site) return pass;
            return null;
        }

        /// Preserve the action IDs from the source exit while restricting it
        /// to the continuation's lexical part of the unwind.
        pub fn passExit(b: facts.Body, pass: IteratorPass, p: Point) ?Actions {
            switch (p.role) {
                .returned, .failed_try, .iterator_returned, .stopped => {},
                else => return null,
            }
            var row = b.cleanupAt(p) orelse return null;
            const scope = b.occurrence(pass.scope) orelse return null;
            const site = @backingInt(p.site);
            if (site < @backingInt(pass.scope) or site >= scope.end) return null;
            // A nested continuation unwinds its own pass before reporting
            // status to this one. Only the nested call's status edge belongs here.
            for (b.template.iterator_passes) |nested| {
                const start = @backingInt(nested.scope);
                if (start <= @backingInt(pass.scope) or start > site) continue;
                if (b.occurrence(nested.scope)) |child| if (site < child.end) return null;
            }
            row.stop = pass.caller;
            return b.actionsOf(row);
        }

        pub fn taskRecordAt(b: facts.Body, site: OccId) ?TaskRecord {
            _ = b.occurrence(site) orelse return null;
            for (b.template.task_records) |record| if (record.site == site) return record;
            return null;
        }

        /// A task argument or final publication place stays reserved until the
        /// matching group closes, whether or not the worker ever starts.
        pub fn taskBorrowEnd(b: facts.Body, task: OccId, input: OccId) ?BindingId {
            const record = b.taskRecordAt(task) orelse return null;
            if (record.publication == input) return record.group;
            var entries = b.capturesAt(task) orelse return null;
            while (entries.next()) |entry| {
                if (entry.source == .operand and entry.source.operand == input and entry.uses.borrow)
                    return record.group;
            }
            return null;
        }

        pub fn capturesAt(b: facts.Body, id: OccId) ?CaptureEntries {
            _ = b.occurrence(id) orelse return null;
            for (b.template.capture_sites) |s| if (s.site == id) return .{ .body = b, .rest = s.entries.slice(b.template.captures) };
            return null;
        }

        pub const CaptureEntries = struct {
            body: facts.Body,
            rest: []const Capture,

            pub fn next(it: *CaptureEntries) ?Capture {
                if (it.rest.len == 0) return null;
                var entry = it.rest[0];
                it.rest = it.rest[1..];
                entry.type.source = switch (entry.source) {
                    .binding => |id| it.body.binding(id).type.source,
                    .operand => |id| it.body.value(id).?.type.source,
                };
                return entry;
            }
        };

        pub const ActionId = struct { point: Point, position: u32 };
        pub const Actions = struct {
            body: facts.Body,
            list: []const Action,
            point: Point,
            tail: TailId,
            stop: TailId,
            position: u32 = 0,
            after: []const Action,

            pub fn next(it: *Actions, types: C.Decls) ?struct { ActionId, Action } {
                while (true) {
                    while (it.list.len == 0) {
                        if (it.tail == it.stop) {
                            if (it.after.len == 0) return null;
                            it.list = it.after;
                            it.after = &.{};
                            break;
                        }
                        const block = it.body.template.tails[@backingInt(it.tail) - 1];
                        it.tail = block.parent;
                        it.list = block.actions.slice(it.body.template.actions);
                    }
                    const a = it.list[0];
                    it.list = it.list[1..];
                    const id: ActionId = .{ .point = it.point, .position = it.position };
                    it.position += 1;
                    switch (a.kind) {
                        .drop, .set_live, .clear_live => {
                            const t: ValueTypeId = switch (a.target) {
                                .binding => |local| (it.body.ownerHome(local) orelse continue).type,
                                .temporary => |site| (it.body.value(site) orelse continue).type,
                                .part => return .{ id, a },
                                .projection, .storage => |place_id| .{ .source = it.body.placeType(place_id, types) orelse return .{ id, a } },
                            };
                            if (!t.needsDrop(types)) continue;
                        },
                        else => {},
                    }
                    return .{ id, a };
                }
            }
        };

        pub fn actionsAt(b: facts.Body, p: Point) ?Actions {
            return b.actionsOf(b.cleanupAt(p) orelse return null);
        }

        pub fn actionsOf(b: facts.Body, c: Cleanup) Actions {
            return .{ .body = b, .list = c.actions.slice(b.template.actions), .point = c.point, .tail = c.head, .stop = c.stop, .after = c.after.slice(b.template.actions) };
        }

        /// Index in the packed template, not a semantic ID. Implicit empty
        /// points have no row; consumers filter specialization holes as needed.
        pub fn cleanupIndex(b: facts.Body, p: Point) ?usize {
            const rows = b.template.points;
            const starts = b.template.point_starts;
            var from: usize = 0;
            var to = rows.len;
            if (starts.len != 0) {
                const site = @as(usize, @backingInt(p.site));
                if (site + 1 >= starts.len) return null;
                from = starts[site];
                to = starts[site + 1];
            }
            const i = from + std.sort.lowerBound(Cleanup, rows[from..to], p, struct {
                fn compare(key: Point, entry: Cleanup) std.math.Order {
                    return key.order(entry.point);
                }
            }.compare);
            return if (i < to and p.order(rows[i].point) == .eq) i else null;
        }

        pub fn cleanupAt(b: facts.Body, p: Point) ?Cleanup {
            const row = b.occurrence(p.site) orelse return null;
            if (b.cleanupIndex(p)) |i| return b.template.points[i];
            if (p.ordinal == 0 and switch (p.role) {
                .expression_end => row.meta.role == .statement,
                .scope_end => row.meta.role == .root or row.meta.role == .block,
                else => false,
            }) return .{ .point = p };
            return null;
        }
    };

    fn lowerId(comptime T: type, comptime field: []const u8, rows: []const T, key: u32) usize {
        return std.sort.lowerBound(T, rows, key, struct {
            fn compare(wanted: u32, row: T) std.math.Order {
                return std.math.order(wanted, @backingInt(@field(row, field)));
            }
        }.compare);
    }

    fn find(comptime T: type, comptime field: []const u8, rows: []const T, key: u32) ?*const T {
        var lo: usize = 0;
        var hi = rows.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const row = &rows[mid];
            const k = @field(row.*, field);
            if (k == key) return row;
            if (k < key) lo = mid + 1 else hi = mid;
        }
        return null;
    }

    /// The copier walks template edges even when a node is shared. Only changed
    /// rows and holes are retained. A fresh cursor belongs to each lexical frame.
    pub const Replay = struct {
        base: *const facts.Body,
        next: u32,
        edits: std.ArrayList(TypeEdit) = .empty,
        holes: std.ArrayList(facts.Range) = .empty,

        pub fn init(base: *const facts.Body) facts.Replay {
            return .{ .base = base, .next = base.template.binding_count + 1 };
        }

        pub fn take(replay: *facts.Replay, role: Role) OccId {
            const at = replay.next;
            const row = replay.base.template.occurrences[at];
            std.debug.assert(row.meta.role == role);
            replay.next += 1;
            return @fromBackingInt(at);
        }

        pub fn edit(replay: *facts.Replay, arena: std.mem.Allocator, id: OccId, t: C.Type) !void {
            const i = replay.base.template.occurrences[@backingInt(id)].valueIndex().?;
            if (replay.base.template.values[i].source == t) return;
            try replay.edits.append(arena, .{ .value = i, .type = t });
        }

        pub fn omit(replay: *facts.Replay, arena: std.mem.Allocator, role: Role) !void {
            const id = replay.take(role);
            const start = @backingInt(id);
            const end = replay.base.template.occurrences[start].end;
            try replay.holes.append(arena, .{ .start = start, .len = end - start });
            replay.next = end;
        }

        /// A resolved default can collapse an arithmetic subtree to its root,
        /// including inside an aggregate. Keep the template's owning use and skip
        /// each removed child subtree before taking the next sibling's key.
        pub fn finishFold(replay: *facts.Replay, arena: std.mem.Allocator, id: OccId) !void {
            const end = replay.base.template.occurrences[@backingInt(id)].end;
            while (replay.next < end) try replay.omit(arena, .expression);
            std.debug.assert(replay.next == end);
        }

        pub fn seal(replay: facts.Replay, arena: std.mem.Allocator, instance: u32) !*const facts.Body {
            std.debug.assert(replay.next == replay.base.template.occurrences.len);
            if (replay.edits.items.len == 0 and replay.holes.items.len == 0 and instance == replay.base.key.instance) return replay.base;
            // Expression results arrive from the copier after their children.
            // Canonicalize the sparse column before lookup.
            std.mem.sort(TypeEdit, replay.edits.items, {}, struct {
                fn less(_: void, a: TypeEdit, b: TypeEdit) bool {
                    return a.value < b.value;
                }
            }.less);
            const copy = try arena.create(facts.Body);
            copy.* = replay.base.*;
            copy.key.instance = instance;
            copy.overlay = .{ .types = replay.edits.items, .holes = replay.holes.items };
            return copy;
        }
    };

    test "empty facts columns do not retain reusable row addresses" {
        var rows: [1]Action = undefined;
        const empty = rows[0..0];
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const body = try store(arena.allocator(), .{
            .occurrences = &.{Occurrence.init(.root, 1, .root, null)},
            .values = &.{},
            .binding_count = 0,
            .actions = empty,
        }, .{ .root = .{ .ordinal = 0 } });
        try std.testing.expectEqual(@as(usize, 0), body.template.actions.len);
        try std.testing.expect(body.template.actions.ptr != empty.ptr);
    }

    test "cleanup expansion keeps edge order and stable action ids on a no-drop instance" {
        const site: OccId = @fromBackingInt(2);
        const binding_id: BindingId = @fromBackingInt(0);
        const owner: Target = .{ .binding = binding_id };
        const group: Target = .{ .temporary = site };
        const success: Point = .{ .site = site, .role = .group_success };
        const failure: Point = .{ .site = site, .role = .group_failure };
        const template: Template = .{
            .occurrences = &.{
                Occurrence.init(.root, 3, .root, null),
                Occurrence.init(.root, 2, .binding, 0),
                Occurrence.init(.root, 3, .statement, null),
            },
            .values = &.{.{ .source = .string, .backing = .place }},
            .binding_count = 1,
            .owners = &.{.{ .binding = 0, .mode = .value }},
            .actions = &.{
                .{ .target = group, .kind = .wait },
                .{ .target = group, .kind = .publish },
                .{ .target = group, .kind = .wait },
                .{ .target = group, .kind = .take_error },
                .{ .target = owner, .kind = .drop, .guard = .live },
                .{ .target = group, .kind = .close },
                .{ .target = group, .kind = .end_borrow },
            },
            .tails = &.{.{ .parent = .empty, .actions = .{ .start = 4, .len = 1 } }},
            .points = &.{
                .{ .point = success, .actions = .{ .start = 0, .len = 2 }, .head = @fromBackingInt(1), .after = .{ .start = 5, .len = 2 } },
                .{ .point = failure, .actions = .{ .start = 2, .len = 2 }, .head = @fromBackingInt(1), .after = .{ .start = 5, .len = 2 } },
            },
        };
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const owning = try store(arena.allocator(), template, .{ .root = .{ .ordinal = 0 } });
        var ordered = owning.actionsAt(success).?;
        for ([_]@FieldType(Action, "kind"){ .wait, .publish, .drop, .close, .end_borrow }) |kind|
            try std.testing.expectEqual(kind, ordered.next(.{}).?[1].kind);
        try std.testing.expect(ordered.next(.{}) == null);
        var plain = owning.*;
        plain.overlay.types = &.{.{ .value = 0, .type = .u64 }};
        var pruned = plain.actionsAt(failure).?;
        _ = pruned.next(.{}).?;
        try std.testing.expectEqual(.take_error, pruned.next(.{}).?[1].kind);
        const id, const close = pruned.next(.{}).?;
        try std.testing.expectEqual(.close, close.kind);
        try std.testing.expectEqual(@as(u32, 3), id.position);

        const implicit: Point = .{ .site = site, .role = .expression_end };
        try std.testing.expect(plain.cleanupAt(implicit) != null);
        try std.testing.expect(plain.cleanupAt(.{ .site = site, .role = .group_failure, .ordinal = 1 }) == null);
        plain.overlay.holes = &.{.{ .start = @backingInt(site), .len = 1 }};
        try std.testing.expect(plain.cleanupAt(implicit) == null);
        try std.testing.expect(plain.cleanupAt(failure) == null);
    }

    test "nested iterator exits belong to the innermost pass" {
        const outer_scope: OccId = @fromBackingInt(2);
        const inner_site: OccId = @fromBackingInt(3);
        const inner_scope: OccId = @fromBackingInt(4);
        const ret_site: OccId = @fromBackingInt(5);
        const outer: IteratorPass = .{ .site = @fromBackingInt(1), .scope = outer_scope, .call = .root, .item = null, .index = null, .item_mode = .value, .caller = .empty };
        const inner: IteratorPass = .{ .site = inner_site, .scope = inner_scope, .call = .root, .item = null, .index = null, .item_mode = .value, .caller = @fromBackingInt(1) };
        const returned: Point = .{ .site = ret_site, .role = .returned };
        const status: Point = .{ .site = inner_site, .role = .iterator_returned };
        const template: Template = .{
            .occurrences = &.{
                Occurrence.init(.root, 6, .root, null),
                Occurrence.init(.root, 6, .statement, null),
                Occurrence.init(@fromBackingInt(1), 6, .block, null),
                Occurrence.init(outer_scope, 6, .statement, null),
                Occurrence.init(inner_site, 6, .block, null),
                Occurrence.init(inner_scope, 6, .statement, null),
            },
            .values = &.{},
            .binding_count = 0,
            .iterator_passes = &.{ outer, inner },
            .points = &.{ .{ .point = status, .head = @fromBackingInt(1) }, .{ .point = returned, .head = @fromBackingInt(2) } },
        };
        const b: facts.Body = .{ .template = &template };
        try std.testing.expect(b.passExit(outer, returned) == null);
        try std.testing.expectEqual(inner.caller, b.passExit(inner, returned).?.stop);
        try std.testing.expectEqual(outer.caller, b.passExit(outer, status).?.stop);
    }
};

/// Checked body traversal, either read-only or copy on first change.
pub const walk = struct {
    const F = facts;
    const fresh_stack = @import("host/fresh_stack.zig");
    const Error = error{OutOfMemory};

    /// Hooks handle body format types, calls before their operands, and function values.
    /// Specialization also supplies hooks for types, defaults and rewrites. `enterStmt` and
    /// `enterExpr` hear each statement and expression before its parts, in walk order. Neither
    /// the hooks nor the walk see syntax inside a checked interpolation's `Spec`.
    pub fn Walk(comptime Hooks: type, comptime emit: bool) type {
        return struct {
            hooks: Hooks,
            replay: if (emit) ?*F.Replay else void = if (emit) null else {},
            folding_default: if (emit) bool else void = if (emit) false else {},

            const Self = @This();
            const HookDecl = if (@typeInfo(Hooks) == .pointer) @typeInfo(Hooks).pointer.child else Hooks;

            pub fn Output(comptime T: type) type {
                return if (emit) T else void;
            }

            pub fn body(outer: Self, b: C.Body, comptime root: bool) Error!if (emit) C.Body else if (root) []const Type else void {
                var w = outer;
                var replay: F.Replay = undefined;
                if (emit) {
                    w.replay = if (b.facts) |body_facts| blk: {
                        replay = .init(body_facts);
                        break :blk &replay;
                    } else null;
                }
                const locals = try w.of(b.locals);
                if (emit) if (w.replay) |r| {
                    if (locals.ptr != b.locals.ptr) for (b.locals, locals, 1..) |source, local, i| {
                        try w.replayType(r, @fromBackingInt(@intCast(i)), source.type, local.type);
                    };
                };
                const formats = if (@hasDecl(HookDecl, "bodyFormats")) try w.hooks.bodyFormats(w, b.formats, root) else {};
                // In each anonymous function, visit its body before its return type
                // and captures, and all anonymous functions before the statements.
                const anons = try w.of(b.anons);
                const stmts = try w.slice(b.stmts, emit);
                if (@hasDecl(HookDecl, "finishBody") and @TypeOf(HookDecl.finishBody) != @TypeOf(null)) try w.hooks.finishBody();
                if (emit) return .{ .locals = locals, .formats = formats, .anons = anons, .stmts = stmts, .end = b.end, .facts = if (w.replay) |r| try r.seal(w.hooks.arena, w.hooks.instance) else null, .calls_c = b.calls_c, .foreign_call = b.foreign_call };
                if (root) return formats;
            }

            pub fn of(w: Self, v: anytype) Error!Output(@TypeOf(v)) {
                const T = @TypeOf(v);
                if (comptime !holds(T)) return if (emit) v else {};
                if (T == C.Body) return w.body(v, false);
                if (T == C.Block and @hasDecl(HookDecl, "branchBlock")) return w.hooks.branchBlock(w, v);
                if (T == C.Assign and @hasDecl(HookDecl, "assignment")) return w.hooks.assignment(w, v);
                if (T == C.CopyRun and @hasDecl(HookDecl, "copyRun")) return w.hooks.copyRun(w, v);
                if (T == []C.Stmt and @hasDecl(HookDecl, "block")) return w.hooks.block(w, v);
                if (T == *C.Expr and @hasDecl(HookDecl, "expression")) return w.hooks.expression(w, v);
                if (T == C.Call) {
                    if (emit) if (w.replay) |r| {
                        const site = r.take(.call);
                        if (v.facts_result) |t| try w.replayType(r, site, t, try w.ty(t));
                    };
                    return w.hooks.call(w, v);
                }
                if (T == C.Assign and (emit or @hasDecl(HookDecl, "assignmentTarget"))) return w.assignment(v, if (emit) w.replay else null);
                if (emit and T == C.CopyRun) return w.copyRun(v, w.replay);
                if (emit) if (w.replay) |r| {
                    if (T == []C.Stmt) _ = r.take(.block);
                    if (T == C.Stmt) _ = r.take(.statement);
                    if (T == *C.Expr) return w.replayExpr(v, r);
                };
                if ((T == *C.Stmt or T == *const C.Stmt) and @hasDecl(HookDecl, "statementPointer")) return w.hooks.statementPointer(w, v);
                if (T == C.Stmt and @hasDecl(HookDecl, "enterStmt")) try w.hooks.enterStmt(v);
                if (T == C.Stmt and @hasDecl(HookDecl, "stmt")) return w.hooks.stmt(w, v);
                if (T == Type or T == C.Expr) {
                    const out = if (T == Type) try w.ty(v) else try w.expr(v);
                    return if (emit) out else {};
                }
                switch (@typeInfo(T)) {
                    .optional => {
                        if (v) |x| return try w.of(x);
                        return if (emit) null else {};
                    },
                    .pointer => |p| switch (p.size) {
                        .slice => return w.slice(v, emit),
                        .one => {
                            const source = if (p.child == C.Expr) w.sourceExpr(v) else v;
                            const item = try w.of(source.*);
                            return if (emit) w.copyNode(source, item) else {};
                        },
                        else => comptime unreachable,
                    },
                    .array => {
                        var out: Output(T) = undefined;
                        for (v, 0..) |x, i| {
                            const item = try w.of(x);
                            if (emit) out[i] = item;
                        }
                        return out;
                    },
                    .@"struct", .@"union" => return w.parts(v),
                    else => comptime unreachable,
                }
            }

            /// Copying in a read-only walk is only for the root's returned format types.
            pub fn slice(w: Self, items: anytype, comptime copy: bool) Error!if (copy) @TypeOf(items) else void {
                const T = @typeInfo(@TypeOf(items)).pointer.child;
                var out: ?[]T = null;
                var n: usize = 0;
                for (items) |*ptr| {
                    const x = ptr.*;
                    if (T == C.Stmt and @hasDecl(HookDecl, "omitStmt")) {
                        if (try w.hooks.omitStmt(x)) {
                            if (emit) if (w.replay) |r| try r.omit(w.hooks.arena, .statement);
                            if (copy and out == null) out = try w.hooks.arena.dupe(T, items);
                            continue;
                        }
                    }
                    const item = if (copy and !emit) blk: {
                        comptime std.debug.assert(T == Type);
                        break :blk try w.ty(x);
                    } else if (T == C.Stmt and @hasDecl(HookDecl, "statementPointer")) try w.hooks.statementPointer(w, ptr) else try w.of(x);
                    if (copy) {
                        if (out == null and !std.meta.eql(items[n], item)) out = try w.hooks.arena.dupe(T, items);
                        if (out) |xs| xs[n] = item;
                        n += 1;
                    }
                }
                return if (copy) if (out) |xs| xs[0..n] else items else {};
            }

            pub fn parts(w: Self, v: anytype) Error!Output(@TypeOf(v)) {
                const T = @TypeOf(v);
                switch (@typeInfo(T)) {
                    .@"struct" => |info| {
                        var out: Output(T) = undefined;
                        inline for (info.field_names) |name| {
                            const field = try w.of(@field(v, name));
                            if (emit) @field(out, name) = field;
                        }
                        return out;
                    },
                    .@"union" => switch (v) {
                        inline else => |x, tag| {
                            const part = try w.of(x);
                            return if (emit) @unionInit(T, @tagName(tag), part) else {};
                        },
                    },
                    else => comptime unreachable,
                }
            }

            /// Visit arguments before the indirect callee, outside the argument hook's scope.
            pub fn callOperands(w: Self, c: C.Call, func: u32) Error!Output(C.Call) {
                const args = if (@hasDecl(HookDecl, "callArgs")) try w.hooks.callArgs(w, c) else try w.of(c.args);
                const through = try w.of(c.through);
                return if (emit) .{ .func = func, .args = args, .through = through, .loc = c.loc, .reversed = c.reversed, .facts_result = if (c.facts_result) |t| try w.ty(t) else null } else {};
            }

            fn ty(w: Self, t: Type) Error!Type {
                return if (@hasDecl(HookDecl, "ty")) w.hooks.ty(t) else t;
            }

            fn assignment(w: Self, value: C.Assign, r: ?*F.Replay) Error!Output(C.Assign) {
                const target = if (@hasDecl(HookDecl, "assignmentTarget"))
                    if (value.func) |func| try w.hooks.assignmentTarget(.{ .func = func, .args = &.{}, .type_args = value.type_args, .loc = &value.loc }) else null
                else
                    value.func;
                // Validation records calls for the copier. A plain store visits
                // its RHS before any calls in the destination, not in field order.
                const first = value.rhsFirst();
                const rhs = if (first) try w.of(value.value) else undefined;
                const site = if (r) |replay| replay.take(.destination) else .root;
                const bind = try w.of(value.bind);
                const path = try w.of(value.path);
                const resolved = try w.ty(value.type);
                if (emit) if (r) |replay| try w.replayType(replay, site, value.type, resolved);
                const result = if (first) rhs else try w.of(value.value);
                if (!emit) return w.of(value.type_args);
                var out = value;
                out.func = target;
                out.type_args = &.{};
                out.bind = bind;
                out.path = path;
                out.type = resolved;
                out.value = result;
                return out;
            }

            fn copyRun(w: Self, value: C.CopyRun, r: ?*F.Replay) Error!C.CopyRun {
                var out = value;
                out.src = try w.of(value.src);
                const site = if (r) |replay| replay.take(.destination) else .root;
                out.path = try w.of(value.path);
                out.type = try w.ty(value.type);
                if (r) |replay| try w.replayType(replay, site, value.type, out.type);
                out.start = try w.of(value.start);
                out.end = try w.of(value.end);
                return out;
            }

            fn replayExpr(w: Self, ptr: *C.Expr, r: *F.Replay) Error!*C.Expr {
                if (fresh_stack.low()) return fresh_stack.call(replayExpr, .{ w, ptr, r });
                const id = r.take(.expression);
                const source = w.sourceExpr(ptr);
                var checked = w;
                checked.folding_default = w.folding_default or source != ptr;
                const item = try checked.expr(source.*);
                if (checked.folding_default) try r.finishFold(w.hooks.arena, id);
                try checked.replayType(r, id, ptr.type, item.type);
                return w.copyNode(source, item);
            }

            /// The template is indexed from the same checked tree. Read its type
            /// column only when substitution changes a type, or when a resolved
            /// default supplies a different subtree from the one that was indexed.
            inline fn replayType(w: Self, r: *F.Replay, id: F.OccId, before: Type, after: Type) Error!void {
                if (w.folding_default or before != after) try r.edit(w.hooks.arena, id, after);
            }

            fn sourceExpr(w: Self, ptr: *C.Expr) *C.Expr {
                return if (@hasDecl(HookDecl, "sourceExpr")) w.hooks.sourceExpr(ptr) else ptr;
            }

            fn copyNode(w: Self, source: anytype, item: @TypeOf(source.*)) Error!@TypeOf(source) {
                if (std.meta.eql(source.*, item)) return source;
                const out = try w.hooks.arena.create(@TypeOf(item));
                out.* = item;
                return out;
            }

            fn expr(w: Self, e: C.Expr) Error!if (emit) C.Expr else Type {
                if (e.kind == .binary and (!emit or w.replay == null)) return w.binaryRun(e);
                // A run of calls or fields, as `b.add(1).add(2)…`, nests as long as it is written.
                if (fresh_stack.low()) return fresh_stack.call(expr, .{ w, e });
                if (@hasDecl(HookDecl, "enterExpr")) try w.hooks.enterExpr(&e);
                const t = try w.ty(e.type);
                const kind: Output(C.Expr.Kind) = switch (e.kind) {
                    .func => |f| try w.hooks.funcValue(f, t),
                    .dyn => |d| if (@hasDecl(HookDecl, "tableOf")) blk: {
                        const operand = if (emit) try w.of(d.operand) else try w.expr(d.operand.*);
                        const table = try w.hooks.tableOf(if (emit) operand.type else operand, t.namedIndex().?);
                        break :blk if (emit) .{ .dyn = .{ .operand = operand, .table = table, .borrowed = d.borrowed } } else {};
                    } else try w.exprKind(e.kind, t),
                    else => try w.exprKind(e.kind, t),
                };
                return if (emit) .{ .type = t, .kind = kind, .constant_array = e.constant_array, .run_item = e.run_item, .intent = e.intent, .origin = e.origin } else t;
            }

            fn exprKind(w: Self, kind: C.Expr.Kind, t: Type) Error!Output(C.Expr.Kind) {
                return if (@hasDecl(HookDecl, "kind")) w.hooks.kind(w, kind, t) else w.parts(kind);
            }

            /// Visit the left spine without recursion, in the same order as the fields:
            /// each node's type before both operands, then the right operands on the way back.
            fn binaryRun(w: Self, top: C.Expr) Error!if (emit) C.Expr else Type {
                if (@hasDecl(HookDecl, "enterExpr")) try w.hooks.enterExpr(&top);
                const t = try w.ty(top.type);
                const scratch = std.heap.smp_allocator;
                var run: std.ArrayList(struct { *C.Expr, Type }) = .empty;
                defer run.deinit(scratch);
                var lhs = top.kind.binary.lhs;
                while (true) {
                    const source = w.sourceExpr(lhs);
                    if (source.kind != .binary) break;
                    if (@hasDecl(HookDecl, "enterExpr")) try w.hooks.enterExpr(source);
                    try run.append(scratch, .{ source, try w.ty(source.type) });
                    lhs = source.kind.binary.lhs;
                }
                var walked = try w.of(lhs);
                while (run.pop()) |node| {
                    const source, const node_type = node;
                    const item = try w.binaryNode(source.*, node_type, walked);
                    if (emit) walked = try w.copyNode(source, item);
                }
                const out = try w.binaryNode(top, t, walked);
                return if (emit) out else t;
            }

            fn binaryNode(w: Self, e: C.Expr, t: Type, lhs: Output(*C.Expr)) Error!Output(C.Expr) {
                const b = e.kind.binary;
                const rhs = try w.of(b.rhs);
                return if (emit) .{ .type = t, .kind = .{ .binary = .{ .op = b.op, .lhs = lhs, .rhs = rhs, .loc = b.loc } }, .constant_array = e.constant_array, .intent = e.intent, .origin = e.origin } else {};
            }

            /// Stop the comptime search at recursive nodes, and prune parts with no
            /// checked children or types, such as locations, names and paths.
            fn holds(comptime T: type) bool {
                if (T == Type) return @hasDecl(HookDecl, "ty");
                if (T == C.Expr or T == C.Stmt or T == C.Call or T == C.Body) return true;
                if (T == C.Spec) return false;
                switch (@typeInfo(T)) {
                    .optional => |o| return holds(o.child),
                    .pointer => |p| return holds(p.child),
                    .array => |a| return holds(a.child),
                    inline .@"struct", .@"union" => |info| {
                        inline for (info.field_types) |f| if (holds(f)) return true;
                        return false;
                    },
                    .int, .float, .bool, .@"enum", .void => return false,
                    else => @compileError("checked walk can't tell what a " ++ @typeName(T) ++ " holds"),
                }
            }
        };
    }
};

test {
    _ = facts;
    _ = value_types;
}

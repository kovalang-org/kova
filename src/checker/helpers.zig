//! Shared helpers: functions three subjects or more use: facts about expressions as written, names
//! and text.

const Infos = @import("tables.zig").Infos;
const infoAt = @import("tables.zig").infoAt;
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("../ast.zig");
const C = @import("../checked.zig");
const Type = C.Type;
const TypeInfo = @import("types.zig").TypeInfo;
const slice_decl = @import("types.zig").slice_decl;
const arena_backing = @import("../arena_backing.zig");

pub const missing_std_message = "`std` is not imported in this file";

/// Whether `b` may stand in a name.
pub fn isNameByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

/// Whether `text` holds `name` as a name of its own, not as a part of a longer one.
pub fn hasName(text: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |k| : (from = k + 1) {
        const starts = k == 0 or !isNameByte(text[k - 1]);
        const ends = k + name.len == text.len or !isNameByte(text[k + name.len]);
        if (starts and ends) return true;
    }
    return false;
}

/// Whether `name` is one of `names`.
pub fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// Whether `e` takes its type from where it goes, with none of its own: a number literal,
/// `null`, or an array literal of those, or of none.
pub fn takesType(e: *const ast.Expr) bool {
    const x = stripParens(e);
    if (needsContext(x) or x.kind == .null) return true;
    if (x.kind != .array_lit) return false;
    for (x.kind.array_lit) |item| if (!takesType(item)) return false;
    return true;
}

/// Whether `e` is a call of a function, written as one or on a value, and not a conversion.
pub fn isCall(e: *const ast.Expr) bool {
    return (e.kind == .call and Type.fromName(e.kind.call.callee.text) == null and !isArrayType(e.kind.call.callee.text)) or e.kind == .method_call or (e.kind == .path_call and !e.kind.path_call.value);
}

/// Whether `written`, a name in a body, is an array type, as `[256]u8` in `[256]u8.filled(0)`
/// and `[_]u32` in `[_]u32([5, 1, 4])`: no other name starts so.
pub fn isArrayType(written: []const u8) bool {
    return std.mem.startsWith(u8, written, "[");
}

/// The field of `info`, a struct or an enum, that makes it a C handle: one of a package's,
/// not an `export struct`, with a field that holds a raw pointer, `Ptr<T>`, `?Ptr<T>` or `[N]Ptr<T>`,
/// directly or in an `export struct` it holds (design/c-abi.md, A C handle). A handle is
/// an owner: it moves, and has no `clone` of the compiler's. Null for any other type,
/// `std`'s exempt.
pub fn handlePointer(types: Infos, info: TypeInfo) ?*const TypeInfo.Field {
    if (info.src.in_std or info.exported or info.param or info.c_record != null) return null;
    for (info.fields) |*f| if (holdsPointer(types, f.type)) return f;
    for (info.variants orelse &.{}) |v| for (v.fields) |*f| if (holdsPointer(types, f.type)) return f;
    return null;
}

/// Whether a value of type `t` holds a raw pointer in place: is one, an optional of one,
/// an array of them, or an `export struct` or a C struct holding one (see `handlePointer`);
/// a C function pointer is none.
pub fn holdsPointer(types: Infos, t: Type) bool {
    var visited: Visited = .{};
    defer visited.deinit();
    return pointerWithin(types, t, null, &visited);
}

fn pointerWithin(types: Infos, t: Type, path: ?*const TypePath, visited: *Visited) bool {
    const i = t.base().namedIndex() orelse return false;
    if (visited.met(i, path)) return false;
    const here: TypePath = .{ .index = i, .parent = path };
    const info = infoAt(types, i).*;
    // A C function pointer is plain data, as a function value is: no way into a C object.
    if (info.pointer and info.generic != i) return @import("c_callbacks.zig").function(types, info.args[0]) == null;
    if (info.array != null and info.generic != i) return pointerWithin(types, info.args[0], &here, visited);
    if (!info.exported and info.c_record == null) return false;
    for (info.fields) |f| if (pointerWithin(types, f.type, &here, visited)) return true;
    return false;
}

/// The types a walk over what types hold in place has met, for a walk that ends at the
/// first thing it finds, so a type met again finds nothing new: one walked before found
/// nothing, and one on the walk's path is being walked, which covers it. A type holds
/// itself in place only in a module with a `recursive-type` error, and a walk can meet
/// that cycle: before `checkCycles` cuts it, or past the cut, as through an array's type
/// argument, which the cut field doesn't change. Without it, a walk of a type that holds
/// two of one type, each of which holds two of the next, takes 2^depth steps.
pub const Visited = struct {
    small: [16]u32 = undefined,
    count: usize = 0,
    more: std.AutoHashMapUnmanaged(u32, void) = .empty,

    pub fn deinit(v: *Visited) void {
        v.more.deinit(arena_backing.allocator);
    }

    /// Whether the walk met type `i` before, `path` being where it is now; marks `i` met.
    pub fn met(v: *Visited, i: u32, path: ?*const TypePath) bool {
        // The path still ends a cycle where memory for the wider set runs out.
        if (std.mem.indexOfScalar(u32, v.small[0..v.count], i) != null or v.more.contains(i) or TypePath.has(path, i)) return true;
        if (v.count < v.small.len) {
            v.small[v.count] = i;
            v.count += 1;
        } else v.more.put(arena_backing.allocator, i, {}) catch {};
        return false;
    }
};

/// The types a recursive walk over the fields of types is inside, innermost first, on the
/// stack (see `Visited`).
pub const TypePath = struct {
    index: u32,
    parent: ?*const TypePath,

    pub fn has(path: ?*const TypePath, i: u32) bool {
        var p = path;
        while (p) |x| : (p = x.parent) if (x.index == i) return true;
        return false;
    }
};

/// Whether `decl` is a generic struct or enum of a package's, whose type arguments hold no
/// raw pointer (`Types.pointerArgText`): not `std`'s, nor the compiler's `Ptr<T>`, `[N]T`, a
/// function type or a slice.
pub fn pointerParam(types: Infos, decl: u32) bool {
    const d = infoAt(types, decl).*;
    return d.generic == decl and !d.src.in_std and !d.exported and !d.pointer and d.array == null and d.func == null and d.iface == null;
}

/// The first instance in `t`, a type a body is given, of a package's generic struct or
/// enum with a type argument that holds a raw pointer (see `pointerParam`): its
/// declaration, the type parameter, the type argument and the instance. Null when none.
pub fn pointerInstance(types: Infos, t: Type) ?struct { decl: u32, param: Type, arg: Type, instance: Type } {
    if (t == .err) return null;
    const b = t.base();
    if (b.isUnion()) return pointerInstance(types, b.unionValue()) orelse pointerInstance(types, b.unionError());
    const i = b.namedIndex() orelse return null;
    const info = infoAt(types, i).*;
    const g = info.generic orelse return null;
    if (g == i) return null;
    if (pointerParam(types, g)) for (info.args, infoAt(types, g).args) |a, p| {
        if (holdsPointer(types, a)) return .{ .decl = g, .param = p, .arg = a, .instance = b };
    };
    for (info.args) |a| if (pointerInstance(types, a)) |x| return x;
    return null;
}

/// What makes `info`, a struct or an enum of a package's, an owner on every target
/// (provisional): a field whose type as
/// written names a `c::` type anywhere, as `id: c::pthread_t` or `List<c::struct_stat>`,
/// which may hold a pointer on one target and not on the next; or, of an instance of its
/// generic type, a type argument that is or holds a C struct, as `Pair<c::struct_stat>`.
/// Any other `c::` type is no type argument of it (see `cTypedefArgument`). Null for any
/// other, `std`'s, an `export struct`'s and a C struct's.
pub fn cOwner(types: Infos, info: TypeInfo) ?COwner {
    if (info.src.in_std or info.exported or info.param or info.c_record != null or info.pointer or info.array != null or info.func != null or info.iface != null) return null;
    for (info.fields) |*f| if (f.c_written != null) return .{ .field = f };
    for (info.variants orelse &.{}) |v| for (v.fields) |*f| if (f.c_written != null) return .{ .field = f };
    if (info.generic == null) return null;
    for (info.args, 0..) |a, k| if (namesCRecord(types, a)) return .{ .arg = @intCast(k) };
    return null;
}

/// Whether `arg`, written `written` for a type parameter of `decl`, names a `c::` type that
/// is no type argument of it (`c-argument`, design/c-abi.md, A C handle, provisional): a
/// typedef of a number or an enum, as `c::time_t`, anywhere in `written`, given to a
/// package's generic struct or enum. It is that number here, so the instance can't be told
/// from one instantiated with the number, so it can't give that instance owner semantics; and
/// it may be a pointer on another target, where it is `pointer-argument`. A C struct makes
/// an instance of its own (see `cOwner`), and a raw pointer has its own error.
pub fn cTypedefArgument(types: Infos, decl: u32, arg: Type, written: []const u8) bool {
    return pointerParam(types, decl) and namesC(written) and !namesCRecord(types, arg) and !holdsPointer(types, arg);
}

pub const COwner = union(enum) {
    field: *const TypeInfo.Field,
    arg: u32,
};

/// Whether type `t` is or holds a C struct where it is written, as `?c::struct_stat`,
/// `[2]c::struct_iovec` or `Ptr<c::FILE>` (see `cOwner`).
fn namesCRecord(types: Infos, t: Type) bool {
    if (t == .err) return false;
    const b = t.base();
    if (b.isUnion()) return namesCRecord(types, b.unionValue()) or namesCRecord(types, b.unionError());
    const i = b.namedIndex() orelse return false;
    if (infoAt(types, i).c_record != null) return true;
    if (infoAt(types, i).param or infoAt(types, i).generic == null or infoAt(types, i).generic == i) return false;
    for (infoAt(types, i).args) |a| if (namesCRecord(types, a)) return true;
    return false;
}

/// Whether `written`, a type as written, names a `c::` type: `c::` after no part of a name.
pub fn namesC(written: []const u8) bool {
    var k: usize = 0;
    while (std.mem.indexOfPos(u8, written, k, "c::")) |at| : (k = at + 1) {
        if (at == 0 or !(std.ascii.isAlphanumeric(written[at - 1]) or written[at - 1] == '_')) return true;
    }
    return false;
}

/// Plain data, an unknown answer (a field type erred), or the first definite reason
/// the type isn't plain. A field witness selects one edge, not a tree of reasons.
pub const Plain = union(enum) {
    plain,
    unknown,
    string,
    parameter,
    cleanup,
    slice,
    result: Type,
    items: Type,
    indirect: FieldSite,
    handle: *const TypeInfo.Field,
    c_owner: COwner,
    field: FieldSite,
    /// Internal to the walk: don't select an edge back into a malformed cycle.
    cycle,

    pub const FieldSite = struct {
        list: u32,
        index: u32,

        pub fn record(site: FieldSite, info: *const TypeInfo) @import("tables.zig").Record {
            return if (site.list == 0) info.record() else info.variantRecord(site.list - 1);
        }
    };
};

pub fn isPlainIn(types: Infos, t: Type) bool {
    return classifyPlain(types, t) == .plain;
}

pub fn classifyPlain(types: Infos, t: Type) Plain {
    const p = plainAt(types, t);
    return if (p == .cycle) .unknown else p;
}

fn plainAt(types: Infos, t: Type) Plain {
    const b = t.base();
    if (b.isUnion()) {
        const value = b.unionValue();
        const v = plainAt(types, value);
        switch (v) {
            .plain, .unknown => {},
            .cycle => return .cycle,
            else => return .{ .result = value },
        }
        const err = b.unionError();
        return switch (plainAt(types, err)) {
            .plain => v,
            .unknown => .unknown,
            .cycle => .cycle,
            else => .{ .result = err },
        };
    }
    // A `String` owns its bytes, unless it is a literal, which is known only when the
    // program runs. A bare `.err` stays plain for recovery; an erred field doesn't.
    if (b == .string) return .string;
    const s = b.namedIndex() orelse return .plain;
    if (heldOf(types, s)) |h| return h.plain;
    // The frozen graph is acyclic by value. Unsettled shells have no
    // cached answer; even their temporary visit state must stay read-only.
    if (s < types.frozen.len) return plainNamed(types, s);
    if (infoAt(types, s).held == .walking) return .cycle;
    infoAt(types, s).held = .walking;
    defer infoAt(types, s).held = .unknown;
    return plainNamed(types, s);
}

fn plainNamed(types: Infos, s: u32) Plain {
    const info = infoAt(types, s);
    // A type parameter may be any type, so a generic body copies none for free, but one
    // that a numeric constraint holds to the built-in numbers, or `std::simd`'s to the vectors.
    if (info.param) return if (info.numeric.count() > 0 or info.lanes != null) .plain else .parameter;
    if (info.drops) return .cleanup;
    // A slice is a view: it has no copy of its own, free or not.
    if (std.mem.eql(u8, infoAt(types, info.decl(s)).name, slice_decl)) return .slice;
    for (0..lists(info)) |k| for (listAt(info, k), 0..) |f, i| {
        if (f.indirect) return .{ .indirect = .{ .list = @intCast(k), .index = @intCast(i) } };
    };
    if (handlePointer(types, info.*)) |f| return .{ .handle = f };
    if (cOwner(types, info.*)) |o| return .{ .c_owner = o };
    var unknown = false;
    for (0..lists(info)) |k| for (listAt(info, k), 0..) |f, i| {
        switch (if (f.type == .err) Plain.unknown else plainAt(types, f.type)) {
            .plain => {},
            .unknown => unknown = true,
            .cycle => return .cycle,
            else => return if (info.array != null)
                .{ .items = f.type }
            else
                .{ .field = .{ .list = @intCast(k), .index = @intCast(i) } },
        }
    };
    return if (unknown) .unknown else .plain;
}

/// Whether a view of `t`, a struct or an enum, is held as a copy, as a `String`'s is,
/// not by address: nothing of it lies in place that a view could be taken of, so a
/// copy reads what the value does while the value can't change. Each field is a number,
/// a `bool`, a `String`, a slice, such a struct or enum, or an optional of one; an array,
/// a pointer, a function value or a type of C's lies in place, or holds what a copy
/// doesn't. A struct literal that holds a view is of such a type (design/memory.md, Returning a view).
pub fn viewCopiesIn(types: Infos, t: Type) bool {
    return viewCopiesAt(types, t, 0);
}

/// The most structs and enums `viewCopiesAt` goes into past the first.
const copies_depth = 16;

fn viewCopiesAt(types: Infos, t: Type, depth: u32) bool {
    if (depth > copies_depth) return false;
    const s = t.namedIndex() orelse return false;
    if (heldOf(types, s)) |h| return h.copies and depth + h.copies_depth <= copies_depth;
    return copiesNamed(types, s, depth);
}

fn copiesNamed(types: Infos, s: u32, depth: u32) bool {
    if (!copiesHere(types, s)) return false;
    const info = infoAt(types, s).*;
    for (info.fields) |f| if (!fieldCopiesAt(types, f, depth)) return false;
    for (info.variants orelse &.{}) |v| for (v.fields) |f| if (!fieldCopiesAt(types, f, depth)) return false;
    return true;
}

/// Whether struct or enum `s` keeps its views copies, but for its fields.
fn copiesHere(types: Infos, s: u32) bool {
    const info = infoAt(types, s).*;
    if (info.open or info.param or info.pointer or info.iface != null or info.func != null or info.array != null or info.c_record != null or info.drops or info.used_up != null) return false;
    if (std.mem.eql(u8, infoAt(types, info.decl(s)).name, slice_decl)) return false;
    return handlePointer(types, info) == null and cOwner(types, info) == null;
}

/// Whether field `f` keeps its type's views copies (see `viewCopiesIn`).
pub fn fieldCopies(types: Infos, f: TypeInfo.Field) bool {
    return fieldCopiesAt(types, f, 0);
}

fn fieldCopiesAt(types: Infos, f: TypeInfo.Field, depth: u32) bool {
    const b = copiesInto(types, f) orelse return !f.indirect and !f.type.base().isUnion();
    return viewCopiesAt(types, b, depth + 1);
}

/// The struct or enum field `f` keeps its views copies if, which `viewCopiesAt` goes into;
/// null where it does or doesn't by itself (see `fieldCopiesAt`).
fn copiesInto(types: Infos, f: TypeInfo.Field) ?Type {
    if (f.indirect) return null;
    const b = f.type.base();
    if (b.isUnion() or b == .string) return null;
    const s = b.namedIndex() orelse return null;
    if (std.mem.eql(u8, infoAt(types, infoAt(types, s).decl(s)).name, slice_decl) and !infoAt(types, s).param) return null;
    return b;
}

/// Facts for `classifyPlain` and `viewCopiesIn`. Caching by type avoids exponential
/// walks when each level embeds several values of the same type.
pub const Held = struct {
    plain: Plain,
    /// Whether a view of it is a copy (see `viewCopiesIn`) as far down as it goes, and
    /// how many structs and enums down `viewCopiesAt` goes past it.
    copies: bool,
    copies_depth: u32,
};

/// `Held` of type `s`, worked out the first time it is asked for once `s` is `settled`
/// and so is each type it holds in place, then kept (`TypeInfo.held`); null before, and
/// the walk is made afresh. Each type it holds is worked out first, so each is walked
/// once. A type that holds itself in place, only in a module with an error before
/// `checkCycles` makes the cycle's last field `.err`, is never kept.
pub fn heldOf(types: Infos, s: u32) ?*const Held {
    switch (infoAt(types, s).held) {
        .known => |*h| return h,
        .walking => return null,
        .unknown => if (s < types.frozen.len or !infoAt(types, s).settled) return null,
    }
    infoAt(types, s).held = .walking;
    const info = infoAt(types, s);
    for (0..lists(info)) |k| {
        if (!heldWithin(types, listAt(info, k))) {
            infoAt(types, s).held = .unknown;
            return null;
        }
    }
    // Keep the maximum depth across inline fields for `viewCopiesAt`'s depth limit.
    var copies = copiesHere(types, s);
    var depth: u32 = 0;
    for (0..lists(info)) |k| for (listAt(info, k)) |f| {
        if (copiesInto(types, f)) |b| {
            const in = heldOf(types, b.namedIndex().?).?;
            copies = copies and in.copies;
            depth = @max(depth, 1 + in.copies_depth);
        } else if (f.indirect or f.type.base().isUnion()) copies = false;
    };
    infoAt(types, s).held = .{ .known = .{ .plain = plainNamed(types, s), .copies = copies, .copies_depth = depth } };
    return &infoAt(types, s).held.known;
}

/// How many lists of fields `info` has: its own, then each variant's (see `listAt`).
fn lists(info: *const TypeInfo) usize {
    return 1 + if (info.variants) |vs| vs.len else 0;
}

fn listAt(info: *const TypeInfo, k: usize) []const TypeInfo.Field {
    return if (k == 0) info.fields else info.variants.?[k - 1].fields;
}

/// Whether each type `fields` hold in place has its `Held` (see `heldOf`).
fn heldWithin(types: Infos, fields: []const TypeInfo.Field) bool {
    for (fields) |f| if (!f.indirect and !heldIn(types, f.type)) return false;
    return true;
}

fn heldIn(types: Infos, t: Type) bool {
    const b = t.base();
    if (b.isUnion()) return heldIn(types, b.unionValue()) and heldIn(types, b.unionError());
    const s = b.namedIndex() orelse return true;
    return heldOf(types, s) != null;
}

/// What one narrowing of a value of type `t` gives: what an optional holds, or the value of
/// a `T!E`; null for any other type.
pub fn narrowed(t: Type) ?Type {
    if (t.isOptional()) return t.item();
    if (t.isUnion()) return t.unionValue();
    return null;
}

/// Whether path `a` starts with path `b`, or is it.
pub fn startsWith(a: []const []const u8, b: []const []const u8) bool {
    if (b.len > a.len) return false;
    for (a[0..b.len], b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// Whether a use of the part at `used` meets the moved part `moved`: a read meets the part
/// itself, what is inside it and what holds it; an assignment meets only what holds it,
/// since it gives the part itself a new value.
pub fn meets(moved: []const []const u8, used: []const []const u8, assign: bool) bool {
    if (assign) return moved.len < used.len and startsWith(used, moved);
    return startsWith(used, moved) or startsWith(moved, used);
}

/// The names nearest `name` by spelling, for the fix of an unknown name: at most 3, never
/// the whole set they are chosen from (design/tooling.md, Tooling). Near is a third of the name's
/// length in edits or fewer, one at least, as in Rust: a changed, added or removed byte, or
/// two swapped, with case ignored. A name of one byte is near only the same byte in the
/// other case: any two are one edit apart, which tells nothing. A name that abbreviates
/// another (see `abbreviates`) is near too, after those an edit or more away.
pub const Nearest = struct {
    name: []const u8,
    found: [3]Near = undefined,
    len: usize = 0,

    const Near = struct { edits: usize, text: []const u8 };

    /// How `fix` starts, so a caller can tell a near name from no name.
    pub const lead = "did you mean ";

    /// Considers a candidate whose name is `key`, written `text` in the fix.
    pub fn add(n: *Nearest, key: []const u8, text: []const u8) void {
        if (std.mem.eql(u8, key, n.name)) return;
        const limit = if (n.name.len < 2) 0 else @max(1, n.name.len / 3);
        const d = edits(n.name, key, limit) orelse if (abbreviates(n.name, key)) limit + 1 else return;
        n.addAt(d, text);
    }

    /// A known distance, including zero for the right name in another module.
    pub fn addAt(n: *Nearest, d: usize, text: []const u8) void {
        for (n.found[0..n.len]) |f| if (std.mem.eql(u8, f.text, text)) return;
        // Nearest first; at one distance, in the order of the text, so the fix doesn't
        // depend on the order of the files.
        var i = n.len;
        while (i > 0 and (n.found[i - 1].edits > d or (n.found[i - 1].edits == d and std.mem.order(u8, n.found[i - 1].text, text) == .gt))) i -= 1;
        if (i == n.found.len) return;
        n.len = @min(n.len + 1, n.found.len);
        std.mem.copyBackwards(Near, n.found[i + 1 .. n.len], n.found[i .. n.len - 1]);
        n.found[i] = .{ .edits = d, .text = text };
    }

    /// "did you mean `a`?", "… `a` or `b`?" or "… `a`, `b` or `c`?", or null when no name
    /// is near.
    pub fn fix(n: Nearest, arena: Allocator) !?[]const u8 {
        if (n.len == 0) return null;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, lead);
        for (n.found[0..n.len], 0..) |f, i| try out.print(arena, "{s}`{s}`", .{ if (i == 0) "" else if (i + 1 == n.len) " or " else ", ", f.text });
        try out.append(arena, '?');
        return out.items;
    }

    /// Whether `a` is `b` with words shortened, as `SimClock` is `SimulatedClock` and `is_dig` is
    /// `is_digit`: as many words, split at `_` and before a capital after a small letter or a
    /// digit, each of `a`'s the start of `b`'s, case ignored, and one shortened to 3 bytes
    /// or more, never fewer, which would match too much.
    fn abbreviates(a: []const u8, b: []const u8) bool {
        var x: Words = .{ .text = a };
        var y: Words = .{ .text = b };
        var shortened = false;
        while (x.next()) |wa| {
            const wb = y.next() orelse return false;
            if (!std.ascii.startsWithIgnoreCase(wb, wa)) return false;
            if (wa.len == wb.len) continue;
            if (wa.len < 3) return false;
            shortened = true;
        }
        return shortened and y.next() == null;
    }

    const Words = struct {
        text: []const u8,
        at: usize = 0,

        fn next(w: *Words) ?[]const u8 {
            while (w.at < w.text.len and w.text[w.at] == '_') w.at += 1;
            if (w.at == w.text.len) return null;
            const start = w.at;
            w.at += 1;
            while (w.at < w.text.len and w.text[w.at] != '_' and !(std.ascii.isUpper(w.text[w.at]) and !std.ascii.isUpper(w.text[w.at - 1]))) w.at += 1;
            return w.text[start..w.at];
        }
    };

    /// The edits from `a` to `b`, or null past `limit`.
    fn edits(a: []const u8, b: []const u8, limit: usize) ?usize {
        const max = 64;
        if (a.len > max or b.len > max or @max(a.len, b.len) - @min(a.len, b.len) > limit) return null;
        // Three rows of the table of edits between prefixes, for the swap.
        var rows: [3][max + 1]usize = undefined;
        for (0..b.len + 1) |j| rows[0][j] = j;
        for (a, 1..) |x, i| {
            const prev2 = &rows[(i + 1) % 3];
            const prev = &rows[(i + 2) % 3];
            const row = &rows[i % 3];
            row[0] = i;
            for (b, 1..) |y, j| {
                const cost: usize = if (std.ascii.toLower(x) == std.ascii.toLower(y)) 0 else 1;
                row[j] = @min(prev[j] + 1, row[j - 1] + 1, prev[j - 1] + cost);
                if (i > 1 and j > 1 and std.ascii.toLower(x) == std.ascii.toLower(b[j - 2]) and std.ascii.toLower(a[i - 2]) == std.ascii.toLower(y)) row[j] = @min(row[j], prev2[j - 2] + 1);
            }
        }
        const d = rows[a.len % 3][b.len];
        return if (d <= limit) d else null;
    }
};

test "Nearest" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var n: Nearest = .{ .name = "Lenght" };
    for ([_][]const u8{ "Length", "Light", "Len", "Shape", "length" }) |k| n.add(k, k);
    try std.testing.expectEqualStrings("did you mean `Length`, `length` or `Light`?", (try n.fix(arena)).?);
    var none: Nearest = .{ .name = "int" };
    for ([_][]const u8{ "i8", "u32", "Point" }) |k| none.add(k, k);
    try std.testing.expectEqual(null, try none.fix(arena));
    var one: Nearest = .{ .name = "expect_neer" };
    inline for (.{ "expect", "expect_near", "set_env" }) |k| one.add(k, "testing::" ++ k);
    try std.testing.expectEqualStrings("did you mean `testing::expect_near`?", (try one.fix(arena)).?);
    var short: Nearest = .{ .name = "SimClock" };
    for ([_][]const u8{ "SimulatedClock", "Simulated", "SimClockX", "Io" }) |k| short.add(k, k);
    try std.testing.expectEqualStrings("did you mean `SimClockX` or `SimulatedClock`?", (try short.fix(arena)).?);
    var single: Nearest = .{ .name = "T" };
    for ([_][]const u8{ "U", "Tag", "t" }) |k| single.add(k, k);
    try std.testing.expectEqualStrings("did you mean `t`?", (try single.fix(arena)).?);
    try std.testing.expect(Nearest.abbreviates("is_dig", "is_digit"));
    try std.testing.expect(Nearest.abbreviates("Chan", "Channel"));
    try std.testing.expect(!Nearest.abbreviates("SiClock", "SimulatedClock"));
    try std.testing.expect(!Nearest.abbreviates("Sim", "SimulatedClock"));
    try std.testing.expect(!Nearest.abbreviates("Io", "Io"));
}

/// Whether `e` names a place: a name, and its fields and items, each item's index
/// computed with no call, so that the same text names the same place twice.
pub fn isPlace(e: *const ast.Expr) bool {
    var p = stripParens(e);
    while (true) switch (p.kind) {
        .name => return true,
        .field => |f| p = stripParens(f.object),
        .index => |i| {
            if (!callFree(i.index)) return false;
            p = stripParens(i.object);
        },
        else => return false,
    };
}

/// Whether `e` is a literal, a place, or an operation on them.
pub fn callFree(e: *const ast.Expr) bool {
    const x = stripParens(e);
    return switch (x.kind) {
        .int, .float, .span, .bool, .string, .char => true,
        .unary => |u| callFree(u.operand),
        .binary => |b| callFree(b.lhs) and callFree(b.rhs),
        else => isPlace(x),
    };
}

/// Whether an expression is made of number literals only, so that it needs its type from
/// its context: a literal, or parentheses, unary minus or arithmetic around such, or a
/// `match` whose every value is such.
pub fn needsContext(e: *const ast.Expr) bool {
    return switch (e.kind) {
        .int, .float => true,
        .paren => |inner| needsContext(inner),
        .unary => |u| u.op != .not and needsContext(u.operand),
        // A loop down the left side, as of a long `a + b + c`.
        .binary => {
            var x = e;
            while (x.kind == .binary) : (x = x.kind.binary.lhs) {
                if (!x.kind.binary.op.isArithmetic() or !needsContext(x.kind.binary.rhs)) return false;
            }
            return needsContext(x);
        },
        .match => {
            const choice = ast.Choice.of(e).?;
            var any = false;
            for (0..choice.len()) |k| {
                const stmts = choice.block(k).stmts;
                if (stmts.len == 0 or stmts[stmts.len - 1] != .expr) continue;
                if (!needsContext(stmts[stmts.len - 1].expr)) return false;
                any = true;
            }
            return any;
        },
        else => false,
    };
}

/// The name of the value a fix declares a function on: the parameter's own, or for `_`
/// the initial of the type, as `p` for `Point`.
pub fn valueName(param: []const u8, type_name: []const u8) []const u8 {
    if (!std.mem.eql(u8, param, "_")) return param;
    const letters = "abcdefghijklmnopqrstuvwxyz";
    const k = std.mem.indexOfScalar(u8, letters, std.ascii.toLower(type_name[0])) orelse return "x";
    return letters[k .. k + 1];
}

/// Whether `name` is `copy` or `clone`, which the compiler writes for every struct.
pub fn isCopyWord(name: []const u8) bool {
    return std.mem.eql(u8, name, "copy") or std.mem.eql(u8, name, "clone");
}

/// The expression inside any parentheses around `e`, and past an `own` before it: the
/// place `own x` takes is `x` (`ownMark` finds the word). A check that reads past the word
/// judges it (`moves.judge`); one none judges has `own-untaken` (`moves.ownsJudged`).
pub fn stripParens(e: *const ast.Expr) *const ast.Expr {
    var x = e;
    while (true) switch (x.kind) {
        .paren, .give => |inner| x = inner,
        else => return x,
    };
}

/// `own x`, `e` or inside its parentheses; null where no `own` stands before it.
pub fn ownMark(e: *const ast.Expr) ?*const ast.Expr {
    const x = e.stripParens();
    return if (x.kind == .give) x else null;
}

/// `x` of `own x`, `e`; any other `e` as it is.
pub fn pastOwn(e: *const ast.Expr) *const ast.Expr {
    return if (ownMark(e)) |g| g.kind.give else e;
}

/// The value of `T.MIN` or `T.MAX`, `e`, for an integer type `T`, with `T`. Null for any
/// other expression.
pub fn typeLimit(e: *const ast.Expr) ?struct { type: Type, value: i128 } {
    const inner = stripParens(e);
    if (inner.kind != .field) return null;
    const f = inner.kind.field;
    if (f.colons or f.object.kind != .name) return null;
    const t = Type.fromName(f.object.kind.name) orelse return null;
    if (!t.isInt()) return null;
    if (std.mem.eql(u8, f.name.text, "MIN")) return .{ .type = t, .value = t.min() };
    if (std.mem.eql(u8, f.name.text, "MAX")) return .{ .type = t, .value = t.max() };
    return null;
}

/// The type a fix gives `e`, an array literal of literals, as `[_]u32`, `[_][2]i32` or
/// `[_]?u32`: `_` for its own length, the length of its first item for an inner one.
pub fn arrayExample(arena: Allocator, e: *const ast.Expr) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "[_]");
    var x = stripParens(e);
    while (x.kind.array_lit.len > 0 and stripParens(x.kind.array_lit[0]).kind == .array_lit) {
        x = stripParens(x.kind.array_lit[0]);
        try out.print(arena, "[{d}]", .{x.kind.array_lit.len});
    }
    try out.print(arena, "{s}{s}", .{ if (hasNull(e)) "?" else "", exampleType(e) });
    return out.items;
}

/// Whether `null` is an item of `e`, an array literal, or of one inside it.
fn hasNull(e: *const ast.Expr) bool {
    const x = stripParens(e);
    return switch (x.kind) {
        .null => true,
        .array_lit => |items| for (items) |i| {
            if (hasNull(i)) break true;
        } else false,
        else => false,
    };
}

/// The type a fix suggests for a literal expression: C's, as `i32` for an `int`, if it has a
/// number of `c.h` in it; else `f64` if it has a float literal, or else the first of `i32`
/// and `i64` if it has a minus sign, of `u32` and `u64` if not, that holds every integer
/// literal in it (the wider where neither does).
pub fn exampleType(e: *const ast.Expr) []const u8 {
    if (fromC(e)) |k| if (k.type) |t| return t;
    if (hasFloat(e)) return "f64";
    const narrow: Type, const wide: Type = if (hasMinus(e)) .{ .i32, .i64 } else .{ .u32, .u64 };
    return @tagName(if (@import("operators.zig").literalsHold(e, narrow)) narrow else wide);
}

/// The type a fix gives a constant whose value is `e`, as its literals show it: `usize` for
/// `10`, `i64` for `-1`, `f64`, `bool`, `String`, `u8` for a character, `std::Duration` for a
/// span, `u32` for `u32(5)`, C's for a number of `c.h`, and for an array literal `[_]` and its
/// items', as `[_][2]f64`. Null where they don't show it, as for a constant's name.
pub fn literalType(arena: Allocator, e: *const ast.Expr) !?[]const u8 {
    var x = stripParens(e);
    if (x.kind != .array_lit) return literalItem(x);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "[_]");
    while (x.kind == .array_lit and x.kind.array_lit.len > 0) {
        x = stripParens(x.kind.array_lit[0]);
        if (x.kind == .array_lit) try out.print(arena, "[{d}]", .{x.kind.array_lit.len});
    }
    try out.appendSlice(arena, literalItem(x) orelse return null);
    return out.items;
}

fn literalItem(e: *const ast.Expr) ?[]const u8 {
    if (needsContext(e)) if (fromC(e)) |k| return k.type;
    return switch (e.kind) {
        .int => |lit| if (lit.negative) "i64" else "usize",
        .float => "f64",
        .bool => "bool",
        .string => "String",
        .char => "u8",
        .span => "std::Duration",
        .paren => |inner| literalItem(inner),
        .unary => |u| switch (u.op) {
            .not => "bool",
            .neg => if (literalItem(u.operand)) |t| (if (std.mem.eql(u8, t, "usize")) "i64" else t) else null,
            .bit_not => literalItem(u.operand),
            .deref, .deref_after => null,
        },
        .binary => |b| if (b.op.isComparison() or b.op == .@"and" or b.op == .@"or") "bool" else spans: {
            // A span by a count is a span, and a span divided by a span a count.
            const l = literalItem(b.lhs) orelse break :spans null;
            const r = literalItem(b.rhs) orelse break :spans null;
            const span = [2]bool{ std.mem.eql(u8, l, "std::Duration"), std.mem.eql(u8, r, "std::Duration") };
            if (span[0] and span[1] and b.op == .div) break :spans "i64";
            if (span[0] or span[1]) break :spans if (span[1]) r else l;
            // A bare integer's `usize`, then a negative one's `i64`, give way to the other
            // side's type: `2 * 1.5` is an `f64`, `2 * -1` an `i64`, `1 + u32(5)` a `u32`.
            break :spans if (literalRank(r) > literalRank(l)) r else l;
        },
        .call => |call| if (Type.fromName(call.callee.text) != null) call.callee.text else null,
        else => null,
    };
}

fn literalRank(t: []const u8) u2 {
    return if (std.mem.eql(u8, t, "usize")) 0 else if (std.mem.eql(u8, t, "i64")) 1 else 2;
}

/// The first number of `c.h`, written `c::NAME`, in `e`, a literal expression (see
/// `needsContext`).
pub fn fromC(e: *const ast.Expr) ?*const ast.FromC {
    return switch (e.kind) {
        .int => |lit| lit.c,
        .float => |lit| lit.c,
        .paren => |inner| fromC(inner),
        .unary => |u| fromC(u.operand),
        .binary => |b| fromC(b.lhs) orelse fromC(b.rhs),
        else => null,
    };
}

/// Whether a float literal is in `e`, a literal expression (see `needsContext`), or an
/// argument of a call its literals type (`literalCall`).
pub fn hasFloat(e: *const ast.Expr) bool {
    return switch (e.kind) {
        .float => true,
        .paren => |inner| hasFloat(inner),
        .unary => |u| hasFloat(u.operand),
        .binary => |b| hasFloat(b.lhs) or hasFloat(b.rhs),
        .array_lit => |items| for (items) |x| {
            if (hasFloat(x)) break true;
        } else false,
        inline .call, .path_call, .method_call => |call| for (call.args) |x| {
            if (hasFloat(x)) break true;
        } else false,
        else => false,
    };
}

/// Whether `e`, a value that takes its type from where it goes (`takesType`, or a call its
/// literals alone type), is an `f64`'s where nothing gives it a type: it holds a float
/// literal, and no `null` or number of C, which keep their errors. Integer literals alone
/// have no default.
pub fn floatDefault(e: *const ast.Expr) bool {
    return literalsIn(e) == .float;
}

/// Whether `es`, taken together, are an `f64`'s (`floatDefault`), as both sides of `1.5 < 2`.
pub fn floatDefaultOf(es: []const *const ast.Expr) bool {
    return allOf(es) == .float;
}

/// What the literals of `e` are: integers alone, a float among them, or something else
/// (`null`, a number of C, a value with a type).
const Literals = enum { ints, float, other };

fn literalsIn(e: *const ast.Expr) Literals {
    return switch (e.kind) {
        .int => |lit| if (lit.c != null) .other else .ints,
        .float => |lit| if (lit.c != null) .other else .float,
        .paren => |inner| literalsIn(inner),
        .unary => |u| literalsIn(u.operand),
        .binary => |b| joined(literalsIn(b.lhs), literalsIn(b.rhs)),
        .array_lit => |items| allOf(items),
        inline .call, .path_call, .method_call => |call| allOf(call.args),
        else => .other,
    };
}

fn allOf(es: []const *const ast.Expr) Literals {
    var r: Literals = .ints;
    for (es) |x| r = joined(r, literalsIn(x));
    return r;
}

fn joined(a: Literals, b: Literals) Literals {
    if (a == .other or b == .other) return .other;
    return if (a == .float or b == .float) .float else .ints;
}

pub fn hasMinus(e: *const ast.Expr) bool {
    return switch (e.kind) {
        .int => |lit| lit.negative,
        .float => |lit| lit.negative,
        .paren => |inner| hasMinus(inner),
        .unary => |u| u.op == .neg or hasMinus(u.operand),
        .binary => |b| hasMinus(b.lhs) or hasMinus(b.rhs),
        .array_lit => |items| for (items) |x| {
            if (hasMinus(x)) break true;
        } else false,
        inline .call, .path_call, .method_call => |call| for (call.args) |x| {
            if (hasMinus(x)) break true;
        } else false,
        else => false,
    };
}

test "hasName" {
    try std.testing.expect(hasName("try written(mut out, text, io)", "out"));
    try std.testing.expect(hasName("out", "out"));
    try std.testing.expect(!hasName("try written(mut stdout, outs, io)", "out"));
    try std.testing.expect(!hasName("shout_out2", "out"));
}

test "Held: kept once settled, as the walk answers, a wide tree in linear time" {
    const src: @import("../diag.zig").Source = .{ .name = "t.kova", .text = "", .line_starts = &.{} };
    // `N0 { a: u32 }`, then `N{k} { l: N{k-1}, r: N{k-1} }`: each walked afresh, 2^60 steps.
    const n = 60;
    var types: [n + 1]TypeInfo = undefined;
    var fields: [n + 1][2]TypeInfo.Field = undefined;
    for (0..n + 1) |k| {
        fields[k] = if (k == 0)
            .{ .{ .name = "a", .start = 0, .type = .u32 }, undefined }
        else
            .{ .{ .name = "l", .start = 0, .type = Type.ofNamed(@intCast(k - 1)) }, .{ .name = "r", .start = 0, .type = Type.ofNamed(@intCast(k - 1)) } };
        types[k] = .{ .name = "N", .src = &src, .name_start = 0, .line = 0, .in_test_file = false, .fields = fields[k][0..if (k == 0) 1 else 2], .settled = true };
    }
    try std.testing.expect(isPlainIn(.init(&types), Type.ofNamed(n)));
    for (&types) |*info| try std.testing.expect(info.held == .known and info.held.known.plain == .plain);
    // A view copies as far as `viewCopiesAt` goes: 16 structs below the first.
    for (0..n + 1) |k| try std.testing.expectEqual(k <= copies_depth, viewCopiesIn(.init(&types), Type.ofNamed(@intCast(k))));
    try std.testing.expectEqual(@as(u32, n), heldOf(.init(&types), n).?.copies_depth);
    // Unsettled types use the uncached walk, which must agree with the cached facts.
    for (types[0..18]) |*t| t.* = .{ .name = t.name, .src = t.src, .name_start = 0, .line = 0, .in_test_file = false, .fields = t.fields };
    for (0..18) |k| try std.testing.expectEqual(k <= copies_depth, viewCopiesIn(.init(&types), Type.ofNamed(@intCast(k))));
    try std.testing.expect(heldOf(.init(&types), 17) == null);
}

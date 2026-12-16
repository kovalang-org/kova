//! Static file binding, with no object-format records or process addresses.
//! Discover lazy definitions in archive order, reading only selected members. Keep local
//! symbols fragment-relative; resolve all public C symbols in one namespace.
const std = @import("std");
const image = @import("../image/image.zig");
const input = @import("static_input.zig");
const Allocator = std.mem.Allocator;
pub const Error = input.ReadError || error{InvalidImage};

const Definition = struct { value: Value, weak: bool };
const Slot = union(enum) { definition: Definition, lazy: Candidate, needed };
pub const Policy = struct {
    qualify: *const fn (image.Name) image.Name = identity,
    synthetic: []const Synthetic = &.{},
    /// Whether a name no input defines may come from the system's shared library, where a
    /// writer imports one.
    importable: *const fn (image.Name) bool = never,

    pub const Synthetic = struct { name: image.Name, value: Value };

    fn identity(name: image.Name) image.Name {
        return name;
    }

    fn never(_: image.Name) bool {
        return false;
    }
};
pub const Value = union(enum) { section: image.Ref, absolute: usize, synthetic: SyntheticId, weak_zero, undefined_symbol: image.Name, absent };
// The file policy and writer agree on the meaning; the binder just carries it.
pub const SyntheticId = enum(u8) { _ };
pub const Member = struct {
    object: input.Object,
    discarded: []const bool,
    // A name's winning definition, shared by every fixup of this symbol. Filled on
    // first use, after binding: no archive can now grow the map or replace a weak def.
    definitions: []?*const Value,
};
pub const Bound = struct {
    objects: []const Member,
    names: image.NameMap(Slot),
    qualify: *const fn (image.Name) image.Name,
    /// The archive members loaded, in order: the objects after the direct ones.
    pulled: []const Candidate = &.{},

    pub fn resolve(b: *const Bound, ref: image.Ref) Value {
        const member = &b.objects[ref.fragment];
        const cached = &member.definitions[ref.symbol];
        if (cached.*) |value| return value.*;
        const obj = member.object;
        const sym = obj.fragment.symbols[ref.symbol];
        const prop = obj.symbol(ref.symbol);
        return switch (sym.linkage) {
            .local => if (member.discarded[sym.linkage.local.section]) .absent else .{ .section = ref },
            else => blk: {
                if (prop.value == .omitted) break :blk .absent;
                if (prop.value == .absolute and symbolName(sym).?.spelling.len == 0) break :blk .{ .absolute = prop.value.absolute };
                const name = b.qualify(symbolName(sym).?);
                if (b.names.getPtr(name)) |slot| if (slot.* == .definition) {
                    cached.* = &slot.definition.value;
                    break :blk slot.definition.value;
                };
                break :blk if (prop.weak) .weak_zero else .{ .undefined_symbol = name };
            },
        };
    }
};

fn symbolName(sym: image.Symbol) ?image.Name {
    return switch (sym.linkage) {
        .local => null,
        .global, .exported => |d| d.name,
        .imported => |name| name,
    };
}

/// An archive member: the archive's position in the link's list and the member's index key.
pub const Candidate = struct { archive: usize, member: usize };
const Cursor = struct { fragment: usize, symbol: usize = 0 };
const State = struct {
    a: Allocator,
    policy: Policy,
    archives: []const input.Archive,
    objects: std.ArrayList(Member) = .empty,
    names: image.NameMap(Slot) = .empty,
    groups: std.StringHashMapUnmanaged(void) = .empty,
    /// In the order they were pulled.
    selected: std.AutoArrayHashMapUnmanaged(Candidate, void) = .empty,
    imports: std.ArrayList(Cursor) = .empty,
    /// Room for the per-object tables of the inputs known up front, taken in turn.
    flags: []bool = &.{},
    cached: []?*const Value = &.{},

    fn take(s: *State, comptime T: type, pool: *[]T, n: usize) Allocator.Error![]T {
        if (pool.len < n) return s.a.alloc(T, n);
        defer pool.* = pool.*[n..];
        return pool.*[0..n];
    }

    fn def(s: *State, name: image.Name, value: Value, weak: bool) Error!?input.LinkIssue {
        const slot = try s.names.getOrPut(s.a, name);
        if (slot.found_existing and slot.value_ptr.* == .definition) {
            const old = slot.value_ptr.definition;
            if (!old.weak and !weak) return .{ .duplicate_symbol = name };
            if (weak) return null;
        }
        slot.value_ptr.* = .{ .definition = .{ .value = value, .weak = weak } };
        return null;
    }

    fn append(s: *State, obj: input.Object) Error!?input.LinkIssue {
        if (obj.refused) |name| return .{ .unsupported_relocation = name };
        const f = obj.fragment;
        if ((obj.sections.len != 0 and obj.sections.len != f.sections.len) or
            (obj.symbols.len != 0 and obj.symbols.len != f.symbols.len)) return error.InvalidImage;
        const discard_groups = try s.take(bool, &s.flags, obj.groups.len);
        for (obj.groups, discard_groups) |signature, *discard| discard.* = (try s.groups.getOrPut(s.a, signature)).found_existing;
        const discarded = try s.take(bool, &s.flags, f.sections.len);
        for (discarded, 0..) |*discard, si| {
            const group = obj.section(si).group;
            discard.* = if (group) |g| if (g < discard_groups.len) discard_groups[g] else return error.InvalidImage else false;
        }
        const fi = s.objects.items.len;
        const definitions = try s.take(?*const Value, &s.cached, f.symbols.len);
        @memset(definitions, null);
        try s.objects.append(s.a, .{ .object = obj, .discarded = discarded, .definitions = definitions });
        for (f.symbols, 0..) |sym, si| {
            const props = obj.symbol(si);
            const range = sym.range();
            if (range) |r| {
                if (r.section >= discarded.len) return error.InvalidImage;
                if (discarded[r.section]) continue;
                const section = f.sections[r.section];
                const size = std.math.add(usize, section.bytes.len, section.zero_fill) catch return error.InvalidImage;
                if (r.offset > size or r.size > size - r.offset or sym.storage != section.storage) return error.InvalidImage;
            }
            const name = symbolName(sym) orelse continue;
            if (name.spelling.len == 0) continue;
            const value: Value = switch (props.value) {
                .absolute => |v| .{ .absolute = v },
                .omitted => continue,
                .regular => if (range == null) continue else .{ .section = .{ .fragment = fi, .symbol = si } },
            };
            if (try s.def(s.policy.qualify(name), value, props.weak)) |issue| return issue;
        }
        for (f.fixups) |r| {
            if (r.section >= discarded.len or r.symbol >= f.symbols.len) return error.InvalidImage;
        }
        // Only archive extraction needs to know about imports before a live use.
        if (s.archives.len != 0) try s.imports.append(s.a, .{ .fragment = fi });
        return null;
    }

    fn extract(s: *State, candidate: Candidate) Error!?input.LinkIssue {
        if ((try s.selected.getOrPut(s.a, candidate)).found_existing) return null;
        const archive = s.archives[candidate.archive];
        return s.append(try archive.read(s.a, archive.bytes, candidate.member));
    }

    // Install an object's definitions first, then visit its undefined symbols
    // in symbol-table order. Resolve backward pulls depth-first before the next
    // import (and before discovering later archive members).
    fn resolveImports(s: *State) Error!?input.LinkIssue {
        while (s.imports.items.len != 0) {
            const cursor = &s.imports.items[s.imports.items.len - 1];
            const obj = s.objects.items[cursor.fragment].object;
            if (cursor.symbol == obj.fragment.symbols.len) {
                _ = s.imports.pop();
                continue;
            }
            const sym = obj.fragment.symbols[cursor.symbol];
            const prop = obj.symbol(cursor.symbol);
            cursor.symbol += 1;
            if (sym.linkage != .imported or prop.value != .regular or prop.weak) continue;
            const name = s.policy.qualify(sym.linkage.imported);
            const slot = try s.names.getOrPut(s.a, name);
            if (!slot.found_existing) slot.value_ptr.* = .needed;
            if (slot.value_ptr.* == .lazy) {
                const candidate = slot.value_ptr.lazy;
                slot.value_ptr.* = .needed;
                if (try s.extract(candidate)) |issue| return issue;
            }
        }
        return null;
    }
};

pub const Result = union(enum) { bound: Bound, issue: input.LinkIssue };

/// Caller owns the link arena and the borrowed object/archive bytes.
pub fn bind(a: Allocator, generated: []const image.Fragment, direct: []const input.Object, archives: []const input.Archive, policy: Policy) Error!Result {
    var state: State = .{ .a = a, .policy = policy, .archives = archives };
    try state.objects.ensureTotalCapacityPrecise(a, generated.len + direct.len);
    // Size the names once: each is a synthetic symbol, a name a generated fragment defines,
    // a direct object's symbol or an archive's index entry (an import names one of these,
    // or is undefined). Grown entry by entry, each table it outgrew would stay in `a`.
    var names: usize = policy.synthetic.len;
    for (generated) |f| for (f.symbols) |sym| switch (sym.linkage) {
        .global, .exported => names += 1,
        .local, .imported => {},
    };
    for (direct) |obj| names += obj.fragment.symbols.len;
    for (archives) |archive| names += archive.index.len;
    try state.names.ensureTotalCapacity(a, std.math.cast(u32, names) orelse return error.OutOfMemory);
    var flags: usize = 0;
    var symbols: usize = 0;
    for (generated) |f| {
        flags += f.sections.len;
        symbols += f.symbols.len;
    }
    for (direct) |obj| {
        flags += obj.groups.len + obj.fragment.sections.len;
        symbols += obj.fragment.symbols.len;
    }
    state.flags = try a.alloc(bool, flags);
    state.cached = try a.alloc(?*const Value, symbols);
    for (policy.synthetic) |symbol| {
        if (try state.def(symbol.name, symbol.value, false)) |issue| return .{ .issue = issue };
    }
    for (generated) |f| {
        if (try state.append(.{ .fragment = f })) |issue| return .{ .issue = issue };
        if (try state.resolveImports()) |issue| return .{ .issue = issue };
    }
    for (direct) |obj| {
        if (try state.append(obj)) |issue| return .{ .issue = issue };
        if (try state.resolveImports()) |issue| return .{ .issue = issue };
    }

    for (archives, 0..) |archive, ai| {
        var i: usize = 0;
        while (i < archive.index.len) {
            const member = archive.index[i].member;
            const candidate: Candidate = .{ .archive = ai, .member = member };
            while (i < archive.index.len and archive.index[i].member == member) {
                const name = archive.index[i].name;
                i += 1;
                const slot = try state.names.getOrPut(a, name);
                if (!slot.found_existing) {
                    slot.value_ptr.* = .{ .lazy = candidate };
                } else if (slot.value_ptr.* == .needed) {
                    if (try state.extract(candidate)) |issue| return .{ .issue = issue };
                    if (try state.resolveImports()) |issue| return .{ .issue = issue };
                    // The loaded object has published all its definitions.
                    while (i < archive.index.len and archive.index[i].member == member) : (i += 1) {}
                    break;
                }
            }
        }
    }
    // A missing strong symbol is only an error if its relocation survives GC.
    const bound: Bound = .{ .objects = state.objects.items, .names = state.names, .qualify = policy.qualify, .pulled = state.selected.keys() };
    if (@import("placement_receipt.zig").active) |rows| rows.bound(bound, generated.len, direct.len, archives.len);
    return .{ .bound = bound };
}

const code: image.Section = .{ .permissions = .code, .bytes = &.{ 0, 0, 0, 0 } };
fn named(comptime name: [:0]const u8) image.Symbol {
    return .{ .linkage = .{ .global = .{ .name = input.cName(name), .range = .{ .section = 0, .size = 0 } } } };
}
fn imported(comptime name: [:0]const u8) image.Symbol {
    return .{ .linkage = .{ .imported = input.cName(name) } };
}
fn fixup(si: usize) image.Fixup {
    return .{ .section = 0, .symbol = si, .offset = 0, .kind = @fromBackingInt(0) };
}

fn fixtureMember(_: Allocator, _: []const u8, member: usize) input.ReadError!input.Object {
    return switch (member) {
        17 => comptime .{ .fragment = .{ .sections = &.{code}, .symbols = &.{ named("one"), imported("two") }, .fixups = &.{fixup(1)} } },
        11 => comptime .{ .fragment = .{ .sections = &.{code}, .symbols = &.{named("two")} } },
        19 => comptime .{ .fragment = .{ .sections = &.{code}, .symbols = &.{ named("two"), named("choice") } } },
        else => error.InvalidObject, // No attempt to read on a merely weak reference.
    };
}

test "lazy archive closure follows backward references within and across archives, but never weak pulls" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const start: input.Object = .{
        .fragment = .{ .sections = &.{code}, .symbols = &.{ imported("one"), imported("optional") }, .fixups = &.{ fixup(0), fixup(1) } },
        .symbols = &.{ .{}, .{ .weak = true } },
    };
    const two: input.Archive.Entry = .{ .name = input.cName("two"), .member = 11 };
    const one: input.Archive.Entry = .{ .name = input.cName("one"), .member = 17 };
    const optional: input.Archive.Entry = .{ .name = input.cName("optional"), .member = 90 };
    const together: []const input.Archive = &.{.{ .bytes = &.{}, .index = &.{ two, one, optional }, .read = fixtureMember }};
    const separate: []const input.Archive = &.{
        .{ .bytes = &.{}, .index = &.{two}, .read = fixtureMember },
        .{ .bytes = &.{}, .index = &.{ one, optional }, .read = fixtureMember },
    };
    for ([_][]const input.Archive{ together, separate }) |archives| {
        const result = (try bind(arena.allocator(), &.{}, &.{start}, archives, .{})).bound;
        try t.expectEqual(3, result.objects.len);
        try t.expectEqual(Value{ .section = .{ .fragment = 1, .symbol = 0 } }, result.resolve(.{ .fragment = 0, .symbol = 0 }));
        try t.expectEqual(Value{ .section = .{ .fragment = 2, .symbol = 0 } }, result.resolve(.{ .fragment = 1, .symbol = 1 }));
        try t.expectEqual(Value.weak_zero, result.resolve(.{ .fragment = 0, .symbol = 1 }));
    }
}

test "a late archive pull can replace a weak definition before its first use" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const root: image.Fragment = .{ .sections = &.{code}, .symbols = &.{ imported("choice"), imported("one") }, .fixups = &.{ fixup(0), fixup(1) } };
    const weak: input.Object = .{
        .fragment = .{ .sections = &.{code}, .symbols = &.{named("choice")} },
        .symbols = &.{.{ .weak = true }},
    };
    // Only the last archive's "one" needs "two". The first provider wins;
    // only one of them brings in a strong "choice" with it.
    const plain: input.Archive = .{ .bytes = "", .read = fixtureMember, .index = &.{.{ .member = 11, .name = input.cName("two") }} };
    const overriding: input.Archive = .{ .bytes = "", .read = fixtureMember, .index = &.{
        .{ .member = 19, .name = input.cName("two") },
        .{ .member = 19, .name = input.cName("choice") },
    } };
    const last: input.Archive = .{ .bytes = "", .read = fixtureMember, .index = &.{.{ .member = 17, .name = input.cName("one") }} };
    for ([_]bool{ false, true }) |override| {
        const archives = if (override) &[_]input.Archive{ overriding, plain, last } else &[_]input.Archive{ plain, overriding, last };
        const result = (try bind(arena.allocator(), &.{root}, &.{weak}, archives, .{})).bound;
        try t.expectEqual(4, result.objects.len);
        const want: Value = .{ .section = if (override) .{ .fragment = 3, .symbol = 1 } else .{ .fragment = 1, .symbol = 0 } };
        for (0..2) |_| {
            try t.expectEqual(Value{ .section = .{ .fragment = 3, .symbol = 0 } }, result.resolve(.{ .fragment = 2, .symbol = 1 }));
            try t.expectEqual(want, result.resolve(.{ .fragment = 0, .symbol = 0 }));
            try t.expectEqual(want, result.resolve(.{ .fragment = 1, .symbol = 0 }));
        }
    }
}

test "strong overrides weak regardless of order, including a reference in the weak definition's object" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const f: image.Fragment = .{ .sections = &.{code}, .symbols = &.{named("both")} };
    const weak: input.Object = .{ .fragment = f, .symbols = &.{.{ .weak = true }} };
    const strong: input.Object = .{ .fragment = f };
    for ([_][2]input.Object{ .{ weak, strong }, .{ strong, weak } }, 0..) |objects, i| {
        const result = (try bind(arena.allocator(), &.{}, &objects, &.{}, .{})).bound;
        const want: Value = .{ .section = .{ .fragment = 1 - i, .symbol = 0 } };
        try t.expectEqual(want, result.resolve(.{ .fragment = 0, .symbol = 0 }));
        try t.expectEqual(want, result.resolve(.{ .fragment = 1, .symbol = 0 }));
    }
    const duplicate = (try bind(arena.allocator(), &.{}, &.{ strong, strong }, &.{}, .{})).issue;
    try t.expectEqualStrings("both", duplicate.duplicate_symbol.spelling);
}

test "first COMDAT wins as a unit; losing members neither define nor cause undefined references" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const winner: input.Object = .{
        .fragment = .{ .sections = &.{code}, .symbols = &.{named("grouped")} },
        .sections = &.{.{ .group = 0 }},
        .groups = &.{"same"},
    };
    const loser: input.Object = .{
        .fragment = .{ .sections = &.{ code, code }, .symbols = &.{ named("grouped"), imported("absent"), .{ .linkage = .{ .local = .{ .section = 1, .size = 0 } } } }, .fixups = &.{fixup(1)} },
        .sections = &.{ .{ .group = 0 }, .{ .group = 0 } },
        .groups = &.{"same"},
    };
    const result = (try bind(arena.allocator(), &.{}, &.{ winner, loser }, &.{}, .{})).bound;
    try t.expectEqualSlices(bool, &.{ true, true }, result.objects[1].discarded);
    try t.expectEqual(Value{ .section = .{ .fragment = 0, .symbol = 0 } }, result.resolve(.{ .fragment = 1, .symbol = 0 }));
    try t.expectEqual(Value.absent, result.resolve(.{ .fragment = 1, .symbol = 2 }));
    const only = (try bind(arena.allocator(), &.{}, &.{loser}, &.{}, .{})).bound;
    try t.expectEqualStrings("absent", only.resolve(.{ .fragment = 0, .symbol = 1 }).undefined_symbol.spelling);
}

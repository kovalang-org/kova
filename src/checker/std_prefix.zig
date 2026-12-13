//! Checked library rows before specialization, and the effects of demanding one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const checker = @import("../checker.zig");
const C = @import("../checked.zig");
const Header = @import("../c_header.zig").Header;
const tables = @import("tables.zig");
const Types = @import("types.zig").Types;

/// All function references (including generated slots and fact roots) are
/// signature IDs. Type IDs include the constructions made by the last body.
/// Keep stubs separate: even a pack hit needs the declaration, not its tree.
/// No slice of the prefix is growable by a consumer.
pub const Prefix = struct {
    units: []const checker.Unit,
    table: *const tables.Table,
    stubs: []const C.Function,
    templates: []const ?Template,

    pub fn install(p: Prefix, later: *checker.Unchecked, functions: []C.Function) !void {
        for (C.functionRows(functions)[0..p.stubs.len], p.stubs, p.templates, 0..) |*f, stub, *row, i| {
            f.* = stub;
            if (f.dispatch) f.body.locals = try later.arena.dupe(C.Local, stub.body.locals);
            if (row.*) |*t| {
                if (!later.skips_std or f.generic) later.bodies[i] = .{ .template = t };
            }
        }
    }
};

/// The body owns its locals, nested anonymous bodies and sealed facts. An
/// omitted default refers to the *same* expression in this tree, not another
/// copy of it (field_defaults.usesOf looks up the producing signature by ID).
pub const Template = struct {
    body: C.Body,
    calls: []const u32,
    generic_uses: []const checker.GenericUse,
    written_source: ?[]const u8,
    entries: []const Types.FnEntry,
    header: ?u32 = null, // file ordinal in the library, not the combined table
    names: []const Name = &.{},

    pub fn load(t: *const Template, later: *checker.Unchecked, f: *C.Function, i: u32) ![]const u32 {
        const ts = later.table.list;
        if (t.written_source) |text| if (@import("../result_hashes.zig").active) |dump| {
            dump.keys.?.body(i).includeWrittenSource(text);
        };
        if (t.header) |k| {
            const first = ts.files.len - later.table.prefix.?.list.files.len;
            const h = ts.files[first + k].c.?;
            for (t.names) |ref| try ts.useCName(h, ref.key(h), ref.declares);
        }
        for (t.entries) |entry| {
            for (ts.fn_entries.items) |existing| {
                if (std.mem.eql(u8, existing.symbol, entry.symbol)) break;
            } else try ts.fn_entries.append(ts.arena, entry);
        }
        // Specialization shares unchanged slices. ABI lowering writes locals
        // even when no substitution was necessary, including inside anons.
        f.body = try privateLocals(later.arena, t.body);
        return t.calls;
    }
};

fn privateLocals(a: Allocator, source: C.Body) !C.Body {
    var body = source;
    body.locals = try a.dupe(C.Local, source.locals);
    if (source.anons.len != 0) {
        const anons = try a.dupe(C.Anon, source.anons);
        for (anons) |*anon| anon.body = try privateLocals(a, anon.body);
        body.anons = anons;
    }
    return body;
}

/// The ordered table is the one read by StdC (including embedded tables).
/// Do not encode a pointer to a C prototype or re-parse its declaration.
const Name = struct {
    kind: enum { functions, constants, typedefs },
    index: u32,
    declares: bool,

    fn of(h: *const Header, name: []const u8, declares: bool) Name {
        inline for (comptime std.enums.values(@FieldType(Name, "kind"))) |k| {
            if (@field(h.table.?, @tagName(k)).getIndex(name)) |index|
                return .{ .kind = k, .index = @intCast(index), .declares = declares };
        }
        unreachable;
    }

    fn key(n: Name, h: *const Header) []const u8 {
        return switch (n.kind) {
            inline else => |k| @field(h.table.?, @tagName(k)).keys()[n.index],
        };
    }
};

/// Check through the same deferred source path as a miss, but with no pack,
/// consumer roots, result store or specialization. Start each body with empty
/// use lists so two users of one C name both carry its effect. Only types and
/// default bindings are published across bodies.
pub fn freeze(later: *checker.Unchecked, units: []const checker.Unit, functions: []C.Function) !?Prefix {
    const a = later.arena;
    const table = later.table;
    const ts = table.list;
    // The embedded library uses C from individual bodies. Do not attribute
    // a future declaration-level use to whichever body happens to go first.
    if (ts.fn_entries.items.len != 0) return null;
    for (ts.files) |file| if (file.c) |h| {
        if (h.used.count() != 0) return null;
    };
    const stubs = try a.dupe(C.Function, C.functionRows(functions));
    const rows = try a.alloc(?Template, stubs.len);
    @memset(rows, null);
    for (later.bodies, rows, 0..) |pending, *row, i| {
        const file = (pending orelse continue).source.file;
        const id: u32 = @intCast(i);
        const calls = try later.check(functions, id);
        if (later.erred[i]) return null;
        row.* = .{
            .body = C.functionRow(functions, i).body,
            .calls = calls,
            .generic_uses = later.generic_uses[i],
            .written_source = later.written_source,
            .entries = ts.fn_entries.items,
        };
        ts.fn_entries = .empty;
        if (file.c) |h| {
            // Local bridge ordinals aren't stable across consumers. If the
            // embedded library starts using one, keep it on the source path.
            if (h.pointer_calls.items.len != 0 or h.callbacks.items.len != 0 or h.macro_fields.items.len != 0) return null;
            const names = try a.alloc(Name, h.used.count());
            for (names, h.used.keys(), h.used.values()) |*n, key, declares| n.* = .of(h, key, declares);
            row.*.?.names = names;
            row.*.?.header = for (ts.files, 0..) |*f, k| {
                if (f == file) break @intCast(k);
            } else unreachable;
            h.used.clearRetainingCapacity();
        }
    }
    try @import("generics.zig").endlessCalls(a, table, functions, later.generic_uses, later.diags);
    if (later.diags.items.items.len != 0) return null;
    // The producer frees its resizable buffer on return. Keep the final
    // rows in the prefix arena, including all types referenced by templates.
    const frozen = try a.create(tables.Table);
    frozen.* = table.*;
    frozen.function_values = &.{};
    frozen.type_used = &.{};
    frozen.list = try a.create(Types);
    frozen.list.* = ts.*;
    frozen.list.list = .fromOwnedSlice(try a.dupe(@import("types.zig").TypeInfo, ts.typeSlice()));
    frozen.list.list_allocator = null;
    return .{ .table = frozen, .units = units, .stubs = stubs, .templates = rows };
}

/// Files importing the same module must still share one header, but only
/// within this check. Table contents are immutable; all use lists start empty.
pub fn privateFiles(a: Allocator, package: []const tables.FileScope, library: []const tables.FileScope) ![]const tables.FileScope {
    const files = try std.mem.concat(a, tables.FileScope, &.{ package, library });
    var headers: std.AutoHashMapUnmanaged(*Header, *Header) = .empty;
    for (files[package.len..]) |*file| {
        file.uses = null;
        const old = file.c orelse continue;
        const slot = try headers.getOrPut(a, old);
        if (!slot.found_existing) {
            slot.value_ptr.* = try a.create(Header);
            slot.value_ptr.*.* = old.fresh();
        }
        file.c = slot.value_ptr.*;
    }
    return files;
}

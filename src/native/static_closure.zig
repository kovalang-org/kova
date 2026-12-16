//! The runtime's part of a written executable, bound once per set of names: the start file
//! and the archive members a program pulls in, each cut to the sections a link of it can keep.
//!
//! Generated code meets the runtime only through names, as the file policy qualifies them:
//! the ones it imports and the C ones it defines (`main`, an `export fn`). They decide which
//! members bind (a member is pulled for a name some object needs and none defines) and which
//! of their sections any such link keeps (the roots are the start file's entry, the init and
//! fini arrays and the imported names, and generated code reaches the runtime through those
//! names alone). So `derive` binds a stand-in object that imports and defines exactly those
//! names, never the program: what it writes is a function of the `Interface` and the inputs'
//! bytes, which the caller's key names, and a link with the result binds, keeps and lays out
//! the same sections in the same order as one with the archives. A cache hit and a miss link
//! the same decoded bytes.
const std = @import("std");
const image = @import("../image/image.zig");
const input = @import("static_input.zig");
const binding = @import("static_bind.zig");
const layout = @import("static_layout.zig");
const link = @import("static_link.zig");
const target = @import("machine.zig");
const wire = @import("../image/wire.zig");
const macho_object = @import("macho_object.zig");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const magic = "KOVARTL\x02";

/// The names generated code binds the runtime by, qualified, sorted and each once.
pub const Interface = struct {
    imports: []const image.Name,
    defines: []const image.Name,

    // Only these scopes occur in the runtime inputs. A Kova name cannot pull a member
    // or satisfy its imports; leave both sides of such a binding to the final link.
    fn runtimeName(name: image.Name) bool {
        return std.mem.eql(u8, name.scope, "C") or std.mem.eql(u8, name.scope, macho_object.scope);
    }

    pub fn of(a: Allocator, machine: target.Machine, generated: []const image.Fragment) Allocator.Error!Interface {
        const qualify = machine.filePolicy().binding.qualify;
        // Enter definitions first, so the remaining names are distinct imports.
        var seen: image.NameMap(void) = .empty;
        var defines: std.ArrayList(image.Name) = .empty;
        var imports: std.ArrayList(image.Name) = .empty;
        for (generated) |f| for (f.symbols) |sym| switch (sym.linkage) {
            .global, .exported => |d| {
                const name = qualify(d.name);
                if (runtimeName(name) and !(try seen.getOrPut(a, name)).found_existing) try defines.append(a, name);
            },
            .local, .imported => {},
        };
        for (generated) |f| for (f.symbols) |sym| if (sym.linkage == .imported) {
            const name = qualify(sym.linkage.imported);
            if (runtimeName(name) and !(try seen.getOrPut(a, name)).found_existing) try imports.append(a, name);
        };
        std.mem.sort(image.Name, imports.items, {}, less);
        std.mem.sort(image.Name, defines.items, {}, less);
        return .{ .imports = imports.items, .defines = defines.items };
    }

    pub fn less(_: void, x: image.Name, y: image.Name) bool {
        return switch (std.mem.order(u8, x.scope, y.scope)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.order(u8, x.spelling, y.spelling) == .lt,
        };
    }

    /// Each list's length, then each name's scope and spelling, length-delimited.
    pub fn hash(i: Interface, key: anytype) void {
        for ([_][]const image.Name{ i.imports, i.defines }) |names| {
            var count: [8]u8 = undefined;
            std.mem.writeInt(u64, &count, names.len, .little);
            key.add(&count);
            for (names) |name| {
                key.add(name.scope);
                key.add(name.spelling);
            }
        }
    }
};

const stub_code: [8]u8 = @splat(0);

/// The runtime's objects for a program of `interface`, bound from `bundle`, encoded; null
/// where a link of the names alone fails (an undefined or duplicate name, a refused object),
/// which the caller links from the archives instead, to report as it would.
pub fn derive(a: Allocator, bundle: *const link.Bundle, interface: Interface) Allocator.Error!?[]const u8 {
    return deriveOrFail(a, bundle, interface) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn deriveOrFail(a: Allocator, bundle: *const link.Bundle, interface: Interface) !?[]const u8 {
    const objects = (try reduced(a, bundle, interface)) orelse return null;
    return try encodeObjects(a, objects[1..]);
}

pub fn encodeObjects(a: Allocator, objects: []const input.Object) ![]const u8 {
    var out: Writer.Allocating = .init(a);
    try out.writer.writeAll(magic);
    try wire.putCount(&out.writer, objects.len);
    for (objects) |object| {
        if (object.refused != null) return error.UnsupportedObject;
        try encode(&out.writer, object);
    }
    return out.written();
}

/// The stand-in followed by the runtime objects cut to the named roots. The installed
/// index keeps the stand-in while resolving the edges of all its roots together.
pub fn reduced(a: Allocator, bundle: *const link.Bundle, interface: Interface) !?[]const input.Object {
    const machine = bundle.machine;
    const defines = interface.defines.len;
    const symbols = try a.alloc(image.Symbol, defines + interface.imports.len);
    const fixups = try a.alloc(image.Fixup, interface.imports.len);
    for (symbols[0..defines], interface.defines) |*sym, name| sym.* = .{ .linkage = .{ .global = .{ .name = name, .range = .{ .section = 0, .size = 0 } } } };
    for (symbols[defines..], fixups, interface.imports, defines..) |*sym, *rel, name, si| {
        sym.* = .{ .linkage = .{ .imported = name } };
        rel.* = .{ .section = 0, .offset = 0, .symbol = si, .kind = machine.pointerFixup() };
    }
    // Kept whatever the entry reaches, so every imported name is a root.
    const stub: input.Object = .{
        .fragment = .{ .sections = &.{.{ .permissions = .code, .bytes = &stub_code }}, .symbols = symbols, .fixups = fixups },
        .sections = &.{.{ .retain = true }},
    };
    const objects = try a.alloc(input.Object, 1 + bundle.crt.len);
    objects[0] = stub;
    @memcpy(objects[1..], bundle.crt);
    const entry: image.Ref = if (bundle.crt.len != 0)
        .{ .fragment = 1, .symbol = link.start(bundle.crt[0]) orelse return null }
    else for (interface.defines, 0..) |name, i| {
        if (std.mem.eql(u8, name.scope, "C") and std.mem.eql(u8, name.spelling, "main")) break .{ .fragment = 0, .symbol = i };
    } else return null;
    const program: target.FileProgram = .{ .target = machine, .image = .{ .fragments = &.{}, .entry = entry }, .objects = objects, .archives = bundle.archives };
    const linked = switch (try layout.keep(a, program, @import("writer.zig").fileFormat(machine))) {
        .issue => return null,
        .linked => |l| l,
    };
    const bound = linked.bound;
    const qualify = bound.qualify;

    // How many of the runtime's objects define each name, as binding counts a definition.
    var definitions: image.NameMap(u32) = .empty;
    for (bound.objects[1..]) |m| for (m.object.fragment.symbols, 0..) |sym, si| {
        const name = definedName(m, sym, si) orelse continue;
        const slot = try definitions.getOrPut(a, qualify(name));
        slot.value_ptr.* = if (slot.found_existing) slot.value_ptr.* + 1 else 1;
    };

    const result = try a.alloc(input.Object, bound.objects.len);
    result[0] = stub;
    for (bound.objects[1..], linked.layout.placed[1..], result[1..]) |m, placed, *object| {
        object.* = try cut(a, m, placed, &definitions, qualify);
    }
    return result;
}

/// A name `sym` defines in the link, as binding installs it.
pub fn definedName(m: binding.Member, sym: image.Symbol, si: usize) ?image.Name {
    const name = switch (sym.linkage) {
        .global, .exported => |d| d.name,
        .imported => |n| n,
        .local => return null,
    };
    if (name.spelling.len == 0) return null;
    return switch (m.object.symbol(si).value) {
        .absolute => name,
        .omitted => null,
        .regular => if (sym.range()) |r| (if (m.discarded[r.section]) null else name) else null,
    };
}

/// `m` with the sections no link of its interface keeps left out, and what only they name:
/// their bytes, their fixups, and the symbols nothing kept names. A symbol another object
/// may name stays, so binding resolves every name as it does with the whole member: an
/// absolute, one a kept fixup names, and a definition in a dead section of a name another
/// object defines too (it may win, and then the other isn't the one a table of symbols
/// shows). The dead section such a symbol lies in stays as its shape: its place in a group,
/// its storage and size, no bytes.
fn cut(a: Allocator, m: binding.Member, placed: []const layout.Placed, definitions: *const image.NameMap(u32), qualify: *const fn (image.Name) image.Name) Allocator.Error!input.Object {
    const o = m.object;
    const f = o.fragment;
    const named = try a.alloc(bool, f.symbols.len);
    @memset(named, false);
    for (f.fixups) |rel| if (placed[rel.section].live) {
        named[rel.symbol] = true;
    };
    const shape = try a.alloc(bool, f.sections.len);
    @memset(shape, false);
    const symbol_index = try a.alloc(?usize, f.symbols.len);
    var symbols: usize = 0;
    for (f.symbols, symbol_index, named, 0..) |sym, *index, is_named, si| {
        const kept = if (sym.range()) |r| placed[r.section].live or is_named or contested: {
            const name = definedName(m, sym, si) orelse break :contested false;
            break :contested definitions.get(qualify(name)).? > 1;
        } else is_named or o.symbol(si).value == .absolute;
        index.* = if (kept) symbols else null;
        if (!kept) continue;
        symbols += 1;
        if (sym.range()) |r| if (!placed[r.section].live) {
            shape[r.section] = true;
        };
    }
    const section_index = try a.alloc(?usize, f.sections.len);
    var sections: usize = 0;
    for (placed, shape, section_index) |p, is_shape, *index| {
        index.* = if (p.live or is_shape) sections else null;
        if (index.* != null) sections += 1;
    }

    const out_sections = try a.alloc(image.Section, sections);
    const out_meta = try a.alloc(input.Section, if (o.sections.len == 0) 0 else sections);
    for (f.sections, placed, section_index, 0..) |s, p, index, si| {
        const i = index orelse continue;
        out_sections[i] = s;
        if (!p.live) {
            out_sections[i].bytes = &.{};
            out_sections[i].zero_fill = s.bytes.len + s.zero_fill;
        }
        if (out_meta.len != 0) out_meta[i] = o.sections[si];
    }
    const out_symbols = try a.alloc(image.Symbol, symbols);
    const out_props = try a.alloc(input.Symbol, if (o.symbols.len == 0) 0 else symbols);
    for (f.symbols, symbol_index, 0..) |sym, index, si| {
        const i = index orelse continue;
        out_symbols[i] = sym;
        switch (out_symbols[i].linkage) {
            .local => |*r| r.section = section_index[r.section].?,
            .global, .exported => |*d| d.range.section = section_index[d.range.section].?,
            .imported => {},
        }
        if (out_props.len != 0) out_props[i] = o.symbols[si];
    }
    var fixups: std.ArrayList(image.Fixup) = .empty;
    for (f.fixups) |rel| if (placed[rel.section].live) {
        var kept = rel;
        kept.section = section_index[rel.section].?;
        kept.symbol = symbol_index[rel.symbol].?;
        try fixups.append(a, kept);
    };
    return .{
        .fragment = .{ .sections = out_sections, .symbols = out_symbols, .fixups = fixups.items },
        .sections = out_meta,
        .symbols = out_props,
        .groups = o.groups,
    };
}

const none = std.math.maxInt(u32);

fn putOptional(w: *Writer, n: ?usize) !void {
    try w.writeInt(u32, if (n) |v| std.math.cast(u32, v) orelse return error.WriteFailed else none, .little);
}

fn encode(w: *Writer, o: input.Object) !void {
    std.debug.assert(o.refused == null); // binding refuses it
    try wire.writeFragment(w, o.fragment);
    try wire.putCount(w, o.sections.len);
    for (o.sections) |s| try writeSection(w, s);
    try wire.putCount(w, o.symbols.len);
    for (o.symbols) |s| try writeSymbol(w, s);
    try wire.putCount(w, o.groups.len);
    for (o.groups) |g| try wire.putBytes(w, g);
}

pub fn writeSection(w: *Writer, s: input.Section) !void {
    try putOptional(w, s.group);
    try w.writeByte(if (s.array) |array| 1 + @as(u8, @backingInt(array.kind)) else 0);
    try putOptional(w, if (s.array) |array| if (array.priority) |p| @as(usize, p) else null else null);
    try putOptional(w, s.string_unit);
    try w.writeByte(@as(u8, @intFromBool(s.thread_descriptors)) | @as(u8, @intFromBool(s.retain)) << 1);
}

pub fn writeSymbol(w: *Writer, s: input.Symbol) !void {
    try w.writeByte(@intFromBool(s.weak));
    try w.writeByte(if (s.debug) |d| 1 + @as(u8, @backingInt(d.kind)) else 0);
    if (s.debug) |d| try wire.putBytes(w, d.name[0 .. d.name.len + 1]);
    switch (s.value) {
        .regular => try w.writeByte(0),
        .absolute => |v| {
            try w.writeByte(1);
            try w.writeInt(u64, v, .little);
        },
        .omitted => try w.writeByte(2),
    }
}

/// The objects `derive` encoded, in binding order: on Linux musl's start file first. Their
/// tables are in `a`; their bytes and names borrow `data`.
pub fn decode(a: Allocator, data: []const u8) (Allocator.Error || wire.Invalid)![]const input.Object {
    var r: wire.Reader = .{ .rest = data };
    if (!std.mem.eql(u8, try r.take(magic.len), magic)) return error.NativeWire;
    const objects = try r.records(a, input.Object, try r.int(u32), 24);
    for (objects) |*o| {
        const fragment = try r.fragment(a);
        const sections = try r.records(a, input.Section, try r.int(u32), 14);
        if (sections.len != 0 and sections.len != fragment.sections.len) return error.NativeWire;
        for (sections) |*s| s.* = try readSection(&r);
        const symbols = try r.records(a, input.Symbol, try r.int(u32), 3);
        if (symbols.len != 0 and symbols.len != fragment.symbols.len) return error.NativeWire;
        for (symbols) |*s| s.* = try readSymbol(&r);
        const groups = try r.records(a, []const u8, try r.int(u32), 4);
        for (groups) |*g| g.* = try r.bytes();
        o.* = .{ .fragment = fragment, .sections = sections, .symbols = symbols, .groups = groups };
    }
    if (r.rest.len != 0) return error.NativeWire;
    return objects;
}

pub fn readSection(r: *wire.Reader) wire.Invalid!input.Section {
    const group = try optional(r);
    const array = try r.int(u8);
    const priority = try optional(r);
    const string_unit = try optional(r);
    const flags = try r.int(u8);
    if (flags > 3 or array > 2 or (array == 0 and priority != null)) return error.NativeWire;
    return .{
        .group = group,
        .array = if (array == 0) null else .{
            .kind = @fromBackingInt(@intCast(array - 1)),
            .priority = if (priority) |p| std.math.cast(u16, p) orelse return error.NativeWire else null,
        },
        .string_unit = string_unit,
        .thread_descriptors = flags & 1 != 0,
        .retain = flags & 2 != 0,
    };
}

pub fn readSymbol(r: *wire.Reader) wire.Invalid!input.Symbol {
    const weak = try r.int(u8);
    const debug = try r.int(u8);
    if (weak > 1 or debug > 4) return error.NativeWire;
    return .{
        .weak = weak == 1,
        .debug = if (debug == 0) null else .{ .kind = @fromBackingInt(@intCast(debug - 1)), .name = try r.z() },
        .value = switch (try r.int(u8)) {
            0 => .regular,
            1 => .{ .absolute = std.math.cast(usize, try r.int(u64)) orelse return error.NativeWire },
            2 => .omitted,
            else => return error.NativeWire,
        },
    };
}

fn optional(r: *wire.Reader) wire.Invalid!?usize {
    const n = try r.int(u32);
    return if (n == none) null else n;
}

test "the runtime interface counts qualified names once and excludes program bindings" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const runtime = @import("../image/symbols.zig").runtime;
    const boundary: image.Name = .init(macho_object.scope, "boundary");
    const interface = try Interface.of(arena.allocator(), .arm64_macos_system, &.{.{
        .sections = &.{.{ .permissions = .code, .bytes = "x" }},
        .symbols = &.{
            .{ .linkage = .{ .imported = boundary } },
            .{ .linkage = .{ .imported = runtime("kova_f") } },
            .{ .linkage = .{ .imported = input.cName("kova_f") } },
            .{ .linkage = .{ .imported = .init("app", "helper") } },
            .{ .linkage = .{ .imported = runtime("callback") } },
            .{ .linkage = .{ .exported = .{ .name = input.cName("callback"), .range = .{ .section = 0, .size = 1 } } } },
        },
    }});
    try std.testing.expectEqualDeep(@as([]const image.Name, &.{ input.cName("kova_f"), boundary }), interface.imports);
    try std.testing.expectEqualDeep(@as([]const image.Name, &.{input.cName("callback")}), interface.defines);
}

test "an object reads back as written, every field of its metadata included" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = input.cName("kova_f");
    const object: input.Object = .{
        .fragment = .{
            .sections = &.{
                .{ .permissions = .code, .alignment = .@"16", .bytes = "\xc3\x90" },
                .{ .permissions = .writable, .alignment = .@"8", .zero_fill = 8, .storage = .thread_local },
                .{ .permissions = .writable, .alignment = .@"8", .bytes = &(@as([8]u8, @splat(1))) },
            },
            .symbols = &.{
                .{ .linkage = .{ .imported = input.cName("") } },
                .{ .linkage = .{ .global = .{ .name = name, .range = .{ .section = 0, .size = 2 } } } },
                .{ .storage = .thread_local, .linkage = .{ .local = .{ .section = 1, .size = 8 } } },
                .{ .linkage = .{ .imported = input.cName("kova_g") } },
            },
            .fixups = &.{.{ .section = 2, .offset = 0, .symbol = 3, .kind = @fromBackingInt(1), .addend = -8 }},
        },
        .sections = &.{
            .{ .group = 0, .retain = true },
            .{ .string_unit = 1, .thread_descriptors = true },
            .{ .array = .{ .kind = .fini, .priority = 101 } },
        },
        .symbols = &.{
            .{ .value = .{ .absolute = 0 } },
            .{ .weak = true, .debug = .{ .name = "kova_f", .kind = .function } },
            .{ .debug = .{ .name = "local", .kind = .tls } },
            .{ .value = .omitted },
        },
        .groups = &.{"kova_f"},
    };
    var out: Writer.Allocating = .init(a);
    try out.writer.writeAll(magic);
    try wire.putCount(&out.writer, 2);
    try encode(&out.writer, object);
    try encode(&out.writer, .{ .fragment = object.fragment });
    const objects = try decode(a, out.written());
    try std.testing.expectEqual(2, objects.len);
    try std.testing.expectEqual(0, objects[1].sections.len);
    var again: Writer.Allocating = .init(a);
    try again.writer.writeAll(magic);
    try wire.putCount(&again.writer, objects.len);
    for (objects) |o| try encode(&again.writer, o);
    try std.testing.expectEqualSlices(u8, out.written(), again.written());
    try std.testing.expectEqualDeep(object.sections, objects[0].sections);
    try std.testing.expectEqualDeep(object.symbols, objects[0].symbols);
    for (0..out.written().len) |cut_at| try std.testing.expectError(error.NativeWire, decode(a, out.written()[0..cut_at]));
}

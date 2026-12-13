//! The static link specialized to the installed runtime's first archive member.
//! One bit per section, in link order. The program takes the union of its imports'
//! closures, then the ordinary file writer links just those records with its own code.
const std = @import("std");
const binding = @import("static_bind.zig");
const closure = @import("static_closure.zig");
const link = @import("static_link.zig");
const input = @import("static_input.zig");
const image = @import("image.zig");
const wire = @import("wire.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const magic = "KOVARIX\x02";
const support = @import("../precompiled.zig");

// The two Linux heaps pull many byte-identical objects, including the runtime
// itself. Share their encodings, never their binding order or section masks.
const Pool = struct {
    a: Allocator,
    offsets: std.StringHashMapUnmanaged(usize) = .empty,

    fn intern(pool: *Pool, w: *Io.Writer, obj: input.Object) !usize {
        var record: Io.Writer.Allocating = .init(pool.a);
        try writeObject(&record.writer, obj);
        const slot = try pool.offsets.getOrPut(pool.a, record.written());
        if (!slot.found_existing) {
            slot.value_ptr.* = w.end;
            try wire.putBytes(w, record.written());
        }
        return slot.value_ptr.*;
    }
};

pub fn make(a: Allocator, io: Io, bin: []const u8, machine: @import("machine.zig").Machine, mode: support.Runtime, backend: support.IoBackend, compiler: [32]u8) ![]const u8 {
    var pool: Pool = .{ .a = a };
    var out: Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll(magic);
    try w.writeAll(&compiler);
    const header = w.end;
    try w.splatByteAll(0, 8); // file size, checking heap offset (zero on macOS)
    for ([_]bool{ false, true }) |checked| {
        if (checked and machine.target.os == .macos) break;
        if (checked) patch(w, header + 4, w.end);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const tmp = arena.allocator();
        const bundle = try link.Bundle.load(tmp, io, bin, machine, mode, backend, checked, .copy);
        const paths = link.inputs(machine, mode, backend, checked);
        try writeHeap(tmp, io, bin, &bundle, paths.slice(), &pool, w);
    }
    patch(w, header, w.end);
    return out.written();
}

// A program importing any of the first member's definitions pulls it before any other
// archive member. At that point every one of its other definitions has been published,
// and every strong import of the member is already needed. Asking for any subset of
// those names up front therefore changes neither the objects extracted nor their order.
// An additional C definition or a pull from another archive (such as std's C) can
// change the binding: leave those interfaces to the general path.
fn writeHeap(a: Allocator, io: Io, bin: []const u8, bundle: *const link.Bundle, paths: []const []const u8, pool: *Pool, w: *Io.Writer) !void {
    const archive = bundle.archives[0];
    const first = archive.index[0].member;
    const runtime = try archive.read(a, archive.bytes, first);
    var names: image.NameMap(bool) = .empty;
    for (archive.index) |entry| {
        if (entry.member != first) break;
        try names.put(a, entry.name, true);
    }
    for (runtime.fragment.symbols, 0..) |sym, i| {
        if (sym.linkage != .imported or runtime.symbol(i).weak or runtime.symbol(i).value != .regular) continue;
        const name = sym.linkage.imported;
        if (name.spelling.len != 0 and !names.contains(name)) try names.put(a, name, false);
    }
    const policy = bundle.machine.filePolicy().binding;
    for (policy.synthetic) |s| try names.put(a, s.name, false);
    // Generated code can call these directly even when Clang emitted only a
    // checked variant in the runtime. A libSystem import pulls no member.
    for ([_][:0]const u8{ "memmove", "memset", "memcmp" }) |spelling| {
        const name = input.cName(spelling);
        if (!policy.importable(name) or names.contains(name)) continue;
        if (!inArchives(bundle.archives, name)) try names.put(a, name, false);
    }
    const imports = try a.alloc(image.Name, names.count());
    var it = names.keyIterator();
    for (imports) |*name| name.* = it.next().?.*;
    std.mem.sort(image.Name, imports, {}, closure.Interface.less);
    const interface: closure.Interface = .{ .defines = &.{input.cName("main")}, .imports = imports };
    const objects = try closure.reduced(a, bundle, interface) orelse return error.InvalidRuntime;
    const bound = switch (try binding.bind(a, &.{}, objects, &.{}, policy)) {
        .bound => |b| b,
        .issue => return error.InvalidRuntime,
    };
    const graph = try Graph.init(a, bound);
    // The capability to pull the first member must not depend on a name from
    // another member or one already supplied by the start file.
    for (imports, 1..) |name, i| if (names.get(name).?) {
        const def = bound.resolve(.{ .fragment = 0, .symbol = i });
        if (def != .section or def.section.fragment != 1 + bundle.crt.len) return error.InvalidRuntime;
    };
    for (paths) |path| {
        try wire.putBytes(w, path);
        try w.writeInt(u64, (try Io.Dir.cwd().statFile(io, try std.fs.path.join(a, &.{ bin, path }), .{})).size, .little);
    }
    try wire.putCount(w, graph.edges.len);
    try graph.writeMask(w, 0);
    try wire.putCount(w, imports.len);
    const offsets = w.end;
    try w.splatByteAll(0, 4 * (imports.len + 1));
    for (imports, 0..) |name, i| {
        patch(w, offsets + 4 * i, w.end);
        try wire.putBytes(w, name.scope);
        try wire.putBytes(w, name.spelling[0 .. name.spelling.len + 1]);
        try w.writeByte(@intFromBool(names.get(name).?));
        try graph.writeMask(w, graph.destination(0, i + 1) orelse 0);
    }
    patch(w, offsets + 4 * imports.len, w.end);
    try wire.putCount(w, objects.len - 1);
    const order = w.end;
    try w.splatByteAll(0, 4 * (objects.len - 1));
    for (objects[1..], 0..) |obj, i| patch(w, order + 4 * i, try pool.intern(w, obj));
}

fn inArchives(archives: []const input.Archive, name: image.Name) bool {
    for (archives) |lib| for (lib.index) |entry| {
        if ((image.NameContext{}).eql(entry.name, name)) return true;
    };
    return false;
}

// Node zero (the stand-in) reaches the unconditional roots. Keep groups and
// multiply-defined names intact; the final link still does group selection, weak
// binding, GC and string merging, just as it does on an ordinary closure hit.
const Graph = struct {
    bound: binding.Bound,
    base: []usize,
    edges: []std.ArrayList(usize),
    queue: []usize,
    mask: []u8,

    fn init(a: Allocator, bound: binding.Bound) !Graph {
        const base = try a.alloc(usize, bound.objects.len);
        var count: usize = 0;
        for (bound.objects, base) |m, *start| {
            start.* = count;
            count += m.object.fragment.sections.len;
        }
        const g: Graph = .{ .bound = bound, .base = base, .edges = try a.alloc(std.ArrayList(usize), count), .queue = try a.alloc(usize, count), .mask = try a.alloc(u8, (count + 7) / 8) };
        @memset(g.edges, .empty);
        var definitions: image.NameMap(usize) = .empty;
        for (bound.objects[1..], 1..) |m, fi| {
            const o = m.object;
            if (link.start(o)) |si| try g.edges[0].append(a, g.destination(fi, si).?);
            for (o.sections, 0..) |s, i| if (s.retain or s.array != null or s.group != null) {
                try g.edges[0].append(a, base[fi] + i);
            };
            for (o.fragment.symbols, 0..) |sym, si| {
                const name = closure.definedName(m, sym, si) orelse continue;
                const section = if (sym.range()) |range| base[fi] + range.section else 0;
                if (try definitions.fetchPut(a, bound.qualify(name), section)) |prev| try g.edges[0].appendSlice(a, &.{ prev.value, section });
            }
            for (o.fragment.fixups) |rel| {
                const edges = &g.edges[base[fi] + rel.section];
                // Keep the referenced symbol itself as well as its winning definition.
                if (o.fragment.symbols[rel.symbol].range()) |range| try edges.append(a, base[fi] + range.section);
                if (g.destination(fi, rel.symbol)) |to| try edges.append(a, to);
            }
        }
        return g;
    }

    fn destination(g: Graph, fi: usize, si: usize) ?usize {
        const value = g.bound.resolve(.{ .fragment = fi, .symbol = si });
        if (value != .section) return null;
        const ref = value.section;
        return g.base[ref.fragment] + g.bound.objects[ref.fragment].object.fragment.symbols[ref.symbol].range().?.section;
    }

    fn writeMask(g: Graph, w: *Io.Writer, root: usize) !void {
        @memset(g.mask, 0);
        g.queue[0] = root;
        var len: usize = 1;
        var i: usize = 0;
        g.mask[root / 8] |= bit(root);
        while (i < len) : (i += 1) for (g.edges[g.queue[i]].items) |to| {
            if (g.mask[to / 8] & bit(to) != 0) continue;
            g.mask[to / 8] |= bit(to);
            g.queue[len] = to;
            len += 1;
        };
        try w.writeAll(g.mask);
    }
};

fn bit(n: usize) u8 {
    return @as(u8, 1) << @truncate(n);
}

fn patch(w: *Io.Writer, at: usize, value: usize) void {
    std.mem.writeInt(u32, w.buffered()[at..][0..4], @intCast(value), .little);
}

// Length-delimit the records a link can skip. Group consecutive fixups of the same
// section, preserving even a reader's non-section order. Imports and absolutes have
// no section and stay in every slice.
fn writeObject(w: *Io.Writer, o: input.Object) !void {
    const f = o.fragment;
    try wire.putCount(w, o.groups.len);
    for (o.groups) |group| try wire.putBytes(w, group);
    try wire.putCount(w, f.sections.len);
    for (f.sections, 0..) |s, i| {
        const at = w.end;
        try wire.putCount(w, 0);
        try wire.writeSection(w, s);
        try closure.writeSection(w, o.section(i));
        patch(w, at, w.end - at - 4);
    }
    try wire.putCount(w, f.symbols.len);
    for (f.symbols, 0..) |s, i| {
        try wire.putCount(w, if (s.range()) |r| r.section else absent);
        const at = w.end;
        try wire.putCount(w, 0);
        try wire.writeSymbol(w, s);
        try closure.writeSymbol(w, o.symbol(i));
        patch(w, at, w.end - at - 4);
    }
    try wire.putCount(w, f.fixups.len);
    var i: usize = 0;
    while (i < f.fixups.len) {
        const start = i;
        const section = f.fixups[i].section;
        while (i < f.fixups.len and f.fixups[i].section == section) i += 1;
        try wire.putCount(w, section);
        try wire.putCount(w, i - start);
        for (f.fixups[start..i]) |rel| try wire.writeFixup(w, rel);
    }
}

const absent = std.math.maxInt(u32);

/// Section contents and names borrow the mapping until the file writer finishes.
pub const Loaded = struct {
    mapping: Io.File.MemoryMap,
    objects: []const input.Object,
};

pub fn load(a: Allocator, io: Io, bin: []const u8, path: []const u8, paths: []const []const u8, checked: bool, compiler: [32]u8, interface: closure.Interface) !Loaded {
    if (interface.defines.len != 1 or !(image.NameContext{}).eql(interface.defines[0], input.cName("main"))) return error.IndexMiss;
    const cwd = Io.Dir.cwd();
    const file = try cwd.openFile(io, try std.fs.path.join(a, &.{ bin, path }), .{});
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size == 0 or stat.size > wire.max_size) return error.IndexMiss;
    var mapping = try file.createMemoryMap(io, .{ .len = stat.size, .protection = .{ .read = true }, .populate = false });
    errdefer mapping.destroy(io);
    const bytes = mapping.memory;
    var r: wire.Reader = .{ .rest = bytes };
    if (!std.mem.eql(u8, try r.take(magic.len), magic) or !std.mem.eql(u8, try r.take(compiler.len), &compiler)) return error.IndexMiss;
    if (try r.int(u32) != bytes.len) return error.IndexMiss;
    const second = try r.int(u32);
    if (second > bytes.len) return error.IndexMiss;
    if (checked and second != 0) r.rest = bytes[second..];
    // InstallFile preserves a cached input's mtime on replacement. Also check
    // the inode change time against the index installed after these inputs.
    for (paths) |installed| {
        if (!std.mem.eql(u8, try r.bytes(), installed)) return error.IndexMiss;
        const s = try cwd.statFile(io, try std.fs.path.join(a, &.{ bin, installed }), .{});
        if (s.size != try r.int(u64) or s.mtime.nanoseconds > stat.mtime.nanoseconds or s.ctime.nanoseconds > stat.ctime.nanoseconds) return error.IndexMiss;
    }
    const objects = try select(a, &r, bytes, interface.imports) orelse return error.IndexMiss;
    return .{ .mapping = mapping, .objects = objects };
}

fn select(a: Allocator, r: *wire.Reader, bytes: []const u8, imports: []const image.Name) !?[]const input.Object {
    const count: usize = try r.int(u32);
    const mask = try a.dupe(u8, try r.take((count + 7) / 8));
    const n: usize = try r.int(u32);
    const offsets = try r.take(4 * n);
    var pulls = false;
    for (imports) |name| {
        var lo: usize = 0;
        var hi = n;
        while (lo < hi) {
            const i = lo + (hi - lo) / 2;
            const at = std.mem.readInt(u32, offsets[4 * i ..][0..4], .little);
            if (at >= bytes.len) return error.NativeWire;
            var entry: wire.Reader = .{ .rest = bytes[at..] };
            const key = try entry.name();
            if (closure.Interface.less({}, key, name)) {
                lo = i + 1;
            } else if (closure.Interface.less({}, name, key)) {
                hi = i;
            } else {
                const root = try entry.int(u8);
                pulls = pulls or root != 0;
                for (mask, try entry.take(mask.len)) |*set, bits| set.* |= bits;
                break;
            }
        } else return null;
    }
    if (!pulls) return null;
    const start = try r.int(u32);
    if (start > bytes.len) return error.NativeWire;
    r.rest = bytes[start..];
    var base: usize = 1;
    const objects = try r.records(a, input.Object, try r.int(u32), 4);
    var order: wire.Reader = .{ .rest = try r.take(4 * objects.len) };
    for (objects) |*object| {
        const at = try order.int(u32);
        if (at >= bytes.len) return error.NativeWire;
        r.rest = bytes[at..];
        r.rest = try r.bytes();
        object.* = try readObject(a, r, mask, &base);
        if (r.rest.len != 0) return error.NativeWire;
    }
    if (base != count) return error.NativeWire;
    return objects;
}

fn readObject(a: Allocator, r: *wire.Reader, mask: []const u8, base: *usize) !input.Object {
    const groups = try r.records(a, []const u8, try r.int(u32), 4);
    for (groups) |*g| g.* = try r.bytes();
    const ns = try r.int(u32);
    if (base.* + ns > mask.len * 8) return error.NativeWire;
    const section_map = try r.records(a, u32, ns, 4);
    var kept: u32 = 0;
    for (section_map, base.*..) |*index, i| {
        index.* = absent;
        if (mask[i / 8] & bit(i) == 0) continue;
        index.* = kept;
        kept += 1;
    }
    base.* += ns;
    const sections = try r.records(a, image.Section, kept, 16);
    const meta = try r.records(a, input.Section, kept, 14);
    for (section_map) |i| {
        var record: wire.Reader = .{ .rest = try r.bytes() };
        if (i == absent) continue;
        sections[i] = try record.readSection();
        meta[i] = try closure.readSection(&record);
    }
    const ny = try r.int(u32);
    const symbol_map = try r.records(a, u32, ny, 8);
    const symbols = try r.records(a, image.Symbol, ny, 11);
    const props = try r.records(a, input.Symbol, ny, 3);
    var y: u32 = 0;
    for (symbol_map) |*index| {
        const section = try r.int(u32);
        var record: wire.Reader = .{ .rest = try r.bytes() };
        index.* = absent;
        if (section != absent) {
            if (section >= ns) return error.NativeWire;
            if (section_map[section] == absent) continue;
        }
        index.* = y;
        symbols[y] = try record.readSymbol();
        props[y] = try closure.readSymbol(&record);
        if (section != absent) switch (symbols[y].linkage) {
            .local => |*range| range.section = section_map[section],
            .global, .exported => |*d| d.range.section = section_map[section],
            .imported => return error.NativeWire,
        };
        y += 1;
    }
    var left: usize = try r.int(u32);
    const fixups = try r.records(a, image.Fixup, left, wire.fixup_size);
    var f: usize = 0;
    while (left != 0) {
        const section = try r.int(u32);
        const len: usize = try r.int(u32);
        if (len == 0 or len > left or section >= ns) return error.NativeWire;
        left -= len;
        if (section_map[section] == absent) {
            _ = try r.take(wire.fixup_size * len);
            continue;
        }
        for (fixups[f..][0..len]) |*rel| {
            rel.* = try r.readFixup();
            rel.section = section_map[section];
            if (rel.symbol >= ny or symbol_map[rel.symbol] == absent) return error.NativeWire;
            rel.symbol = symbol_map[rel.symbol];
        }
        f += len;
    }
    return .{ .fragment = .{ .sections = sections, .symbols = symbols[0..y], .fixups = fixups[0..f] }, .sections = meta, .symbols = props[0..y], .groups = groups };
}

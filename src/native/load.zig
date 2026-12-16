//! In-memory layout and binding. The platform owns mappings and publication, given
//! the regions' layout when it maps them (code first, then constants, then data);
//! the selected target owns the interpretation of a relocation kind and the
//! trampolines, after the image's code, through which a short fixup reaches a
//! provider's code wherever it was loaded.
const std = @import("std");
const image = @import("../image/image.zig");
const Error = image.Error;
const Allocator = std.mem.Allocator;

pub const Span = struct { offset: usize = 0, size: usize = 0 };
pub const Regions = std.EnumArray(image.Permissions, Span);

pub fn Published(comptime Mapping: type) type {
    return struct {
        mapping: Mapping,
        entry_offset: usize,
        regions: Regions,
        /// The development PC table's rows, together in code order (`runtime/core/trace.h`).
        pc_table: Span = .{},
        /// The offset of each of `load`'s `roots`, as of the entry.
        root_offsets: []const usize = &.{},

        pub fn close(p: @This()) void {
            p.mapping.close();
        }
    };
}

fn add(x: usize, y: usize) Error!usize {
    return std.math.add(usize, x, y) catch error.Unsupported;
}

fn alignUp(n: usize, alignment: usize) Error!usize {
    return (try add(n, alignment - 1)) & ~(alignment - 1);
}

fn definition(f: image.Fragment, sym: image.Symbol) Error!image.Range {
    const range = sym.range() orelse return error.Unsupported;
    if (range.section >= f.sections.len) return error.Unsupported;
    const s = f.sections[range.section];
    if (sym.storage != s.storage or try add(range.offset, range.size) > try add(s.bytes.len, s.zero_fill)) return error.Unsupported;
    return range;
}

/// The trampoline an external import's fixup of `kind` binds to, if it goes through one.
fn trampolineOf(relocator: image.Relocator, trampolines: image.NameMap(usize), sym: image.Symbol, kind: image.Kind) ?usize {
    const t = relocator.trampoline orelse return null;
    if (sym.storage != .ordinary or !t.through(kind)) return null;
    return trampolines.get(sym.linkage.imported);
}

/// The sections of one permission (the PC table's rows alone if `table`) in the order and at
/// the offsets `load` places them, from `end`, which ends past the last one placed. The code
/// comes first, from offset 0, so a crash note names a code address of the image by this
/// alone (`host/crash_note.zig`).
pub const Placement = struct {
    fragments: []const image.Fragment,
    permissions: image.Permissions,
    table: bool = false,
    end: usize = 0,
    fragment: usize = 0,
    section: usize = 0,

    pub const Placed = struct { fragment: usize, section: usize, offset: usize, size: usize };

    pub fn next(p: *Placement) Error!?Placed {
        while (p.fragment < p.fragments.len) : ({
            p.fragment += 1;
            p.section = 0;
        }) {
            const sections = p.fragments[p.fragment].sections;
            while (p.section < sections.len) {
                const s = sections[p.section];
                p.section += 1;
                if (s.permissions != p.permissions or s.pc_table != p.table) continue;
                const offset = try alignUp(p.end, s.alignment.toByteUnits());
                const size = try add(s.bytes.len, s.zero_fill);
                p.end = try add(offset, size);
                return .{ .fragment = p.fragment, .section = p.section - 1, .offset = offset, .size = size };
            }
        }
        return null;
    }
};

/// The offset of `root`'s definition, which must be in code, given each section's `offsets`.
fn codeOffset(fragments: []const image.Fragment, offsets: []const []const usize, root: image.Ref) Error!usize {
    if (root.fragment >= fragments.len) return error.Unsupported;
    const f = fragments[root.fragment];
    if (root.symbol >= f.symbols.len) return error.Unsupported;
    const at = try definition(f, f.symbols[root.symbol]);
    const section = f.sections[at.section];
    if (section.permissions != .code or at.offset >= section.bytes.len) return error.Unsupported;
    return offsets[root.fragment][at.section] + at.offset;
}

/// `roots`: functions of `input` besides its entry whose offsets are wanted, each checked
/// as the entry is (`Published.root_offsets`): the tests a helper forks (`wire.Tests`).
pub fn load(comptime Mapping: type, a: Allocator, input: image.Image, resolver: image.Resolver, relocator: image.Relocator, roots: []const image.Ref, receipt: ?*std.Io.Writer) Error!Published(Mapping) {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const work = scratch.allocator();
    const offsets = try work.alloc([]usize, input.fragments.len);
    var names: image.NameMap(image.Ref) = .empty;
    var alignment = Mapping.pageSize();
    for (input.fragments, offsets, 0..) |f, *os, fi| {
        os.* = try work.alloc(usize, f.sections.len);
        for (f.sections) |s| {
            // Hosted TLS comes from imports, not an image TLS template yet.
            if (s.storage != .ordinary) return error.Unsupported;
            alignment = @max(alignment, s.alignment.toByteUnits());
        }
        for (f.symbols, 0..) |sym, si| {
            if (sym.linkage == .imported) continue;
            _ = try definition(f, sym);
            const name = switch (sym.linkage) {
                .imported => unreachable,
                .local => continue,
                .global, .exported => |d| d.name,
            };
            const gop = try names.getOrPut(work, name);
            if (gop.found_existing) return error.Unsupported;
            gop.value_ptr.* = .{ .fragment = fi, .symbol = si };
        }
    }

    // One trampoline per external definition a fixup reaches through one, numbered in
    // order of first use; they follow the image's code.
    var trampolines: image.NameMap(usize) = .empty;
    if (relocator.trampoline) |t| for (input.fragments) |f| for (f.fixups) |rel| {
        if (rel.symbol >= f.symbols.len) return error.Unsupported;
        const sym = f.symbols[rel.symbol];
        if (sym.linkage != .imported or sym.storage != .ordinary or !t.through(rel.kind) or names.contains(sym.linkage.imported)) continue;
        const gop = try trampolines.getOrPut(work, sym.linkage.imported);
        if (!gop.found_existing) gop.value_ptr.* = trampolines.count() - 1;
    };
    var trampoline_offset: usize = 0;

    var regions = Regions.initFill(.{});
    var size: usize = 0;
    var pc_table: Span = .{};
    // Sections with the same permissions can share pages, regardless of source fragment.
    // The PC table's rows follow the rest, one after another, in their code's order.
    for (std.enums.values(image.Permissions)) |perm| {
        const start = size;
        for ([_]bool{ false, true }) |table| {
            if (table and perm != .read_only) continue;
            if (table) {
                size = try alignUp(size, 4);
                pc_table.offset = size;
            }
            var each: Placement = .{ .fragments = input.fragments, .permissions = perm, .table = table, .end = size };
            while (try each.next()) |p| {
                const s = input.fragments[p.fragment].sections[p.section];
                if (table and (s.permissions != .read_only or s.alignment.toByteUnits() != 4 or s.bytes.len != 16)) return error.Unsupported;
                offsets[p.fragment][p.section] = p.offset;
            }
            size = each.end;
            if (table and size != pc_table.offset) pc_table.size = size - pc_table.offset;
        }
        if (perm == .code and trampolines.count() != 0) {
            const t = relocator.trampoline.?;
            size = try alignUp(size, t.size);
            trampoline_offset = size;
            size = try add(size, std.math.mul(usize, trampolines.count(), t.size) catch return error.Unsupported);
        }
        size = try alignUp(size, Mapping.pageSize());
        regions.set(perm, .{ .offset = start, .size = size - start });
    }
    const map = try Mapping.open(size, alignment, regions);
    errdefer map.close();
    const base = @intFromPtr(map.bytes.ptr);
    var each = trampolines.iterator();
    while (each.next()) |e| {
        const t = relocator.trampoline.?;
        const target = try resolver.lookup(resolver.context, e.key_ptr.*, .ordinary);
        if (target != .ordinary) return error.Unsupported;
        t.write(map.bytes[trampoline_offset + e.value_ptr.* * t.size ..][0..t.size], target.ordinary);
    }
    for (input.fragments, offsets, 0..) |f, os, fi| {
        for (f.sections, os) |s, off| @memcpy(map.bytes[off..][0..s.bytes.len], s.bytes);
        for (f.fixups) |rel| {
            if (rel.section >= f.sections.len or rel.symbol >= f.symbols.len) return error.Unsupported;
            const s = f.sections[rel.section];
            const length = s.bytes.len + s.zero_fill;
            if (rel.offset >= length) return error.Unsupported;
            const sym = f.symbols[rel.symbol];
            const ref: ?image.Ref = switch (sym.linkage) {
                .imported => |name| names.get(name),
                else => .{ .fragment = fi, .symbol = rel.symbol },
            };
            const binding: image.Binding = if (ref) |r| blk: {
                const owner = input.fragments[r.fragment];
                const bound = owner.symbols[r.symbol];
                if (bound.storage != sym.storage) return error.Unsupported;
                const d = bound.range().?;
                break :blk .{ .ordinary = base + offsets[r.fragment][d.section] + d.offset };
            } else if (trampolineOf(relocator, trampolines, sym, rel.kind)) |i| blk: {
                // An offset from a function's trampoline is no place in the function.
                if (rel.addend != 0) return error.Unsupported;
                break :blk .{ .ordinary = base + trampoline_offset + i * relocator.trampoline.?.size };
            } else try resolver.lookup(resolver.context, sym.linkage.imported, sym.storage);
            if (std.meta.activeTag(binding) != sym.storage) return error.Unsupported;
            const at = os[rel.section] + rel.offset;
            try relocator.apply(map.bytes[at..][0 .. length - rel.offset], base + at, binding, rel.addend, rel.kind);
        }
    }
    const entry_offset = try codeOffset(input.fragments, offsets, input.entry);
    const root_offsets = try a.alloc(usize, roots.len);
    errdefer a.free(root_offsets);
    for (roots, root_offsets) |root, *at| at.* = try codeOffset(input.fragments, offsets, root);
    try map.publish(regions);
    const published: Published(Mapping) = .{ .mapping = map, .regions = regions, .pc_table = pc_table, .root_offsets = root_offsets, .entry_offset = entry_offset };
    if (receipt) |out| writePlacement(out, work, input, offsets, published, trampolines, trampoline_offset, if (relocator.trampoline) |t| t.size else 0) catch {};
    return published;
}

// Use the offsets that actually bound the mapping, not a second layout walk.
// The fragment digest identifies the unrelocated shipment, including unnamed fragments.
noinline fn writePlacement(out: *std.Io.Writer, a: Allocator, input: image.Image, offsets: []const []const usize, published: anytype, trampolines: image.NameMap(usize), trampoline_offset: usize, trampoline_size: usize) !void {
    const wire = @import("../image/wire.zig");
    try out.writeAll("placement\t1\n");
    try out.print("entry\t{d}\n", .{published.entry_offset});
    for (published.root_offsets, 0..) |offset, i| try out.print("root\t{d}\t{d}\n", .{ i, offset });
    for (std.enums.values(image.Permissions)) |perm| {
        const span = published.regions.get(perm);
        try out.print("region\t{t}\t{d}\t{d}\n", .{ perm, span.offset, span.size });
    }
    try out.print("pc-table\t{d}\t{d}\n", .{ published.pc_table.offset, published.pc_table.size });
    for (input.fragments, offsets, 0..) |frag, os, fi| {
        var hasher: std.Io.Writer.Hashing(std.crypto.hash.Blake3) = .init(&.{});
        try wire.writeFragment(&hasher.writer, frag);
        var digest: [16]u8 = undefined;
        hasher.hasher.final(&digest);
        try out.print("fragment\t{d}\t{x}\n", .{ fi, &digest });
        for (frag.sections, os, 0..) |section, offset, si| {
            try out.print("section\t{d}\t{d}\t{t}\t{d}\t{d}\t{d}\n", .{ fi, si, section.permissions, offset, section.bytes.len, section.zero_fill });
        }
    }
    const ordered = try a.alloc(image.Name, trampolines.count());
    var each = trampolines.iterator();
    while (each.next()) |e| ordered[e.value_ptr.*] = e.key_ptr.*;
    for (ordered, 0..) |name, i| {
        try out.print("trampoline\t{d}\t{d}\t", .{ trampoline_offset + i * trampoline_size, trampoline_size });
        try std.json.Stringify.value(.{ name.scope, name.spelling }, .{}, out);
        try out.writeByte('\n');
    }
    try out.writeAll("complete\n");
}

test "arm64 fixups reach an external function through one trampoline after the code" {
    const arm64 = @import("arm64/relocate.zig");
    const K = arm64.Kind;
    // Memory from the page allocator; on an arm64 machine (`zig test src/native/load.zig
    // -target aarch64-linux-musl --test-cmd qemu-aarch64-static --test-cmd-bin` elsewhere)
    // the code is also published and called.
    const Mapping = struct {
        bytes: []align(std.heap.page_size_min) u8,

        fn pageSize() usize {
            return std.heap.page_size_min;
        }
        fn open(size: usize, _: usize, _: Regions) Error!@This() {
            const bytes = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), size);
            @memset(bytes, 0);
            return .{ .bytes = bytes };
        }
        fn publish(_: @This(), _: Regions) Error!void {}
        fn close(m: @This()) void {
            // Not `free`, which fills the bytes first: the code may be read-only by now.
            std.heap.page_allocator.rawFree(m.bytes, .fromByteUnits(std.heap.page_size_min), @returnAddress());
        }
    };
    const Far = struct {
        fn plus(x: u64) callconv(.c) u64 {
            return x + 0x1234;
        }
        fn lookup(_: ?*anyopaque, name: image.Name, storage: image.Storage) Error!image.Binding {
            if (!std.mem.eql(u8, name.spelling, "far") or storage != .ordinary) return error.Unsupported;
            return .{ .ordinary = @intFromPtr(&plus) };
        }
    };
    const far: image.Name = .init("unit test", "far");
    const near: image.Name = .init("unit test", "near");
    // stp x29, x30, [sp, #-16]!; mov x29, sp; bl far; bl near; adrp x1, far; add x1, x1, :lo12:far
    // ldp x29, x30, [sp], #16; ret
    const code = [_]u32{ 0xa9bf7bfd, 0x910003fd, 0x94000000, 0x94000000, 0x90000001, 0x91000021, 0xa8c17bfd, 0xd65f03c0 };
    // near: b far
    const tail = [_]u32{0x14000000};
    const entry: image.Fragment = .{
        .sections = &.{
            .{ .permissions = .code, .alignment = .@"4", .bytes = std.mem.sliceAsBytes(&code) },
            .{ .permissions = .read_only, .alignment = .@"8", .zero_fill = 8 },
        },
        .symbols = &.{
            .{ .linkage = .{ .local = .{ .section = 0, .size = 4 * code.len } } },
            .{ .linkage = .{ .imported = far } },
            .{ .linkage = .{ .imported = near } },
        },
        .fixups = &.{
            .{ .section = 0, .offset = 8, .symbol = 1, .kind = K.call26.tag() },
            .{ .section = 0, .offset = 12, .symbol = 2, .kind = K.call26.tag() },
            .{ .section = 0, .offset = 16, .symbol = 1, .kind = K.adr_prel_pg_hi21.tag() },
            .{ .section = 0, .offset = 20, .symbol = 1, .kind = K.add_abs_lo12_nc.tag() },
            .{ .section = 1, .offset = 0, .symbol = 1, .kind = K.abs64.tag() },
        },
    };
    const other: image.Fragment = .{
        .sections = &.{.{ .permissions = .code, .alignment = .@"4", .bytes = std.mem.sliceAsBytes(&tail) }},
        .symbols = &.{
            .{ .linkage = .{ .global = .{ .name = near, .range = .{ .section = 0, .size = 4 } } } },
            .{ .linkage = .{ .imported = far } },
        },
        .fixups = &.{.{ .section = 0, .offset = 0, .symbol = 1, .kind = K.call26.tag() }},
    };
    const machine: image.Relocator = .{ .apply = arm64.apply, .trampoline = arm64.trampoline };
    const loaded = try load(Mapping, std.testing.allocator, .{ .entry = .{ .fragment = 0, .symbol = 0 }, .fragments = &.{ entry, other } }, .{ .lookup = Far.lookup }, machine, &.{}, null);
    defer loaded.close();
    const bytes = loaded.mapping.bytes;
    const base = @intFromPtr(bytes.ptr);
    try std.testing.expect(base & 0xfff == 0);
    const word = struct {
        fn at(b: []const u8, offset: usize) u32 {
            return std.mem.readInt(u32, b[offset..][0..4], .little);
        }
    }.at;
    // The code, the near definition at 32, then one trampoline for `far`, 16-byte aligned.
    var trampoline: [16]u8 = undefined;
    arm64.trampoline.write(&trampoline, @intFromPtr(&Far.plus));
    try std.testing.expectEqualSlices(u8, &trampoline, bytes[48..64]);
    try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0)), bytes[64..80]);
    try std.testing.expectEqual(0x94000000 | (48 - 8) / 4, word(bytes, 8)); // bl far: its trampoline
    try std.testing.expectEqual(0x94000000 | (32 - 12) / 4, word(bytes, 12)); // bl near: the image's own
    try std.testing.expectEqual(0x14000000 | (48 - 32) / 4, word(bytes, 32)); // b far, from the other fragment
    // adrp + add of `far`: its trampoline too, on the code's own page.
    try std.testing.expectEqual(0x90000001, word(bytes, 16));
    try std.testing.expectEqual(0x91000021 | 48 << 10, word(bytes, 20));
    // A doubleword holds the definition itself.
    const constants = loaded.regions.get(.read_only).offset;
    try std.testing.expectEqual(@intFromPtr(&Far.plus), std.mem.readInt(u64, bytes[constants..][0..8], .little));

    // macOS's executable memory is `MAP_JIT`, and its user code can't read `ctr_el0`.
    // host: run it only on arm64 Linux, published as the Linux platform does.
    if (@import("builtin").cpu.arch != .aarch64 or @import("builtin").os.tag != .linux) return;
    const code_size = loaded.regions.get(.code).size;
    arm64.syncInstructions(base, base + code_size);
    // host: as the platform publishes code.
    try std.testing.expectEqual(0, std.os.linux.mprotect(bytes.ptr, code_size, .{ .READ = true, .EXEC = true }));
    const call: *const fn (u64) callconv(.c) u64 = @ptrFromInt(base);
    try std.testing.expectEqual(1 + 2 * 0x1234, call(1));
}

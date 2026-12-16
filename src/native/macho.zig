//! Mach-O executable writer for arm64 macOS: what Kova's linker writes for a
//! pure program, as `elf.zig` writes a static Linux one, from the same layout
//! (`static_layout.zig`). `libSystem` is a shared library on macOS, never linked statically:
//! each name no input defines but a C name outside `kova_` is imported from it by `dyld`.
//!
//! The file: `__PAGEZERO` (the low 4 GiB, unmapped), then `__TEXT` (the headers, read-only
//! data, the PC table's rows, the code, then a stub per imported function that code calls),
//! `__DATA_CONST` (data holding pointers, read-only once `dyld` has written them, and a GOT
//! slot per import), `__DATA` (thread-local descriptors, data, `__mod_init_func`, the
//! thread-local template, then zero-filled data) and `__LINKEDIT`, each starting a 16 KiB
//! page. Its entry is C's `main`, which `dyld` calls (`LC_MAIN`), a body the compiler
//! generates. A pointer `dyld` must slide or bind is in a chain of its page
//! (`LC_DYLD_CHAINED_FIXUPS`, `DYLD_CHAINED_PTR_64_OFFSET`), the format Apple's linker writes
//! for this deployment target. A thread-local's descriptor names `_tlv_bootstrap`, which
//! `dyld` replaces, and its offset in the template; code reaching a descriptor or a symbol
//! the image defines computes its address (`adrp` + `add`) rather than loading it from a slot.
//! The file is signed ad hoc as Apple's linker signs one (a code directory of SHA-256 hashes
//! of each 4 KiB page, `linker-signed`), as an arm64 Mac runs no unsigned code; its UUID is a
//! hash of the rest, so the same inputs write the same bytes on every host.
const std = @import("std");
const macho = std.macho;
const Allocator = std.mem.Allocator;
const image = @import("../image/image.zig");
const target = @import("machine.zig");
const binding = @import("static_bind.zig");
const layout_mod = @import("static_layout.zig");
const elf_names = @import("../image/elf_names.zig");
const object = @import("macho_object.zig");
const arm64 = @import("arm64/relocate.zig");
const Kind = arm64.Kind;
const Layout = layout_mod.Layout;
const Class = layout_mod.Class;
const Segment = layout_mod.Segment;
const add = layout_mod.add;
const alignUp = layout_mod.alignUp;
const Error = target.FileError;

const base = 0x1_0000_0000;
const page = 16 << 10;
const branch_span = 128 << 20;
/// `adrp x16, slot@PAGE; ldr x16, [x16, slot@PAGEOFF]; br x16`.
const stub = [3]u32{ 0x90000010, 0xf9400210, 0xd61f0200 };
const stub_size = 4 * stub.len;
/// The oldest macOS Kova supports (`target.macos_min`), `xxxx.yy.zz` in nibbles: the OS and SDK
/// version of every Mach-O file Kova writes.
pub const min_os: u32 = blk: {
    const v = @import("../target.zig").macos_min_version;
    break :blk v.major << 16 | v.minor << 8 | v.patch;
};
const dyld_path = "/usr/lib/dyld";
const libsystem_path = "/usr/lib/libSystem.B.dylib";

pub const format: layout_mod.Format = .{
    .base = base,
    .segments = &.{
        .{ .classes = &.{ .read_only, .code } },
        .{ .classes = &.{.relro}, .optional = true },
        .{ .classes = &.{ .thread_descriptors, .writable }, .optional = true },
    },
    .whole_pages = true,
    .relro = true,
    .tls = .template,
    .imports = true,
};
const segment_names = [_][]const u8{ "__TEXT", "__DATA_CONST", "__DATA" };

/// A section of the file, a range of a segment its header names.
const Out = struct {
    segment: usize,
    name: []const u8,
    start: usize,
    end: usize,
    flags: u32 = macho.S_REGULAR,
    /// The first entry of the indirect symbol table for a stub or GOT section.
    indirect: u32 = 0,
    stub_size: u32 = 0,
};
/// The most sections the file has: `sections` writes no more.
const max_sections = 12;

/// A pointer `dyld` writes, at a segment's offset.
const Pointer = struct {
    segment: u8,
    at: usize,
    target: Target,

    const Target = union(enum) { rebase: u64, bind: struct { import: u32, addend: u8 } };

    fn lessThan(_: void, x: Pointer, y: Pointer) bool {
        return if (x.segment != y.segment) x.segment < y.segment else x.at < y.at;
    }
};

const Writer = struct {
    a: Allocator,
    pointers: std.ArrayList(Pointer) = .empty,
    /// Each import's stub, if code calls it or takes its address.
    stubs: []?u32,

    fn slot(l: *const Layout, import: u32) usize {
        return l.reserveAddress(.relro) + 8 * @as(usize, import);
    }

    fn stubAddress(w: *const Writer, l: *const Layout, import: u32) usize {
        return l.reserveAddress(.code) + stub_size * @as(usize, w.stubs[import].?);
    }

    fn pointer(w: *Writer, field: Layout.Field, target_value: Pointer.Target) Error!void {
        // `dyld` writes no pointer into `__TEXT`, which it maps read-only.
        if (field.place % 8 != 0 or field.segment == 0) return error.UnsupportedFixup;
        try w.pointers.append(w.a, .{ .segment = @intCast(field.segment), .at = field.at, .target = target_value });
    }

    pub fn apply(w: *Writer, l: *const Layout, bound: binding.Bound, field: Layout.Field) Error!bool {
        const kind = std.enums.fromInt(Kind, @backingInt(field.rel.kind)) orelse return error.UnsupportedFixup;
        const import: ?u32 = switch (field.value) {
            .undefined_symbol, .weak_zero => l.importOf(bound, field.ref),
            else => null,
        };
        const word = if (field.bytes.len >= 4) std.mem.readInt(u32, field.bytes[0..4], .little) else 0;
        switch (kind) {
            .abs64 => {
                if (import) |i| {
                    const addend = std.math.cast(u8, field.rel.addend) orelse return error.UnsupportedFixup;
                    try w.pointer(field, .{ .bind = .{ .import = i, .addend = addend } });
                    return true;
                }
                const value, const addend = l.relocationTarget(bound, field.value, field.rel);
                switch (value) {
                    // A descriptor's offset in the template, which nothing slides.
                    .thread_offset => |offset| std.mem.writeInt(i64, field.bytes[0..8], offset + addend, .little),
                    .weak_zero => std.mem.writeInt(i64, field.bytes[0..8], addend, .little),
                    .address => |address| if (field.value == .absolute) {
                        std.mem.writeInt(u64, field.bytes[0..8], @bitCast(@as(i64, @bitCast(address)) +% addend), .little);
                    } else {
                        const at = @as(i128, address) + addend - base;
                        if (at < 0 or at >= 1 << 36) return error.UnsupportedFixup;
                        try w.pointer(field, .{ .rebase = @intCast(at) });
                    },
                }
                return true;
            },
            // A pointer the image's own address doesn't fit: nothing slides one.
            .abs32 => return if (field.value == .section or import != null) error.UnsupportedFixup else false,
            .got_load_page21, .got_load_pageoff12, .tlvp_load_page21, .tlvp_load_pageoff12 => {
                const page_half = kind == .got_load_page21 or kind == .tlvp_load_page21;
                if (import) |i| {
                    if (kind == .tlvp_load_page21 or kind == .tlvp_load_pageoff12 or field.rel.addend != 0) return error.UnsupportedFixup;
                    const as: Kind = if (page_half) .adr_prel_pg_hi21 else .ldst64_abs_lo12_nc;
                    arm64.applyFile(field.bytes, field.place, .{ .address = slot(l, i) }, 0, as.tag()) catch return error.UnsupportedFixup;
                    return true;
                }
                if (field.value == .weak_zero or field.value == .undefined_symbol) return error.UnsupportedFixup;
                // The image's own: its address, computed rather than loaded.
                if (!page_half) std.mem.writeInt(u32, field.bytes[0..4], arm64.relaxGotLoad(word) orelse return error.UnsupportedFixup, .little);
                const value, const addend = l.relocationTarget(bound, field.value, field.rel);
                if (value != .address) return error.UnsupportedFixup;
                const as: Kind = if (page_half) .adr_prel_pg_hi21 else .add_abs_lo12_nc;
                arm64.applyFile(field.bytes, field.place, value, addend, as.tag()) catch return error.UnsupportedFixup;
                return true;
            },
            else => {
                const i = import orelse return false;
                // A call, or an address taken, of a function of `libSystem`: its stub's. A
                // load from an import's page, or a distance to it, has no stub to stand for it.
                if (!takesStub(kind) or field.rel.addend != 0 or w.stubs[i] == null) return error.UnsupportedFixup;
                arm64.applyFile(field.bytes, field.place, .{ .address = w.stubAddress(l, i) }, 0, field.rel.kind) catch return error.UnsupportedFixup;
                return true;
            },
        }
    }
};

/// Whether a fixup of `kind` naming an import reaches it through its stub: a call, or code
/// taking its address.
fn takesStub(kind: Kind) bool {
    return kind == .call26 or kind == .adr_prel_pg_hi21 or kind == .add_abs_lo12_nc;
}

pub fn write(a: Allocator, program: target.FileProgram, out: *std.Io.Writer) Error!?target.LinkIssue {
    var scratch: std.heap.ArenaAllocator = .init(a);
    defer scratch.deinit();
    const work = scratch.allocator();
    var linked = switch (try layout_mod.keep(work, program, format)) {
        .issue => |issue| return issue,
        .linked => |l| l,
    };
    const l = &linked.layout;
    const bound = linked.bound;
    if (l.arch != .arm64) return error.InvalidImage;
    if (l.tls) |tls| if (tls.alignment > 16) return error.UnsupportedStorage; // `dyld` allocates the block

    // A stub for each import code calls or takes the address of; a GOT slot for each.
    var w: Writer = .{ .a = work, .stubs = try work.alloc(?u32, l.imports.items.len) };
    @memset(w.stubs, null);
    var stubs: u32 = 0;
    for (bound.objects, l.placed, 0..) |m, ps, fi| for (ps) |p| {
        if (!p.live) continue;
        var ri = p.first_fixup;
        while (ri != layout_mod.no_fixup) : (ri = l.next_fixup[fi][ri]) {
            const rel = m.object.fragment.fixups[ri];
            const i = l.importOf(bound, .{ .fragment = fi, .symbol = rel.symbol }) orelse continue;
            const kind = std.enums.fromInt(Kind, @backingInt(rel.kind)) orelse return error.UnsupportedFixup;
            if (takesStub(kind) and w.stubs[i] == null) {
                w.stubs[i] = stubs;
                stubs += 1;
            }
        }
    };
    l.reserved.set(.code, .{ .size = stub_size * @as(usize, stubs), .alignment = 4 });
    l.reserved.set(.relro, .{ .size = 8 * l.imports.items.len, .alignment = 8 });

    const commands_room = commandsSize(max_sections);
    const headers = @sizeOf(macho.mach_header_64) + commands_room;
    try l.arrange(bound, headers);
    const code = l.ranges.get(.code).end - l.ranges.get(.code).start;
    if (code > branch_span) return .{ .branch_range = code };
    try l.allocate(work);
    try l.fill(bound, &w);
    if (@import("placement_receipt.zig").active) |rows| rows.placed(l, bound);
    for (w.stubs, 0..) |s, i| if (s) |n| {
        const text = l.segmentOf(.code).?;
        const at = l.reserved.get(.code).offset + stub_size * @as(usize, n);
        for (stub, 0..) |word, k| std.mem.writeInt(u32, text.bytes[at + 4 * k ..][0..4], word, .little);
        const place = text.addr + at;
        const got = Writer.slot(l, @intCast(i));
        arm64.applyFile(text.bytes[at..][0..4], place, .{ .address = got }, 0, Kind.adr_prel_pg_hi21.tag()) catch return error.UnsupportedFixup;
        arm64.applyFile(text.bytes[at + 4 ..][0..4], place + 4, .{ .address = got }, 0, Kind.ldst64_abs_lo12_nc.tag()) catch return error.UnsupportedFixup;
    };
    for (0..l.imports.items.len) |i| try w.pointers.append(work, .{
        .segment = @intCast(l.segmentIndex(.relro).?),
        .at = l.reserved.get(.relro).offset + 8 * i,
        .target = .{ .bind = .{ .import = @intCast(i), .addend = 0 } },
    });
    std.mem.sort(Pointer, w.pointers.items, {}, Pointer.lessThan);

    var file: File = .{ .a = work, .layout = l, .identifier = program.identifier };
    try file.sections(stubs);
    const fixups = try file.chain(w.pointers.items);
    const entry = l.address(bound, linked.entry).address;
    var table: Symbols = .{ .a = work, .file = &file, .strings = .init(work) };
    if (program.symbols) try l.symbols(bound, program.image.fragments.len, &table);
    const bytes = try file.assemble(fixups, &table, entry, stubs, w.stubs, commands_room);
    try out.writeAll(bytes);
    return null;
}

/// The bytes of the load commands with `sections` section headers.
fn commandsSize(sections: usize) usize {
    // `__PAGEZERO`, three segments of the layout's, `__LINKEDIT`.
    return 5 * @sizeOf(macho.segment_command_64) + sections * @sizeOf(macho.section_64) +
        @sizeOf(macho.linkedit_data_command) * 2 + @sizeOf(macho.symtab_command) + @sizeOf(macho.dysymtab_command) +
        dylinkerSize() + @sizeOf(macho.uuid_command) + @sizeOf(macho.build_version_command) + @sizeOf(macho.entry_point_command) + dylibSize();
}

fn dylinkerSize() usize {
    return std.mem.alignForward(usize, @sizeOf(macho.dylinker_command) + dyld_path.len + 1, 8);
}

fn dylibSize() usize {
    return std.mem.alignForward(usize, @sizeOf(macho.dylib_command) + libsystem_path.len + 1, 8);
}

const File = struct {
    a: Allocator,
    layout: *const Layout,
    identifier: []const u8,
    outs: std.ArrayList(Out) = .empty,

    /// The sections, each a non-empty range of its segment, in address order.
    fn sections(f: *File, stubs: u32) Error!void {
        const l = f.layout;
        const r = l.ranges;
        const pc_start = l.boundaries.get(.pc_start);
        const ro_end = pc_start orelse r.get(.read_only).end;
        try f.section(0, "__const", r.get(.read_only).start, ro_end, macho.S_REGULAR);
        if (pc_start) |start| try f.section(0, "__kova_pc", start, l.boundaries.get(.pc_end).?, macho.S_REGULAR);
        const stubs_at = l.reserved.get(.code).offset;
        const code_end = if (stubs != 0) stubs_at else r.get(.code).end;
        try f.section(0, "__text", r.get(.code).start, code_end, macho.S_REGULAR | macho.S_ATTR_PURE_INSTRUCTIONS | macho.S_ATTR_SOME_INSTRUCTIONS);
        if (stubs != 0) {
            try f.section(0, "__stubs", stubs_at, stubs_at + stub_size * stubs, macho.S_SYMBOL_STUBS | macho.S_ATTR_PURE_INSTRUCTIONS | macho.S_ATTR_SOME_INSTRUCTIONS);
            f.outs.items[f.outs.items.len - 1].stub_size = stub_size;
        }
        if (l.segments[1].present) {
            const got = l.reserved.get(.relro);
            try f.section(1, "__const", r.get(.relro).start, if (got.size != 0) got.offset else r.get(.relro).end, macho.S_REGULAR);
            try f.section(1, "__got", got.offset, got.offset + got.size, macho.S_NON_LAZY_SYMBOL_POINTERS);
            if (got.size != 0) f.outs.items[f.outs.items.len - 1].indirect = stubs;
        }
        if (l.segments[2].present) {
            const seg = l.segments[2];
            try f.section(2, "__thread_vars", r.get(.thread_descriptors).start, r.get(.thread_descriptors).end, macho.S_THREAD_LOCAL_VARIABLES);
            try f.section(2, "__data", r.get(.writable).start, r.get(.writable).end, macho.S_REGULAR);
            if (l.boundaries.get(.init_start)) |start| try f.section(2, "__mod_init_func", start, l.boundaries.get(.init_end).?, macho.S_MOD_INIT_FUNC_POINTERS);
            if (l.boundaries.get(.fini_start) != null) return error.InvalidImage; // no `__mod_term_func`
            var bss = seg.backed;
            if (l.tls) |tls| {
                try f.section(2, "__thread_data", tls.offset, tls.offset + tls.backed, macho.S_THREAD_LOCAL_REGULAR);
                try f.section(2, "__thread_bss", tls.offset + tls.backed, tls.offset + tls.size, macho.S_THREAD_LOCAL_ZEROFILL);
                bss = tls.offset + tls.size;
            }
            try f.section(2, "__bss", bss, seg.size, macho.S_ZEROFILL);
        }
        if (f.outs.items.len > max_sections) return error.InvalidImage;
    }

    fn section(f: *File, segment: usize, name: []const u8, start: usize, end: usize, flags: u32) Error!void {
        if (start >= end) return;
        try f.outs.append(f.a, .{ .segment = segment, .name = name, .start = start, .end = end, .flags = flags });
    }

    /// The ordinal of the section holding `address`, for a symbol; where one section ends as
    /// the next starts, the next.
    fn ordinal(f: *const File, address: usize) u8 {
        var found: u8 = 0;
        for (f.outs.items, 1..) |o, n| {
            const seg = f.layout.segments[o.segment];
            if (address >= seg.addr + o.start and address <= seg.addr + o.end) found = @intCast(n);
        }
        return found;
    }

    /// `LC_DYLD_CHAINED_FIXUPS`'s data: the pointers of each page in a chain from its first.
    fn chain(f: *File, pointers: []const Pointer) Error![]u8 {
        const l = f.layout;
        var out: std.ArrayList(u8) = .empty;
        const w = Bytes{ .list = &out, .a = f.a };
        const imports = l.imports.items;
        var names: std.Io.Writer.Allocating = .init(f.a);
        // Header, then the segments' starts: every segment command's, `__PAGEZERO` and
        // `__LINKEDIT` included.
        const segments = 2 + present(l);
        const starts_offset = 32;
        try w.zeros(starts_offset);
        try w.int(u32, @intCast(segments));
        const infos = out.items.len;
        try w.zeros(4 * segments);
        var command: usize = 1; // after `__PAGEZERO`
        for (l.segments, 0..) |seg, k| {
            if (!seg.present) continue;
            defer command += 1;
            const first = for (pointers, 0..) |p, i| {
                if (p.segment == k) break i;
            } else continue;
            try w.pad(8);
            std.mem.writeInt(u32, out.items[infos + 4 * command ..][0..4], @intCast(out.items.len - starts_offset), .little);
            // dyld maps page_count pages from the file for page-in linking, even those
            // with no chain. Counting zero-fill pages maps __LINKEDIT over __bss.
            const pages = std.math.divCeil(usize, seg.backed, page) catch unreachable;
            if (pages > std.math.maxInt(u16)) return error.InvalidImage;
            try w.int(u32, @intCast(22 + 2 * pages));
            try w.int(u16, page);
            try w.int(u16, 6); // DYLD_CHAINED_PTR_64_OFFSET
            try w.int(u64, seg.addr - base);
            try w.int(u32, 0);
            try w.int(u16, @intCast(pages));
            const page_starts = out.items.len;
            for (0..pages) |_| try w.int(u16, 0xffff);
            var i = first;
            while (i < pointers.len and pointers[i].segment == k) : (i += 1) {
                const p = pointers[i];
                if (p.at + 8 > seg.backed) return error.InvalidImage;
                const n = p.at / page;
                const next = if (i + 1 < pointers.len and pointers[i + 1].segment == k and pointers[i + 1].at / page == n) (pointers[i + 1].at - p.at) / 4 else 0;
                if (i == first or pointers[i - 1].at / page != n) std.mem.writeInt(u16, out.items[page_starts + 2 * n ..][0..2], @intCast(p.at % page), .little);
                if (i + 1 < pointers.len and pointers[i + 1].segment == k and pointers[i + 1].at < p.at + 8) return error.InvalidImage;
                const value: u64 = switch (p.target) {
                    .rebase => |offset| offset | @as(u64, next) << 51,
                    .bind => |b| b.import | @as(u64, b.addend) << 24 | @as(u64, next) << 51 | 1 << 63,
                };
                std.mem.writeInt(u64, seg.bytes[p.at..][0..8], value, .little);
            }
        }
        try w.pad(4);
        const imports_offset = out.items.len;
        try w.zeros(4 * imports.len);
        const symbols_offset = out.items.len;
        for (imports, 0..) |import, i| {
            const at = names.written().len;
            if (at >= 1 << 23) return error.InvalidImage;
            std.mem.writeInt(u32, out.items[imports_offset + 4 * i ..][0..4], 1 | @as(u32, @intFromBool(import.weak)) << 8 | @as(u32, @intCast(at)) << 9, .little);
            writeName(&names.writer, import.name) catch return error.OutOfMemory;
            names.writer.writeByte(0) catch return error.OutOfMemory;
        }
        try out.appendSlice(f.a, names.written());
        try w.pad(8);
        const header = [_]u32{ 0, starts_offset, @intCast(imports_offset), @intCast(symbols_offset), @intCast(imports.len), 1, 0 };
        for (header, 0..) |x, i| std.mem.writeInt(u32, out.items[4 * i ..][0..4], x, .little);
        return out.items;
    }

    fn assemble(f: *File, fixups: []const u8, table: *Symbols, entry: usize, nstubs: u32, stub_of: []const ?u32, room: usize) Error![]u8 {
        const l = f.layout;
        const imports = l.imports.items;
        // `__LINKEDIT`: the chained fixups, the symbols (locals, then the imports), the
        // indirect symbols (each stub's, then each GOT slot's), their names, the signature.
        var last: Segment = undefined;
        for (l.segments) |seg| if (seg.present) {
            last = seg;
        };
        const linkedit_file = try alignUp(last.file + last.backed, page);
        const linkedit_addr = try alignUp(last.addr + last.size, page);
        var link: std.ArrayList(u8) = .empty;
        const lw = Bytes{ .list = &link, .a = f.a };
        try link.appendSlice(f.a, fixups);
        try lw.pad(8);
        const symoff = link.items.len;
        const nlocal: u32 = @intCast(table.nlists.items.len);
        try table.start();
        for (imports) |import| {
            try table.nlists.append(f.a, .{
                .strx = @intCast(table.strings.written().len),
                .type = macho.N_UNDF | macho.N_EXT,
                .sect = 0,
                .desc = 1 << 8 | @as(u16, if (import.weak) macho.N_WEAK_REF else 0),
                .value = 0,
            });
            writeName(&table.strings.writer, import.name) catch return error.OutOfMemory;
            table.strings.writer.writeByte(0) catch return error.OutOfMemory;
        }
        for (table.nlists.items) |n| {
            try lw.int(u32, n.strx);
            try link.appendSlice(f.a, &.{ n.type, n.sect });
            try lw.int(u16, n.desc);
            try lw.int(u64, n.value);
        }
        const indirect = link.items.len;
        var order = try f.a.alloc(u32, nstubs);
        for (stub_of, 0..) |s, i| if (s) |n| {
            order[n] = @intCast(i);
        };
        for (order) |i| try lw.int(u32, nlocal + i);
        for (0..imports.len) |i| try lw.int(u32, nlocal + @as(u32, @intCast(i)));
        const stroff = link.items.len;
        try link.appendSlice(f.a, table.strings.written());
        try lw.pad(16);
        const signature_at = linkedit_file + link.items.len;
        const signature_size = signatureSize(signature_at, f.identifier);

        // The headers.
        var head: std.ArrayList(u8) = .empty;
        const hw = Bytes{ .list = &head, .a = f.a };
        var ncmds: u32 = 0;
        try hw.zeros(@sizeOf(macho.mach_header_64));
        try hw.segment(&ncmds, "__PAGEZERO", 0, base, 0, 0, 0, 0, &.{});
        for (l.segments, segment_names, 0..) |seg, name, k| {
            if (!seg.present) continue;
            var outs: std.ArrayList(macho.section_64) = .empty;
            for (f.outs.items) |o| if (o.segment == k) {
                const zero = o.flags == macho.S_ZEROFILL or o.flags == macho.S_THREAD_LOCAL_ZEROFILL;
                const addr = seg.addr + o.start;
                try outs.append(f.a, .{
                    .sectname = fixed(o.name),
                    .segname = fixed(name),
                    .addr = addr,
                    .size = o.end - o.start,
                    .offset = if (zero) 0 else @intCast(seg.file + o.start),
                    .@"align" = @min(@ctz(addr), std.math.log2_int(usize, seg.alignment)),
                    .flags = o.flags,
                    .reserved1 = o.indirect,
                    .reserved2 = o.stub_size,
                });
            };
            const prot: u32 = if (k == 0) 5 else 3;
            try hw.segment(&ncmds, name, seg.addr, try alignUp(seg.size, page), seg.file, try alignUp(seg.backed, page), prot, if (k == 1) macho.SG_READ_ONLY else 0, outs.items);
        }
        const linkedit_size = link.items.len + signature_size;
        try hw.segment(&ncmds, "__LINKEDIT", linkedit_addr, try alignUp(linkedit_size, page), linkedit_file, linkedit_size, 1, 0, &.{});
        try hw.command(&ncmds, macho.LC.DYLD_CHAINED_FIXUPS, &.{ @intCast(linkedit_file), @intCast(fixups.len) }, null);
        try hw.command(&ncmds, macho.LC.SYMTAB, &.{ @intCast(linkedit_file + symoff), @intCast(table.nlists.items.len), @intCast(linkedit_file + stroff), @intCast(table.strings.written().len) }, null);
        try hw.command(&ncmds, macho.LC.DYSYMTAB, &.{ 0, nlocal, nlocal, 0, nlocal, @intCast(imports.len), 0, 0, 0, 0, 0, 0, @intCast(linkedit_file + indirect), nstubs + @as(u32, @intCast(imports.len)), 0, 0, 0, 0 }, null);
        try hw.command(&ncmds, macho.LC.LOAD_DYLINKER, &.{12}, dyld_path);
        const uuid_at = head.items.len + 8;
        try hw.command(&ncmds, macho.LC.UUID, &.{ 0, 0, 0, 0 }, null);
        try hw.command(&ncmds, macho.LC.BUILD_VERSION, &.{ @backingInt(macho.PLATFORM.MACOS), min_os, min_os, 0 }, null);
        try hw.command(&ncmds, macho.LC.MAIN, &.{ @truncate(entry - base), @intCast((entry - base) >> 32), 0, 0 }, null);
        // `libSystem`, compatible from 1.0, as Apple's SDK names it.
        try hw.command(&ncmds, macho.LC.LOAD_DYLIB, &.{ 24, 2, 0x10000, 0x10000 }, libsystem_path);
        try hw.command(&ncmds, macho.LC.CODE_SIGNATURE, &.{ @intCast(signature_at), @intCast(signature_size) }, null);
        const commands = head.items.len - @sizeOf(macho.mach_header_64);
        if (commands > room) return error.InvalidImage;
        var flags: u32 = macho.MH_NOUNDEFS | macho.MH_DYLDLINK | macho.MH_TWOLEVEL | macho.MH_PIE;
        for (f.outs.items) |o| if (o.flags == macho.S_THREAD_LOCAL_VARIABLES) {
            flags |= macho.MH_HAS_TLV_DESCRIPTORS;
        };
        for ([_]u32{ macho.MH_MAGIC_64, macho.CPU_TYPE_ARM64, macho.CPU_SUBTYPE_ARM_ALL, macho.MH_EXECUTE, ncmds, @intCast(commands), flags, 0 }, 0..) |x, i|
            std.mem.writeInt(u32, head.items[4 * i ..][0..4], x, .little);

        // The file: each segment's bytes at its offset, the headers over the first's start.
        const size = signature_at + signature_size;
        const bytes = try f.a.alloc(u8, size);
        @memset(bytes, 0);
        for (l.segments) |seg| if (seg.present) @memcpy(bytes[seg.file..][0..seg.backed], seg.bytes);
        @memcpy(bytes[0..head.items.len], head.items);
        @memcpy(bytes[linkedit_file..][0..link.items.len], link.items);
        // The UUID: a hash of everything it doesn't cover, a version 4 UUID's bits set.
        var uuid: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes[0..signature_at], &uuid, .{});
        uuid[6] = uuid[6] & 0x0f | 0x40;
        uuid[8] = uuid[8] & 0x3f | 0x80;
        @memcpy(bytes[uuid_at..][0..16], uuid[0..16]);
        sign(bytes[0..signature_at], bytes[signature_at..], f.identifier, try alignUp(l.segments[0].backed, page));
        return bytes;
    }
};

fn present(l: *const Layout) usize {
    var n: usize = 0;
    for (l.segments) |seg| n += @intFromBool(seg.present);
    return n;
}

/// The signature's size for `code` bytes hashed: a super blob holding one code directory.
fn signatureSize(code: usize, identifier: []const u8) usize {
    const pages = std.math.divCeil(usize, code, 4096) catch unreachable;
    return 12 + 8 + 88 + identifier.len + 1 + 32 * pages;
}

/// An ad-hoc signature of `code` into `out`, as Apple's linker writes one: a code directory
/// (version 0x20400) of each 4 KiB page's SHA-256, flagged ad hoc and linker-signed, whose
/// executable segment is the first `text` bytes, the main binary's.
fn sign(code: []const u8, out: []u8, identifier: []const u8, text: usize) void {
    const pages = std.math.divCeil(usize, code.len, 4096) catch unreachable;
    const directory = 88 + identifier.len + 1 + 32 * pages;
    var w: std.Io.Writer = .fixed(out);
    const be = std.builtin.Endian.big;
    // The super blob, its one index entry, then the code directory.
    const header = [_]u32{ macho.CSMAGIC_EMBEDDED_SIGNATURE, @intCast(out.len), 1, macho.CSSLOT_CODEDIRECTORY, 20 };
    for (header) |x| w.writeInt(u32, x, be) catch unreachable;
    const fields = [_]u32{
        macho.CSMAGIC_CODEDIRECTORY,             @intCast(directory),               macho.CS_SUPPORTSEXECSEG,
        macho.CS_ADHOC | macho.CS_LINKER_SIGNED, @intCast(88 + identifier.len + 1), 88,
        0, // special slots
        @intCast(pages),
        @intCast(code.len),
    };
    for (fields) |x| w.writeInt(u32, x, be) catch unreachable;
    w.writeAll(&.{ 32, macho.CS_HASHTYPE_SHA256, 0, 12 }) catch unreachable;
    for ([_]u32{ 0, 0, 0, 0 }) |x| w.writeInt(u32, x, be) catch unreachable; // spare2, scatter, team, spare3
    for ([_]u64{ 0, 0, text, macho.CS_EXECSEG_MAIN_BINARY }) |x| w.writeInt(u64, x, be) catch unreachable;
    w.writeAll(identifier) catch unreachable;
    w.writeByte(0) catch unreachable;
    var at: usize = 0;
    while (at < code.len) : (at += 4096) {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(code[at..@min(code.len, at + 4096)], &hash, .{});
        w.writeAll(&hash) catch unreachable;
    }
    std.debug.assert(w.end == out.len);
}

/// The symbol table `Layout.symbols` gives, as Mach-O's: each a local, a program having no
/// exports.
const Symbols = struct {
    a: Allocator,
    file: *const File,
    nlists: std.ArrayList(Nlist) = .empty,
    strings: std.Io.Writer.Allocating,

    /// The names start with a space, as Apple's linker writes them: 0 names none.
    fn start(t: *Symbols) Error!void {
        if (t.strings.written().len == 0) t.strings.writer.writeAll(" \x00") catch return error.OutOfMemory;
    }

    pub fn symbol(t: *Symbols, sym: layout_mod.Symbol) Error!void {
        try t.start();
        const address = switch (sym.at) {
            .placed => |at| at.address,
            .absolute => |x| x,
        };
        const strx: u32 = @intCast(t.strings.written().len);
        const w = &t.strings.writer;
        (switch (sym.name) {
            .raw => |raw| w.writeAll(raw),
            .name => |named| writeName(w, named),
            .helper => |h| helper: {
                try elf_names.write(w, h.parent);
                break :helper w.print("${s}.{d}", .{ h.role, h.symbol });
            },
            .anonymous => |h| w.print("{s}.{d}.{d}", .{ h.role, h.fragment, h.symbol }),
        }) catch return error.OutOfMemory;
        w.writeByte(0) catch return error.OutOfMemory;
        const sect = if (sym.at == .placed) t.file.ordinal(address) else 0;
        try t.nlists.append(t.a, .{
            .strx = strx,
            .type = if (sym.at == .placed) macho.N_SECT else macho.N_ABS,
            .sect = sect,
            .desc = 0,
            .value = address,
        });
    }
};

const Nlist = struct { strx: u32, type: u8, sect: u8, desc: u16, value: u64 };

/// A name as Mach-O spells it: a C name with its `_`.
fn writeName(w: *std.Io.Writer, name: image.Name) std.Io.Writer.Error!void {
    if (std.mem.eql(u8, name.scope, "C")) {
        try w.writeByte('_');
        return w.writeAll(name.spelling);
    }
    if (std.mem.eql(u8, name.scope, object.scope)) return w.writeAll(name.spelling);
    return elf_names.write(w, name);
}

fn fixed(name: []const u8) [16]u8 {
    var out: [16]u8 = @splat(0);
    @memcpy(out[0..name.len], name);
    return out;
}

const Bytes = struct {
    list: *std.ArrayList(u8),
    a: Allocator,

    fn int(b: Bytes, comptime T: type, x: T) Error!void {
        var buf: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &buf, x, .little);
        try b.list.appendSlice(b.a, &buf);
    }

    fn zeros(b: Bytes, n: usize) Error!void {
        try b.list.appendNTimes(b.a, 0, n);
    }

    fn pad(b: Bytes, alignment: usize) Error!void {
        try b.zeros(std.mem.alignForward(usize, b.list.items.len, alignment) - b.list.items.len);
    }

    /// A load command: 32-bit words after its kind and size, then a string, if any, padded
    /// to 8 bytes.
    fn command(b: Bytes, n: *u32, cmd: macho.LC, words: []const u32, string: ?[]const u8) Error!void {
        n.* += 1;
        const size = if (string) |s| std.mem.alignForward(usize, 8 + 4 * words.len + s.len + 1, 8) else 8 + 4 * words.len;
        try b.int(u32, @backingInt(cmd));
        try b.int(u32, @intCast(size));
        for (words) |x| try b.int(u32, x);
        if (string) |s| {
            try b.list.appendSlice(b.a, s);
            try b.zeros(size - 8 - 4 * words.len - s.len);
        }
    }

    fn segment(b: Bytes, n: *u32, name: []const u8, vmaddr: u64, vmsize: u64, fileoff: u64, filesize: u64, prot: u32, flags: u32, sects: []const macho.section_64) Error!void {
        n.* += 1;
        const p: macho.vm_prot_t = @bitCast(prot);
        var cmd: macho.segment_command_64 = .{
            .cmdsize = @intCast(@sizeOf(macho.segment_command_64) + sects.len * @sizeOf(macho.section_64)),
            .segname = fixed(name),
            .vmaddr = vmaddr,
            .vmsize = vmsize,
            .fileoff = fileoff,
            .filesize = filesize,
            .maxprot = p,
            .initprot = p,
            .nsects = @intCast(sects.len),
            .flags = flags,
        };
        try b.list.appendSlice(b.a, std.mem.asBytes(&cmd));
        for (sects) |s| try b.list.appendSlice(b.a, std.mem.asBytes(&s));
    }
};

const fixture_code = [_]u32{
    0xa9bf7bfd, // stp x29, x30, [sp, #-16]!
    0x910003fd, // mov x29, sp
    0x12800520, // mov w0, #-42
    0x94000000, // bl abs
    0x90000008, // adrp x8, value
    0xb9400109, // ldr w9, [x8, :lo12:value]
    0x0b090000, // add w0, w0, w9
    0xa8c17bfd, // ldp x29, x30, [sp], #16
    0xd65f03c0, // ret
};
const fixture_data: [24]u8 = @splat(0);
const fixture = target.FileProgram{
    .target = .arm64_macos_system,
    .identifier = "answer",
    .image = .{
        .entry = .{ .fragment = 0, .symbol = 0 },
        .fragments = &.{.{
            .sections = &.{
                .{ .permissions = .code, .alignment = .@"4", .bytes = std.mem.sliceAsBytes(&fixture_code) },
                // A word the code reads, a pointer to the code, which `dyld` slides, and one
                // to the image's header (`__dso_handle`), which the image defines itself.
                .{ .permissions = .writable, .alignment = .@"8", .bytes = &fixture_data },
                // A pointer to `abs`, which `dyld` binds, in data read-only once it has.
                .{ .permissions = .read_only, .alignment = .@"8", .bytes = fixture_data[0..8] },
            },
            .symbols = &.{
                .{ .linkage = .{ .exported = .{ .name = .init("C", "main"), .range = .{ .section = 0, .size = 4 * fixture_code.len } } } },
                .{ .linkage = .{ .imported = .init("C", "abs") } },
                .{ .linkage = .{ .local = .{ .section = 1, .size = 24 } } },
                .{ .linkage = .{ .local = .{ .section = 2, .size = 8 } } },
                .{ .linkage = .{ .imported = .init("C", "__dso_handle") } },
            },
            .fixups = &.{
                .{ .section = 0, .offset = 12, .symbol = 1, .kind = Kind.call26.tag() },
                .{ .section = 0, .offset = 16, .symbol = 2, .kind = Kind.adr_prel_pg_hi21.tag() },
                .{ .section = 0, .offset = 20, .symbol = 2, .kind = Kind.ldst32_abs_lo12_nc.tag() },
                .{ .section = 1, .offset = 8, .symbol = 0, .kind = Kind.abs64.tag() },
                .{ .section = 2, .offset = 0, .symbol = 1, .kind = Kind.abs64.tag() },
                .{ .section = 1, .offset = 16, .symbol = 4, .kind = Kind.abs64.tag() },
            },
        }},
    },
};

test "a Mach-O executable: libSystem imported through a stub and a bound pointer, a slid pointer, signed; a Mac runs it" {
    const t = std.testing;
    var file: std.Io.Writer.Allocating = .init(t.allocator);
    defer file.deinit();
    try t.expectEqual(null, try write(t.allocator, fixture, &file.writer));
    const bytes = file.written();
    const int = struct {
        fn of(comptime T: type, b: []const u8, at: usize) T {
            return std.mem.readInt(T, b[at..][0..@sizeOf(T)], .little);
        }
    }.of;
    try t.expectEqual(macho.MH_MAGIC_64, int(u32, bytes, 0));
    try t.expectEqual(macho.MH_EXECUTE, int(u32, bytes, 12));
    try t.expectEqual(macho.MH_NOUNDEFS | macho.MH_DYLDLINK | macho.MH_TWOLEVEL | macho.MH_PIE, int(u32, bytes, 24));
    var at: usize = @sizeOf(macho.mach_header_64);
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(t.allocator);
    var entry: u64 = 0;
    var signature: [2]u32 = undefined;
    var fixups: [2]u32 = undefined;
    for (0..int(u32, bytes, 16)) |_| {
        const cmd = int(u32, bytes, at);
        if (cmd == @backingInt(macho.LC.SEGMENT_64)) try segments.append(t.allocator, std.mem.sliceTo(bytes[at + 8 ..][0..16], 0));
        if (cmd == @backingInt(macho.LC.MAIN)) entry = int(u64, bytes, at + 8);
        if (cmd == @backingInt(macho.LC.CODE_SIGNATURE)) signature = .{ int(u32, bytes, at + 8), int(u32, bytes, at + 12) };
        if (cmd == @backingInt(macho.LC.DYLD_CHAINED_FIXUPS)) fixups = .{ int(u32, bytes, at + 8), int(u32, bytes, at + 12) };
        at += int(u32, bytes, at + 4);
    }
    try t.expectEqual(5, segments.items.len);
    for ([_][]const u8{ "__PAGEZERO", "__TEXT", "__DATA_CONST", "__DATA", "__LINKEDIT" }, segments.items) |want, got| try t.expectEqualStrings(want, got);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(fixture_code[0..3]), bytes[entry..][0..12]);
    // One import, `_abs`, as the chained fixups' table names it: `__dso_handle` is the image's own.
    const chain = bytes[fixups[0]..][0..fixups[1]];
    try t.expectEqual(1, int(u32, chain, 16));
    try t.expectEqualStrings("_abs", std.mem.sliceTo(chain[int(u32, chain, 12)..], 0));
    // The signature: one code directory, hashing each 4 KiB page before it.
    try t.expectEqual(bytes.len, signature[0] + signature[1]);
    const blob = bytes[signature[0]..];
    try t.expectEqual(macho.CSMAGIC_EMBEDDED_SIGNATURE, std.mem.readInt(u32, blob[0..4], .big));
    const directory = blob[20..];
    try t.expectEqual(macho.CSMAGIC_CODEDIRECTORY, std.mem.readInt(u32, directory[0..4], .big));
    try t.expectEqualStrings("answer", std.mem.sliceTo(directory[88..], 0));
    const pages = std.mem.readInt(u32, directory[28..32], .big);
    try t.expectEqual(try std.math.divCeil(usize, signature[0], 4096), pages);
    const hashes = directory[std.mem.readInt(u32, directory[16..20], .big)..];
    for (0..pages) |p| {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes[4096 * p .. @min(signature[0], 4096 * (p + 1))], &hash, .{});
        try t.expectEqualSlices(u8, &hash, hashes[32 * p ..][0..32]);
    }

    if (!@import("../host/target.zig").target.eql(.arm64_macos)) return;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "answer", .data = bytes, .flags = .{ .permissions = .executable_file } });
    const path = try tmp.dir.realPathFileAlloc(t.io, "answer", t.allocator);
    defer t.allocator.free(path);
    var child = try std.process.spawn(t.io, .{ .argv = &.{path} });
    defer child.kill(t.io);
    try t.expectEqual(std.process.Child.Term{ .exited = 42 }, try child.wait(t.io));
}

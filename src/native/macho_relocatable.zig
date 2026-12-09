//! Mach-O relocatable object (`MH_OBJECT`) writer for selected arm64 code, not a linker:
//! Apple's `ld` links it with the runtime's and `std`'s archives and `libSystem`. As the ELF
//! writer, it takes the real C spellings at the ABI boundary from the caller and adds the
//! target's symbol prefix (`_`) to each; other qualified names are object-local, display names
//! with the same prefix.
//!
//! Fragments' sections of a kind are laid out one after another in one Mach-O section, each
//! starting at a symbol of its own, and the header says `MH_SUBSECTIONS_VIA_SYMBOLS`: each
//! fragment section is one atom of `ld`, kept or dead-stripped whole. A fixup names that
//! symbol and the target's offset in the section as an addend (`ARM64_RELOC_ADDEND` before a
//! branch or a page fixup, the field's bytes for a pointer or a difference), never a symbol
//! inside a fragment section, so `ld` never splits one: a body's data holds offsets between its
//! own pieces. An address the code takes of a function the object doesn't define goes through
//! its GOT slot (`adrp` + `ldr`), as a `libSystem` function can't be reached otherwise; `ld`
//! relaxes it back to `adrp` + `add` where the definition is the image's own.
const std = @import("std");
const macho = std.macho;
const image = @import("image.zig");
const Kind = @import("arm64/relocate.zig").Kind;
const Allocator = std.mem.Allocator;
pub const Error = image.Error || std.Io.Writer.Error || error{InvalidImage};

pub const Names = struct {
    context: *const anyopaque,
    external: *const fn (*const anyopaque, Allocator, image.Name) image.Error!?[:0]const u8,
    /// What a C name starts with as a symbol: the target's `symbolPrefix`.
    prefix: []const u8 = "_",
    /// The OS version the object is built for, `xxxx.yy.zz` in nibbles: macOS 14.4.
    min_os: u32 = 14 << 16 | 4 << 8,
};

/// A Mach-O section of the object; fragments' sections of the same permissions share one.
const Out = enum {
    text,
    @"const",
    /// The development PC table's rows (`runtime/core/trace.h`): a row stays exactly while
    /// what it references, its code, does (`S_ATTR_LIVE_SUPPORT`, as `__eh_frame`).
    kova_pc,
    /// Read-only once `dyld` has written its pointers.
    data_const,
    data,
    bss,

    fn segment(o: Out) []const u8 {
        return switch (o) {
            .text, .@"const", .kova_pc => "__TEXT",
            .data_const => "__DATA_CONST",
            .data, .bss => "__DATA",
        };
    }

    fn section(o: Out) []const u8 {
        return switch (o) {
            .text => "__text",
            .@"const", .data_const => "__const",
            .kova_pc => "__kova_pc",
            .data => "__data",
            .bss => "__bss",
        };
    }

    fn flags(o: Out) u32 {
        return switch (o) {
            .text => macho.S_REGULAR | macho.S_ATTR_PURE_INSTRUCTIONS | macho.S_ATTR_SOME_INSTRUCTIONS,
            .kova_pc => macho.S_REGULAR | macho.S_ATTR_LIVE_SUPPORT,
            .bss => macho.S_ZEROFILL,
            else => macho.S_REGULAR,
        };
    }
};
const outs = std.enums.values(Out);

const Group = enum { local, defined, undefined };
const SymId = struct { group: Group, index: u32 };
const Symbol = struct {
    name: []const u8,
    out: Out = .text,
    offset: u64 = 0,
    /// Kept by a dead-stripping link though nothing in the image references it: an export.
    no_dead_strip: bool = false,
};
/// A fixup's target: a symbol of the object and the offset from it.
const Ref = struct { symbol: SymId, offset: i64 = 0 };
const Place = struct { out: Out, offset: u64 };

const Reloc = struct {
    address: u32,
    /// Null for an `ARM64_RELOC_ADDEND`, whose `symbol_or_addend` is the addend.
    symbol: ?SymId,
    addend: u24 = 0,
    pcrel: bool = false,
    length: u2 = 2,
    type: macho.reloc_type_arm64,
};

const Section = struct {
    bytes: std.ArrayList(u8) = .empty,
    size: u64 = 0,
    alignment: u8 = 0,
    relocs: std.ArrayList(Reloc) = .empty,
};

const Nlist = extern struct { strx: u32, type: u8, sect: u8, desc: u16, value: u64 };

pub fn write(a: Allocator, fragments: []const image.Fragment, names: Names, w: *std.Io.Writer) Error!void {
    var sections: std.EnumArray(Out, Section) = .initFill(.{});
    var groups: std.EnumArray(Group, std.ArrayList(Symbol)) = .initFill(.empty);
    const places = try a.alloc([]Place, fragments.len);
    const starts = try a.alloc([]?SymId, fragments.len);
    const refs = try a.alloc([]?Ref, fragments.len);
    var display: std.Io.Writer.Allocating = .init(a);
    defer display.deinit();

    // Each fragment section's place, and the bytes the object holds of it.
    for (fragments, places, starts, refs) |f, *place, *start, *ref| {
        place.* = try a.alloc(Place, f.sections.len);
        start.* = try a.alloc(?SymId, f.sections.len);
        @memset(start.*, null);
        ref.* = try a.alloc(?Ref, f.symbols.len);
        @memset(ref.*, null);
        for (f.sections, place.*, 0..) |s, *p, i| {
            const pointers = for (f.fixups) |fix| {
                if (fix.section == i and fix.kind == Kind.abs64.tag()) break true;
            } else false;
            if (s.storage != .ordinary) return error.Unsupported;
            if (s.pc_table and (s.permissions != .read_only or pointers)) return error.InvalidImage;
            if (s.zero_fill != 0 and (s.bytes.len != 0 or pointers or s.permissions != .writable)) return error.Unsupported;
            const out: Out = if (s.pc_table) .kova_pc else switch (s.permissions) {
                .code => if (pointers) return error.InvalidImage else .text,
                .read_only => if (pointers) .data_const else .@"const",
                .writable => if (s.zero_fill != 0) .bss else .data,
            };
            const o = sections.getPtr(out);
            const alignment = s.alignment.toByteUnits();
            o.alignment = @max(o.alignment, @as(u8, @backingInt(s.alignment)));
            const offset = std.mem.alignForward(u64, o.size, alignment);
            p.* = .{ .out = out, .offset = offset };
            if (out != .bss) {
                // Code is padded with zeros, `udf`, as nothing runs into the padding.
                try o.bytes.appendNTimes(a, 0, offset - o.size);
                try o.bytes.appendSlice(a, s.bytes);
            }
            o.size = offset + s.bytes.len + s.zero_fill;
        }
    }

    // A symbol at the start of each fragment section: the C name a definition there has, else
    // its body's display name, else a temporary one.
    var globals: std.StringHashMapUnmanaged(SymId) = .empty;
    var bindings: image.NameMap(Ref) = .empty;
    for (fragments, places, starts, refs) |f, place, start, ref| for (f.symbols, 0..) |s, k| {
        const range = s.range() orelse continue;
        if (range.section >= f.sections.len) return error.InvalidImage;
        const sec = f.sections[range.section];
        const size = sec.bytes.len + sec.zero_fill;
        if (range.offset > size or range.size > size - range.offset) return error.InvalidImage;
        const qualified = switch (s.linkage) {
            .local => continue,
            .global, .exported => |d| d.name,
            .imported => unreachable,
        };
        const l = try names.external(names.context, a, qualified) orelse continue;
        // A second symbol in a fragment section would split its atom, and `ld` may strip or
        // move the part before it: a symbol inside it, or a second C name at its start, which
        // would leave the first an empty atom of its own.
        if (range.offset != 0 or start[range.section] != null) return error.Unsupported;
        const p = place[range.section];
        const name = try std.mem.concat(a, u8, &.{ names.prefix, l });
        const g = try globals.getOrPut(a, name);
        if (g.found_existing) return error.InvalidImage;
        const id = try add(a, &groups, .defined, .{ .name = name, .out = p.out, .offset = p.offset, .no_dead_strip = s.linkage == .exported });
        g.value_ptr.* = id;
        ref[k] = .{ .symbol = id };
        start[range.section] = id;
    };
    for (fragments, places, starts) |f, place, start| for (f.symbols) |s| {
        const n = switch (s.linkage) {
            .global, .exported => |d| d.name,
            else => continue,
        };
        const range = s.range().?;
        if (f.sections[range.section].permissions != .code or range.offset != 0 or start[range.section] != null) continue;
        // A body's local symbol is the name a debugger and a crash report show. It takes the
        // C names' prefix, as clang gives a `static` function's: a name starting with `l` or
        // `L` is the linker's own, which `ld` leaves out of the executable (`lexer::next`).
        display.clearRetainingCapacity();
        display.writer.writeAll(names.prefix) catch return error.OutOfMemory;
        @import("elf_names.zig").write(&display.writer, n) catch return error.OutOfMemory;
        start[range.section] = try add(a, &groups, .local, .{ .name = try a.dupe(u8, display.written()), .out = place[range.section].out, .offset = place[range.section].offset });
    };
    var temporary: u32 = 0;
    for (fragments, places, starts) |f, place, start| for (f.sections, place, start) |s, p, *id| {
        if (id.* != null or s.bytes.len + s.zero_fill == 0) continue;
        id.* = try add(a, &groups, .local, .{ .name = try std.fmt.allocPrint(a, "ltmp{d}", .{temporary}), .out = p.out, .offset = p.offset });
        temporary += 1;
    };
    for (fragments, starts, refs) |f, start, ref| for (f.symbols, ref) |s, *r| {
        if (r.* != null) continue;
        const range = s.range() orelse continue;
        // An empty section has no symbol: a fixup naming one is refused.
        r.* = if (start[range.section]) |id| .{ .symbol = id, .offset = @intCast(range.offset) } else null;
    };
    for (fragments, refs) |f, ref| for (f.symbols, ref) |s, r| switch (s.linkage) {
        .global, .exported => |d| {
            const b = try bindings.getOrPut(a, d.name);
            if (b.found_existing) return error.InvalidImage;
            b.value_ptr.* = r orelse return error.InvalidImage;
        },
        else => {},
    };
    // Imports: a definition of the image, else an undefined symbol by its C name.
    for (fragments, refs) |f, ref| for (f.symbols, ref) |s, *r| {
        if (s.linkage != .imported) continue;
        // Generated code imports functions only, never thread-local storage.
        if (s.storage != .ordinary) return error.InvalidImage;
        const n = s.linkage.imported;
        if (bindings.get(n)) |bound| {
            r.* = bound;
            continue;
        }
        const label = (try names.external(names.context, a, n)) orelse return error.InvalidImage;
        const name = try std.mem.concat(a, u8, &.{ names.prefix, label });
        const g = try globals.getOrPut(a, name);
        if (!g.found_existing) g.value_ptr.* = try add(a, &groups, .undefined, .{ .name = name });
        r.* = .{ .symbol = g.value_ptr.* };
    };

    for (fragments, places, starts, refs) |f, place, start, ref| for (f.fixups) |fix| {
        if (fix.section >= f.sections.len or fix.symbol >= f.symbols.len) return error.InvalidImage;
        const p = place[fix.section];
        const o = sections.getPtr(p.out);
        const len = f.sections[fix.section].bytes.len;
        const target = ref[fix.symbol] orelse return error.InvalidImage;
        const address = std.math.cast(u32, p.offset + fix.offset) orelse return error.Unsupported;
        const addend = fix.addend + target.offset;
        const external = target.symbol.group == .undefined;
        const kind = std.enums.fromInt(Kind, @backingInt(fix.kind)) orelse return error.Unsupported;
        const width: usize = switch (kind) {
            .abs64, .prel64 => 8,
            else => 4,
        };
        if (fix.offset > len or width > len - fix.offset) return error.InvalidImage;
        const field = o.bytes.items[address..][0..width];
        const instruction = width == 4 and kind != .prel32;
        if (instruction and p.out != .text) return error.InvalidImage;
        const word = std.mem.readInt(u32, field[0..4], .little);
        switch (kind) {
            .call26 => {
                if (external and addend != 0) return error.Unsupported;
                try paired(a, &o.relocs, address, addend, .{ .address = address, .symbol = target.symbol, .pcrel = true, .type = .ARM64_RELOC_BRANCH26 });
                std.mem.writeInt(u32, field[0..4], word & 0xfc000000, .little);
            },
            .adr_prel_pg_hi21, .adr_prel_pg_hi21_nc => {
                if (external and addend != 0) return error.Unsupported;
                try paired(a, &o.relocs, address, addend, .{ .address = address, .symbol = target.symbol, .pcrel = true, .type = if (external) .ARM64_RELOC_GOT_LOAD_PAGE21 else .ARM64_RELOC_PAGE21 });
                std.mem.writeInt(u32, field[0..4], word & 0x9f00001f, .little);
            },
            .add_abs_lo12_nc, .ldst8_abs_lo12_nc, .ldst16_abs_lo12_nc, .ldst32_abs_lo12_nc, .ldst64_abs_lo12_nc, .ldst128_abs_lo12_nc => {
                const cleared = word & ~@as(u32, 0xfff << 10);
                if (external) {
                    // `add xd, xn, #lo12` of a function elsewhere becomes `ldr xd, [xn, #lo12]` of
                    // its GOT slot.
                    if (kind != .add_abs_lo12_nc or addend != 0 or word & 0xffc00000 != 0x91000000) return error.Unsupported;
                    try o.relocs.append(a, .{ .address = address, .symbol = target.symbol, .type = .ARM64_RELOC_GOT_LOAD_PAGEOFF12 });
                    std.mem.writeInt(u32, field[0..4], 0xf9400000 | (cleared & 0x3ff), .little);
                } else {
                    try paired(a, &o.relocs, address, addend, .{ .address = address, .symbol = target.symbol, .type = .ARM64_RELOC_PAGEOFF12 });
                    std.mem.writeInt(u32, field[0..4], cleared, .little);
                }
            },
            .abs64 => {
                if (p.out == .text) return error.InvalidImage;
                try o.relocs.append(a, .{ .address = address, .symbol = target.symbol, .length = 3, .type = .ARM64_RELOC_UNSIGNED });
                std.mem.writeInt(i64, field[0..8], addend, .little);
            },
            .prel32, .prel64 => {
                // The target less the field's fragment section's start, plus the field's
                // bytes: the addend less the field's offset in that section.
                const length: u2 = if (kind == .prel64) 3 else 2;
                try o.relocs.append(a, .{ .address = address, .symbol = start[fix.section] orelse return error.InvalidImage, .length = length, .type = .ARM64_RELOC_SUBTRACTOR });
                try o.relocs.append(a, .{ .address = address, .symbol = target.symbol, .length = length, .type = .ARM64_RELOC_UNSIGNED });
                const value = addend - @as(i64, @intCast(fix.offset));
                if (kind == .prel64) std.mem.writeInt(i64, field[0..8], value, .little) else std.mem.writeInt(i32, field[0..4], std.math.cast(i32, value) orelse return error.Unsupported, .little);
            },
            else => return error.Unsupported,
        }
    };

    // Layout: header, load commands, each section's bytes at its address past them, then
    // relocations, symbols and their names.
    var present: std.ArrayList(Out) = .empty;
    var number: std.EnumArray(Out, u8) = .initFill(0);
    var address: std.EnumArray(Out, u64) = .initFill(0);
    var vm: u64 = 0;
    for (outs) |out| {
        const s = sections.get(out);
        if (s.size == 0) continue;
        vm = std.mem.alignForward(u64, vm, @as(u64, 1) << @intCast(s.alignment));
        address.set(out, vm);
        vm += s.size;
        try present.append(a, out);
        number.set(out, @intCast(present.items.len));
    }
    const commands = @sizeOf(macho.segment_command_64) + present.items.len * @sizeOf(macho.section_64) + @sizeOf(macho.build_version_command) + @sizeOf(macho.symtab_command) + @sizeOf(macho.dysymtab_command);
    const base = std.mem.alignForward(u64, @sizeOf(macho.mach_header_64) + commands, 16);
    var file_end: u64 = base;
    for (present.items) |out| if (out != .bss) {
        file_end = base + address.get(out) + sections.get(out).size;
    };
    var cursor = std.mem.alignForward(u64, file_end, 8);
    var reloff: std.EnumArray(Out, u64) = .initFill(0);
    for (present.items) |out| {
        reloff.set(out, cursor);
        cursor += 8 * sections.get(out).relocs.items.len;
    }
    const symoff = cursor;
    const counts: std.EnumArray(Group, u32) = .init(.{
        .local = @intCast(groups.get(.local).items.len),
        .defined = @intCast(groups.get(.defined).items.len),
        .undefined = @intCast(groups.get(.undefined).items.len),
    });
    const nsyms = counts.get(.local) + counts.get(.defined) + counts.get(.undefined);
    const stroff = symoff + @as(u64, nsyms) * @sizeOf(Nlist);
    var strings: std.ArrayList(u8) = .empty;
    try strings.append(a, 0);
    const symtab = try a.alloc(Nlist, nsyms);
    var i: usize = 0;
    for (std.enums.values(Group)) |group| for (groups.get(group).items) |s| {
        const strx: u32 = @intCast(strings.items.len);
        try strings.appendSlice(a, s.name);
        try strings.append(a, 0);
        symtab[i] = switch (group) {
            .undefined => .{ .strx = strx, .type = macho.N_UNDF | macho.N_EXT, .sect = 0, .desc = 0, .value = 0 },
            else => .{
                .strx = strx,
                .type = macho.N_SECT | @as(u8, if (group == .defined) macho.N_EXT else 0),
                .sect = number.get(s.out),
                .desc = if (s.no_dead_strip) macho.N_NO_DEAD_STRIP else 0,
                .value = address.get(s.out) + s.offset,
            },
        };
        i += 1;
    };
    try strings.appendNTimes(a, 0, std.mem.alignForward(usize, strings.items.len, 8) - strings.items.len);
    if (stroff + strings.items.len > std.math.maxInt(u32)) return error.Unsupported;

    try w.writeStruct(macho.mach_header_64{
        .cputype = macho.CPU_TYPE_ARM64,
        .cpusubtype = macho.CPU_SUBTYPE_ARM_ALL,
        .filetype = macho.MH_OBJECT,
        .ncmds = 4,
        .sizeofcmds = @intCast(commands),
        .flags = macho.MH_SUBSECTIONS_VIA_SYMBOLS,
    }, .little);
    try w.writeStruct(macho.segment_command_64{
        .cmdsize = @intCast(@sizeOf(macho.segment_command_64) + present.items.len * @sizeOf(macho.section_64)),
        .segname = @splat(0),
        .vmsize = vm,
        .fileoff = base,
        .filesize = file_end - base,
        .maxprot = .{ .READ = true, .WRITE = true, .EXEC = true },
        .initprot = .{ .READ = true, .WRITE = true, .EXEC = true },
        .nsects = @intCast(present.items.len),
    }, .little);
    for (present.items) |out| {
        const s = sections.get(out);
        try w.writeStruct(macho.section_64{
            .sectname = fixed(out.section()),
            .segname = fixed(out.segment()),
            .addr = address.get(out),
            .size = s.size,
            .offset = if (out == .bss) 0 else @intCast(base + address.get(out)),
            .@"align" = s.alignment,
            .reloff = if (s.relocs.items.len == 0) 0 else @intCast(reloff.get(out)),
            .nreloc = @intCast(s.relocs.items.len),
            .flags = out.flags(),
        }, .little);
    }
    try w.writeStruct(macho.build_version_command{
        .cmdsize = @sizeOf(macho.build_version_command),
        .platform = .MACOS,
        .minos = names.min_os,
        .sdk = names.min_os,
        .ntools = 0,
    }, .little);
    try w.writeStruct(macho.symtab_command{ .symoff = @intCast(symoff), .nsyms = nsyms, .stroff = @intCast(stroff), .strsize = @intCast(strings.items.len) }, .little);
    try w.writeStruct(macho.dysymtab_command{
        .ilocalsym = 0,
        .nlocalsym = counts.get(.local),
        .iextdefsym = counts.get(.local),
        .nextdefsym = counts.get(.defined),
        .iundefsym = counts.get(.local) + counts.get(.defined),
        .nundefsym = counts.get(.undefined),
    }, .little);
    var at: u64 = @sizeOf(macho.mach_header_64) + commands;
    for (present.items) |out| if (out != .bss) {
        const offset = base + address.get(out);
        try w.splatByteAll(0, offset - at);
        try w.writeAll(sections.get(out).bytes.items);
        at = offset + sections.get(out).size;
    };
    try w.splatByteAll(0, std.mem.alignForward(u64, at, 8) - at);
    for (present.items) |out| for (sections.get(out).relocs.items) |r| {
        const info: macho.relocation_info = .{
            .r_address = @intCast(r.address),
            .r_symbolnum = if (r.symbol) |s| final(counts, s) else r.addend,
            .r_pcrel = @intFromBool(r.pcrel),
            .r_length = r.length,
            .r_extern = @intFromBool(r.symbol != null),
            .r_type = @backingInt(r.type),
        };
        try w.writeInt(u64, @bitCast(info), .little);
    };
    for (symtab) |s| try w.writeStruct(s, .little);
    try w.writeAll(strings.items);
}

fn add(a: Allocator, groups: *std.EnumArray(Group, std.ArrayList(Symbol)), group: Group, s: Symbol) Allocator.Error!SymId {
    const list = groups.getPtr(group);
    try list.append(a, s);
    return .{ .group = group, .index = @intCast(list.items.len - 1) };
}

/// A symbol's index in the object's table: locals, then definitions, then the undefined.
fn final(counts: std.EnumArray(Group, u32), s: SymId) u24 {
    const before: u32 = switch (s.group) {
        .local => 0,
        .defined => counts.get(.local),
        .undefined => counts.get(.local) + counts.get(.defined),
    };
    return @intCast(before + s.index);
}

/// `r`, after an `ARM64_RELOC_ADDEND` of `addend` where it isn't 0: a branch's or a page's
/// field holds none of it.
fn paired(a: Allocator, relocs: *std.ArrayList(Reloc), address: u32, addend: i64, r: Reloc) Error!void {
    if (addend != 0) {
        const value = std.math.cast(i24, addend) orelse return error.Unsupported;
        try relocs.append(a, .{ .address = address, .symbol = null, .addend = @bitCast(value), .type = .ARM64_RELOC_ADDEND });
    }
    try relocs.append(a, r);
}

fn fixed(name: []const u8) [16]u8 {
    var out: [16]u8 = @splat(0);
    @memcpy(out[0..name.len], name);
    return out;
}

/// The object as `otool -rv` and `nm -m` show it: each section, its relocations and symbols.
fn dump(a: Allocator, bytes: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    const header = std.mem.bytesToValue(macho.mach_header_64, bytes[0..@sizeOf(macho.mach_header_64)]);
    try w.print("flags {x}\n", .{header.flags});
    var at: usize = @sizeOf(macho.mach_header_64);
    var sects: std.ArrayList(macho.section_64) = .empty;
    var symtab: macho.symtab_command = undefined;
    for (0..header.ncmds) |_| {
        const lc = std.mem.bytesToValue(macho.load_command, bytes[at..][0..@sizeOf(macho.load_command)]);
        switch (lc.cmd) {
            .SEGMENT_64 => {
                const seg = std.mem.bytesToValue(macho.segment_command_64, bytes[at..][0..@sizeOf(macho.segment_command_64)]);
                for (0..seg.nsects) |k| try sects.append(a, std.mem.bytesToValue(macho.section_64, bytes[at + @sizeOf(macho.segment_command_64) + k * @sizeOf(macho.section_64) ..][0..@sizeOf(macho.section_64)]));
            },
            .SYMTAB => symtab = std.mem.bytesToValue(macho.symtab_command, bytes[at..][0..@sizeOf(macho.symtab_command)]),
            .BUILD_VERSION => {
                const v = std.mem.bytesToValue(macho.build_version_command, bytes[at..][0..@sizeOf(macho.build_version_command)]);
                try w.print("macos {x}\n", .{v.minos});
            },
            else => {},
        }
        at += lc.cmdsize;
    }
    const syms = try a.alloc(Nlist, symtab.nsyms);
    for (syms, 0..) |*s, k| s.* = std.mem.bytesToValue(Nlist, bytes[symtab.symoff + k * @sizeOf(Nlist) ..][0..@sizeOf(Nlist)]);
    const name = struct {
        fn of(b: []const u8, t: macho.symtab_command, s: Nlist) []const u8 {
            return std.mem.sliceTo(b[t.stroff + s.strx ..], 0);
        }
    }.of;
    for (sects.items, 1..) |s, n| {
        try w.print("{s},{s} addr {x} size {x} align {d} flags {x}\n", .{ std.mem.sliceTo(&s.segname, 0), std.mem.sliceTo(&s.sectname, 0), s.addr, s.size, s.@"align", s.flags });
        if (s.flags & 0xff != macho.S_ZEROFILL) try w.print("  {x}\n", .{bytes[s.offset..][0..s.size]});
        for (0..s.nreloc) |k| {
            const r: macho.relocation_info = @bitCast(std.mem.readInt(u64, bytes[s.reloff + 8 * k ..][0..8], .little));
            const t: macho.reloc_type_arm64 = @fromBackingInt(@intCast(r.r_type));
            try w.print("  {x} {t} pcrel {d} length {d} ", .{ r.r_address, t, r.r_pcrel, r.r_length });
            if (r.r_extern == 1) try w.print("{s}\n", .{name(bytes, symtab, syms[r.r_symbolnum])}) else try w.print("addend {d}\n", .{@as(i24, @bitCast(r.r_symbolnum))});
        }
        for (syms) |s2| if (s2.sect == n) try w.print("  sym {x} {s}{s}{s}\n", .{ s2.value, name(bytes, symtab, s2), if (s2.type & macho.N_EXT != 0) " external" else "", if (s2.desc & macho.N_NO_DEAD_STRIP != 0) " no_dead_strip" else "" });
    }
    for (syms) |s| if (s.type == macho.N_UNDF | macho.N_EXT) try w.print("undefined {s}\n", .{name(bytes, symtab, s)});
    return out.written();
}

fn testExternal(_: *const anyopaque, _: Allocator, n: image.Name) image.Error!?[:0]const u8 {
    return if (std.mem.eql(u8, n.scope, "C") or std.mem.eql(u8, n.scope, "runtime")) n.spelling else null;
}

test "an object Apple's ld links: calls, pages, GOT loads, pointers and differences" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const word = struct {
        fn of(comptime words: []const u32) []const u8 {
            comptime var b: [4 * words.len]u8 = undefined;
            inline for (words, 0..) |x, k| std.mem.writeInt(u32, b[4 * k ..][0..4], x, .little);
            const out = b;
            return &out;
        }
    }.of;
    const f: image.Name = .{ .scope = "app", .spelling = "f" };
    const main: image.Fragment = .{
        .sections = &.{
            // bl ext; adrp x0, text+2; add x0, x0; adrp x1, kova_x; add x1, x1; bl f; ret
            .{ .permissions = .code, .alignment = .@"16", .bytes = word(&.{ 0x94000000, 0x90000000, 0x91000000, 0x90000001, 0x91000021, 0x94000000, 0xd65f03c0 }) },
            .{ .permissions = .read_only, .bytes = "xxhello\x00" },
            .{ .permissions = .read_only, .alignment = .@"8", .bytes = &(@as([8]u8, @splat(0)) ++ @as([8]u8, @splat(0))) },
        },
        .symbols = &.{
            .{ .linkage = .{ .exported = .{ .name = .{ .scope = "C", .spelling = "main" }, .range = .{ .section = 0, .size = 28 } } } },
            .{ .linkage = .{ .imported = .{ .scope = "C", .spelling = "ext" } } },
            .{ .linkage = .{ .local = .{ .section = 1, .offset = 2, .size = 6 } } },
            .{ .linkage = .{ .imported = .{ .scope = "runtime", .spelling = "kova_x" } } },
            .{ .linkage = .{ .imported = f } },
        },
        .fixups = &.{
            .{ .section = 0, .offset = 0, .symbol = 1, .kind = Kind.call26.tag() },
            .{ .section = 0, .offset = 4, .symbol = 2, .kind = Kind.adr_prel_pg_hi21.tag() },
            .{ .section = 0, .offset = 8, .symbol = 2, .kind = Kind.add_abs_lo12_nc.tag() },
            .{ .section = 0, .offset = 12, .symbol = 3, .kind = Kind.adr_prel_pg_hi21.tag() },
            .{ .section = 0, .offset = 16, .symbol = 3, .kind = Kind.add_abs_lo12_nc.tag() },
            .{ .section = 0, .offset = 20, .symbol = 4, .kind = Kind.call26.tag() },
            .{ .section = 2, .offset = 0, .symbol = 2, .kind = Kind.abs64.tag(), .addend = 1 },
            .{ .section = 2, .offset = 8, .symbol = 1, .kind = Kind.abs64.tag() },
        },
    };
    const callee: image.Fragment = .{
        .sections = &.{
            .{ .permissions = .code, .alignment = .@"16", .bytes = word(&.{0xd65f03c0}) },
            .{ .permissions = .read_only, .alignment = .@"4", .bytes = &@as([16]u8, @splat(0)), .pc_table = true },
            .{ .permissions = .writable, .alignment = .@"8", .zero_fill = 24 },
        },
        .symbols = &.{
            .{ .linkage = .{ .global = .{ .name = f, .range = .{ .section = 0, .size = 4 } } } },
            .{ .linkage = .{ .local = .{ .section = 0, .size = 0 } } },
        },
        .fixups = &.{
            .{ .section = 1, .offset = 0, .symbol = 1, .kind = Kind.prel32.tag() },
            .{ .section = 1, .offset = 8, .symbol = 0, .kind = Kind.prel32.tag(), .addend = 4 },
        },
    };
    var object: std.Io.Writer.Allocating = .init(a);
    try write(a, &.{ main, callee }, .{ .context = undefined, .external = testExternal }, &object.writer);
    try std.testing.expectEqualStrings(
        \\flags 2000
        \\macos e0400
        \\__TEXT,__text addr 0 size 24 align 4 flags 80000400
        \\  00000094000000900000009101000090210040f900000094c0035fd600000000c0035fd6
        \\  0 ARM64_RELOC_BRANCH26 pcrel 1 length 2 _ext
        \\  4 ARM64_RELOC_ADDEND pcrel 0 length 2 addend 2
        \\  4 ARM64_RELOC_PAGE21 pcrel 1 length 2 ltmp0
        \\  8 ARM64_RELOC_ADDEND pcrel 0 length 2 addend 2
        \\  8 ARM64_RELOC_PAGEOFF12 pcrel 0 length 2 ltmp0
        \\  c ARM64_RELOC_GOT_LOAD_PAGE21 pcrel 1 length 2 _kova_x
        \\  10 ARM64_RELOC_GOT_LOAD_PAGEOFF12 pcrel 0 length 2 _kova_x
        \\  14 ARM64_RELOC_BRANCH26 pcrel 1 length 2 _app.f
        \\  sym 20 _app.f
        \\  sym 0 _main external no_dead_strip
        \\__TEXT,__const addr 24 size 8 align 0 flags 0
        \\  787868656c6c6f00
        \\  sym 24 ltmp0
        \\__TEXT,__kova_pc addr 2c size 10 align 2 flags 8000000
        \\  0000000000000000fcffffff00000000
        \\  0 ARM64_RELOC_SUBTRACTOR pcrel 0 length 2 ltmp2
        \\  0 ARM64_RELOC_UNSIGNED pcrel 0 length 2 _app.f
        \\  8 ARM64_RELOC_SUBTRACTOR pcrel 0 length 2 ltmp2
        \\  8 ARM64_RELOC_UNSIGNED pcrel 0 length 2 _app.f
        \\  sym 2c ltmp2
        \\__DATA_CONST,__const addr 40 size 10 align 3 flags 0
        \\  03000000000000000000000000000000
        \\  0 ARM64_RELOC_UNSIGNED pcrel 0 length 3 ltmp0
        \\  8 ARM64_RELOC_UNSIGNED pcrel 0 length 3 _ext
        \\  sym 40 ltmp1
        \\__DATA,__bss addr 50 size 18 align 3 flags 1
        \\  sym 50 ltmp3
        \\undefined _ext
        \\undefined _kova_x
        \\
    , try dump(a, object.written()));
}

test "a second C name in a fragment section is refused, as it would split the section's atom" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Inside the section, and at its start beside another.
    for ([_]u64{ 4, 0 }) |offset| {
        const body: image.Fragment = .{
            .sections = &.{.{ .permissions = .code, .alignment = .@"4", .bytes = &.{ 0xc0, 0x03, 0x5f, 0xd6, 0xc0, 0x03, 0x5f, 0xd6 } }},
            .symbols = &.{
                .{ .linkage = .{ .exported = .{ .name = .{ .scope = "C", .spelling = "first" }, .range = .{ .section = 0, .size = 4 } } } },
                .{ .linkage = .{ .exported = .{ .name = .{ .scope = "C", .spelling = "second" }, .range = .{ .section = 0, .offset = offset, .size = 4 } } } },
            },
            .fixups = &.{},
        };
        var object: std.Io.Writer.Allocating = .init(a);
        try std.testing.expectError(error.Unsupported, write(a, &.{body}, .{ .context = undefined, .external = testExternal }, &object.writer));
    }
}

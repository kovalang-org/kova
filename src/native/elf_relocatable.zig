//! Linux ET_REL writer for selected code, x86-64 or arm64, not a linker. The caller
//! supplies the real C spellings at the ABI boundary; other qualified names
//! are object-local. The system linker binds all foreign objects/libraries.
//!
//! On arm64, an address the code takes of a C import goes through its GOT slot (`adrp` +
//! `ldr`), as x86-64's code does (`GOTPCREL`), whether or not the object defines it: a
//! position-independent executable, which Ubuntu's and Debian's compilers link by default,
//! can't reach a shared C library's function PC-relatively, and the linker refuses `adrp` +
//! `add` of one; a shared library's link refuses it of the library's own export too (one its
//! `c.h` declares), which a program may interpose. (The Mach-O writer loads only what the object
//! doesn't define: Apple's linker binds a dynamic library's own references to its definitions.)
const std = @import("std");
const elf = std.elf;
const image = @import("../image/image.zig");
const Kind = @import("x86_64/relocate.zig").Kind;
const Arm64 = @import("arm64/relocate.zig").Kind;
const Arch = @import("../target.zig").Arch;
const Allocator = std.mem.Allocator;
pub const Error = image.Error || std.Io.Writer.Error || error{InvalidImage};

pub const Names = struct {
    /// The architecture the fragments' code and relocation kinds are for.
    arch: Arch = .x86_64,
    context: *const anyopaque,
    external: *const fn (*const anyopaque, Allocator, image.Name) image.Error!?[:0]const u8,
};

const Section = struct {
    header: elf.Elf64_Shdr = std.mem.zeroes(elf.Elf64_Shdr),
    bytes: []const u8 = &.{},
    /// `bytes` copied, once an instruction of them is rewritten (`gotLoad`).
    own: []u8 = &.{},
};
const Sections = std.ArrayList(Section);
const shn_xindex = 0xffff;

fn str(a: Allocator, table: *std.ArrayList(u8), s: []const u8) Error!u32 {
    const index = std.math.cast(u32, table.items.len) orelse return error.Unsupported;
    try table.appendSlice(a, s);
    try table.append(a, 0);
    return index;
}

pub fn write(a: Allocator, fragments: []const image.Fragment, names: Names, w: *std.Io.Writer) Error!void {
    const pointer = switch (names.arch) {
        .x86_64 => Kind.abs64.tag(),
        .arm64 => Arm64.abs64.tag(),
    };
    var sections: Sections = .empty;
    try sections.append(a, .{});
    var shstr: std.ArrayList(u8) = .empty;
    var strings: std.ArrayList(u8) = .empty;
    try shstr.append(a, 0);
    try strings.append(a, 0);
    var syms: std.ArrayList(elf.Elf64_Sym) = .empty;
    try syms.append(a, std.mem.zeroes(elf.Elf64_Sym));
    const indexes = try a.alloc([]u32, fragments.len);
    const starts = try a.alloc(usize, fragments.len);
    var bindings: image.NameMap(u32) = .empty;
    for (fragments, indexes, starts) |f, *ids, *first| {
        ids.* = try a.alloc(u32, f.symbols.len);
        first.* = sections.items.len;
        for (f.sections, 0..) |s, i| {
            const relro = for (f.fixups) |fix| {
                if (fix.section == i and fix.kind == pointer) break true;
            } else false;
            if (relro and s.permissions == .code) return error.InvalidImage;
            if (s.zero_fill != 0 and (s.bytes.len != 0 or relro or s.permissions != .writable)) return error.Unsupported;
            const tls = s.storage == .thread_local;
            if (tls and s.permissions != .writable) return error.InvalidImage;
            // The PC table's rows, whose output section the system linker bounds with
            // `__start_kova_pc` and `__stop_kova_pc` (`runtime/core/trace.h`).
            if (s.pc_table and (s.permissions != .read_only or relro or tls)) return error.InvalidImage;
            const name = if (s.pc_table) "kova_pc" else if (tls) (if (s.zero_fill != 0) ".tbss" else ".tdata") else switch (s.permissions) {
                .code => ".text",
                .read_only => if (relro) ".data.rel.ro" else ".rodata",
                .writable => if (s.zero_fill != 0) ".bss" else ".data",
            };
            try sections.append(a, .{ .header = .{
                .sh_name = try str(a, &shstr, name),
                .sh_type = if (s.zero_fill != 0) elf.SHT_NOBITS else elf.SHT_PROGBITS,
                .sh_flags = elf.SHF_ALLOC | (if (tls) @as(u64, elf.SHF_TLS) else 0) | switch (s.permissions) {
                    .code => @as(u64, elf.SHF_EXECINSTR),
                    .read_only => if (relro) @as(u64, elf.SHF_WRITE) else 0,
                    .writable => @as(u64, elf.SHF_WRITE),
                },
                .sh_addr = 0,
                .sh_offset = 0,
                .sh_size = s.bytes.len + s.zero_fill,
                .sh_link = 0,
                .sh_info = 0,
                .sh_addralign = s.alignment.toByteUnits(),
                .sh_entsize = 0,
            }, .bytes = s.bytes });
        }
    }
    if (sections.items.len > std.math.maxInt(u32)) return error.Unsupported;
    var extended: std.ArrayList(u32) = .empty;
    var globals: std.StringHashMapUnmanaged(u32) = .empty;
    var display: std.Io.Writer.Allocating = .init(a);
    defer display.deinit();
    var first_global: u32 = undefined;
    for ([_]bool{ false, true }) |external| {
        if (external) first_global = @intCast(syms.items.len);
        for (fragments, indexes, starts) |f, ids, first| for (f.symbols, ids) |s, *id| {
            const range = s.range() orelse continue;
            if (range.section >= f.sections.len) return error.InvalidImage;
            const section = first + range.section;
            const header = sections.items[section].header;
            if (range.offset > header.sh_size or range.size > header.sh_size - range.offset) return error.InvalidImage;
            const qualified: ?image.Name = switch (s.linkage) {
                .local => null,
                .global, .exported => |d| d.name,
                .imported => unreachable,
            };
            const label = if (qualified) |n| try externalName(names, a, n) else null;
            if ((label != null) != external) continue;
            id.* = @intCast(syms.items.len);
            if (qualified) |n| {
                const entry = try bindings.getOrPut(a, n);
                if (entry.found_existing) return error.InvalidImage;
                entry.value_ptr.* = id.*;
            }
            if (label) |l| {
                const entry = try globals.getOrPut(a, l);
                if (entry.found_existing) return error.InvalidImage;
                entry.value_ptr.* = id.*;
            }
            const code = header.sh_flags & elf.SHF_EXECINSTR != 0;
            const spelling: ?[]const u8 = if (label) |l| l else local: {
                if (!code) break :local null;
                const n = qualified orelse break :local null;
                display.clearRetainingCapacity();
                @import("../image/elf_names.zig").write(&display.writer, n) catch return error.OutOfMemory;
                break :local display.written();
            };
            const shndx: u16 = if (section < elf.SHN_LORESERVE) @intCast(section) else extended_index: {
                // The companion table has a zero word for each unescaped symbol.
                @memset(try extended.addManyAsSlice(a, syms.items.len - extended.items.len), 0);
                try extended.append(a, @intCast(section));
                break :extended_index shn_xindex;
            };
            try syms.append(a, .{
                .st_name = if (spelling) |l| try str(a, &strings, l) else 0,
                .st_value = range.offset,
                .st_size = range.size,
                .st_shndx = shndx,
                .st_other = 0,
                .st_info = (if (external) @as(u8, elf.STB_GLOBAL) << 4 else 0) | (if (s.storage == .thread_local) @as(u8, elf.STT_TLS) else if (code) elf.STT_FUNC else elf.STT_OBJECT),
            });
        };
    }
    for (fragments, indexes) |f, ids| for (f.symbols, ids) |s, *id| {
        if (s.linkage != .imported) continue;
        // Generated code imports functions and the hash seed's word, never thread-local storage.
        if (s.storage != .ordinary) return error.InvalidImage;
        const n = s.linkage.imported;
        if (bindings.get(n)) |bound| {
            id.* = bound;
            continue;
        }
        const label = (try externalName(names, a, n)) orelse return error.InvalidImage;
        const g = try globals.getOrPut(a, label);
        if (!g.found_existing) {
            g.value_ptr.* = @intCast(syms.items.len);
            try syms.append(a, .{
                .st_name = try str(a, &strings, label),
                .st_value = 0,
                .st_size = 0,
                .st_shndx = 0,
                .st_other = 0,
                .st_info = (@as(u8, elf.STB_GLOBAL) << 4) | elf.STT_NOTYPE,
            });
        }
        id.* = g.value_ptr.*;
    };

    const symtab = try appendSection(a, &sections, &shstr, ".symtab", elf.SHT_SYMTAB, std.mem.sliceAsBytes(syms.items), 8);
    const strtab = try appendSection(a, &sections, &shstr, ".strtab", elf.SHT_STRTAB, strings.items, 1);
    sections.items[symtab].header.sh_link = strtab;
    sections.items[symtab].header.sh_info = first_global;
    sections.items[symtab].header.sh_entsize = @sizeOf(elf.Elf64_Sym);
    if (extended.items.len != 0) {
        @memset(try extended.addManyAsSlice(a, syms.items.len - extended.items.len), 0);
        const index = try appendSection(a, &sections, &shstr, ".symtab_shndx", elf.SHT_SYMTAB_SHNDX, std.mem.sliceAsBytes(extended.items), 4);
        sections.items[index].header.sh_link = symtab;
        sections.items[index].header.sh_entsize = @sizeOf(u32);
    }
    for (fragments, indexes, starts) |f, ids, first| {
        const rels = try a.alloc(std.ArrayList(elf.Elf64_Rela), f.sections.len);
        @memset(rels, .empty);
        for (f.fixups) |fix| {
            if (fix.section >= rels.len or fix.symbol >= ids.len) return error.InvalidImage;
            var ty, const width = try relocation(names.arch, fix.kind);
            const len = f.sections[fix.section].bytes.len;
            if (fix.offset > len or width > len - fix.offset) return error.InvalidImage;
            const symbol = ids[fix.symbol];
            if (names.arch == .arm64 and f.symbols[fix.symbol].linkage == .imported and syms.items[symbol].st_info >> 4 == elf.STB_GLOBAL)
                ty = try gotLoad(a, &sections.items[first + fix.section], fix, ty);
            try rels[fix.section].append(a, .{ .r_offset = fix.offset, .r_info = (@as(u64, symbol) << 32) | ty, .r_addend = fix.addend });
        }
        for (rels, first..) |r, section| {
            if (r.items.len == 0) continue;
            const name = std.mem.sliceTo(shstr.items[sections.items[section].header.sh_name..], 0);
            const label = try std.mem.concat(a, u8, &.{ ".rela", name });
            const index = try appendSection(a, &sections, &shstr, label, elf.SHT_RELA, std.mem.sliceAsBytes(r.items), 8);
            sections.items[index].header.sh_link = symtab;
            sections.items[index].header.sh_info = @intCast(section);
            sections.items[index].header.sh_flags = elf.SHF_INFO_LINK;
            sections.items[index].header.sh_entsize = @sizeOf(elf.Elf64_Rela);
        }
    }
    _ = try appendSection(a, &sections, &shstr, ".note.GNU-stack", elf.SHT_PROGBITS, &.{}, 1);
    const shindex = try appendSection(a, &sections, &shstr, ".shstrtab", elf.SHT_STRTAB, &.{}, 1);
    sections.items[shindex].bytes = shstr.items;
    sections.items[shindex].header.sh_size = shstr.items.len;
    // The section count and the names' section index escape independently.
    const extended_count = sections.items.len >= elf.SHN_LORESERVE;
    const extended_names = shindex >= elf.SHN_LORESERVE;
    if (extended_count) sections.items[0].header.sh_size = sections.items.len;
    if (extended_names) sections.items[0].header.sh_link = shindex;

    var cursor: usize = @sizeOf(elf.Elf64_Ehdr);
    for (sections.items[1..]) |*s| {
        cursor = std.mem.alignForward(usize, cursor, s.header.sh_addralign);
        s.header.sh_offset = cursor;
        cursor += s.bytes.len;
    }
    const shoff = std.mem.alignForward(usize, cursor, 8);
    const header: elf.Elf64_Ehdr = .{
        .e_ident = .{ 0x7f, 'E', 'L', 'F', 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        .e_type = .REL,
        .e_machine = switch (names.arch) {
            .x86_64 => .X86_64,
            .arm64 => .AARCH64,
        },
        .e_version = 1,
        .e_entry = 0,
        .e_phoff = 0,
        .e_shoff = shoff,
        .e_flags = 0,
        .e_ehsize = @sizeOf(elf.Elf64_Ehdr),
        .e_phentsize = 0,
        .e_phnum = 0,
        .e_shentsize = @sizeOf(elf.Elf64_Shdr),
        .e_shnum = if (extended_count) 0 else @intCast(sections.items.len),
        .e_shstrndx = if (extended_names) shn_xindex else @intCast(shindex),
    };
    // The only selected object target and supported host are little endian.
    try w.writeAll(std.mem.asBytes(&header));
    cursor = @sizeOf(elf.Elf64_Ehdr);
    for (sections.items[1..]) |s| {
        try w.splatByteAll(0, s.header.sh_offset - cursor);
        try w.writeAll(s.bytes);
        cursor = s.header.sh_offset + s.bytes.len;
    }
    try w.splatByteAll(0, shoff - cursor);
    for (sections.items) |s| try w.writeAll(std.mem.asBytes(&s.header));
}

/// `n`'s spelling in the linker's namespace, null for an object-local name. A global symbol
/// without a name is malformed: GNU ld 2.42 refuses the whole object ("corrupt symbol table").
fn externalName(names: Names, a: Allocator, n: image.Name) Error!?[:0]const u8 {
    const label = (try names.external(names.context, a, n)) orelse return null;
    return if (label.len == 0) error.InvalidImage else label;
}

/// The ELF relocation type of a fixup kind of `arch`, and the width of its field.
fn relocation(arch: Arch, kind: image.Kind) error{Unsupported}!struct { u32, usize } {
    switch (arch) {
        .x86_64 => return switch (@backingInt(kind)) {
            @backingInt(Kind.rel32) => .{ 2, 4 }, // R_X86_64_PC32
            @backingInt(Kind.plt32) => .{ 4, 4 },
            @backingInt(Kind.got_pc32) => .{ 9, 4 },
            @backingInt(Kind.abs64) => .{ 1, 8 },
            @backingInt(Kind.thread_pointer32) => .{ 23, 4 }, // R_X86_64_TPOFF32
            else => error.Unsupported,
        },
        .arm64 => {
            const R = elf.R_AARCH64;
            const k = std.enums.fromInt(Arm64, @backingInt(kind)) orelse return error.Unsupported;
            const r: R, const width: usize = switch (k) {
                .call26 => .{ .CALL26, 4 },
                .adr_prel_pg_hi21 => .{ .ADR_PREL_PG_HI21, 4 },
                .adr_prel_pg_hi21_nc => .{ .ADR_PREL_PG_HI21_NC, 4 },
                .add_abs_lo12_nc => .{ .ADD_ABS_LO12_NC, 4 },
                .condbr19 => .{ .CONDBR19, 4 },
                .tstbr14 => .{ .TSTBR14, 4 },
                .ldst8_abs_lo12_nc => .{ .LDST8_ABS_LO12_NC, 4 },
                .ldst16_abs_lo12_nc => .{ .LDST16_ABS_LO12_NC, 4 },
                .ldst32_abs_lo12_nc => .{ .LDST32_ABS_LO12_NC, 4 },
                .ldst64_abs_lo12_nc => .{ .LDST64_ABS_LO12_NC, 4 },
                .ldst128_abs_lo12_nc => .{ .LDST128_ABS_LO12_NC, 4 },
                .abs64 => .{ .ABS64, 8 },
                .abs32 => .{ .ABS32, 4 },
                .prel32 => .{ .PREL32, 4 },
                .prel64 => .{ .PREL64, 8 },
                // Generated code imports no thread-local storage.
                .tlsle_add_tprel_hi12, .tlsle_add_tprel_lo12_nc => return error.Unsupported,
                // Mach-O's alone.
                .got_load_page21, .got_load_pageoff12, .tlvp_load_page21, .tlvp_load_pageoff12 => return error.Unsupported,
            };
            return .{ @backingInt(r), width };
        },
    }
}

/// The relocation type `ty`, of `fix` in `section`, of arm64 code against a C import, defined
/// elsewhere or exported here: an `adrp` of its page becomes one of its GOT slot's page, and
/// the `add` of its offset in the page a 64-bit `ldr` of the slot. A branch or a pointer in data is the
/// linker's to bind (a PLT entry, a dynamic relocation) and stays. Generated code reads no
/// data of another object: a load or store of one is refused, as its `adrp` now names the slot.
fn gotLoad(a: Allocator, section: *Section, fix: image.Fixup, ty: u32) Error!u32 {
    const R = elf.R_AARCH64;
    switch (@as(R, @fromBackingInt(ty))) {
        .ADR_PREL_PG_HI21, .ADR_PREL_PG_HI21_NC => {
            if (fix.addend != 0) return error.Unsupported;
            return @backingInt(R.ADR_GOT_PAGE);
        },
        .ADD_ABS_LO12_NC => {
            if (fix.addend != 0) return error.Unsupported;
            if (section.own.len == 0) {
                section.own = try a.dupe(u8, section.bytes);
                section.bytes = section.own;
            }
            const field = section.own[fix.offset..][0..4];
            const word = std.mem.readInt(u32, field, .little);
            // `add xd, xn, #imm12`, 64 bits, unshifted, as `ldr xd, [xn, #0]`.
            if (word & 0xffc00000 != 0x91000000) return error.Unsupported;
            std.mem.writeInt(u32, field, 0xf9400000 | (word & 0x3ff), .little);
            return @backingInt(R.LD64_GOT_LO12_NC);
        },
        .LDST8_ABS_LO12_NC, .LDST16_ABS_LO12_NC, .LDST32_ABS_LO12_NC, .LDST64_ABS_LO12_NC, .LDST128_ABS_LO12_NC => return error.Unsupported,
        else => return ty,
    }
}

fn appendSection(a: Allocator, sections: *Sections, shstr: *std.ArrayList(u8), name: []const u8, kind: u32, bytes: []const u8, alignment: u64) Error!u32 {
    const i = std.math.cast(u32, sections.items.len) orelse return error.Unsupported;
    var section: Section = .{ .bytes = bytes };
    section.header.sh_name = try str(a, shstr, name);
    section.header.sh_type = kind;
    section.header.sh_addralign = alignment;
    section.header.sh_size = bytes.len;
    try sections.append(a, section);
    return i;
}

test "arm64 code takes the address of a C import from its GOT slot, one the object defines too" {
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
    const external = struct {
        fn of(_: *const anyopaque, _: Allocator, n: image.Name) image.Error!?[:0]const u8 {
            return if (std.mem.eql(u8, n.scope, "C")) n.spelling else null;
        }
    }.of;
    const code = [_]u32{ 0x90000000, 0x91000000, 0x90000021, 0x91000421, 0x90000002, 0x91000042, 0x94000000, 0xd65f03c0 };
    const body: image.Fragment = .{
        // adrp x0, free; add x0, x0; adrp x1, own; add x1, x1; adrp x2, main; add x2, x2; bl free; ret
        .sections = &.{.{ .permissions = .code, .alignment = .@"4", .bytes = word(&code) }},
        .symbols = &.{
            .{ .linkage = .{ .exported = .{ .name = .init("C", "main"), .range = .{ .section = 0, .size = 32 } } } },
            .{ .linkage = .{ .imported = .init("C", "free") } },
            .{ .linkage = .{ .local = .{ .section = 0, .offset = 28, .size = 4 } } },
            // The object's own export, declared as a C import: a shared library's link may not
            // bind it here, as a program can interpose it.
            .{ .linkage = .{ .imported = .init("C", "main") } },
        },
        .fixups = &.{
            .{ .section = 0, .offset = 0, .symbol = 1, .kind = Arm64.adr_prel_pg_hi21.tag() },
            .{ .section = 0, .offset = 4, .symbol = 1, .kind = Arm64.add_abs_lo12_nc.tag() },
            .{ .section = 0, .offset = 8, .symbol = 2, .kind = Arm64.adr_prel_pg_hi21.tag() },
            .{ .section = 0, .offset = 12, .symbol = 2, .kind = Arm64.add_abs_lo12_nc.tag() },
            .{ .section = 0, .offset = 16, .symbol = 3, .kind = Arm64.adr_prel_pg_hi21.tag() },
            .{ .section = 0, .offset = 20, .symbol = 3, .kind = Arm64.add_abs_lo12_nc.tag() },
            .{ .section = 0, .offset = 24, .symbol = 1, .kind = Arm64.call26.tag() },
        },
    };
    var object: std.Io.Writer.Allocating = .init(a);
    try write(a, &.{body}, .{ .arch = .arm64, .context = undefined, .external = external }, &object.writer);
    const bytes = object.written();
    const header = std.mem.bytesAsValue(elf.Elf64_Ehdr, bytes[0..@sizeOf(elf.Elf64_Ehdr)]);
    const headers = std.mem.bytesAsSlice(elf.Elf64_Shdr, bytes[header.e_shoff..][0 .. header.e_shnum * @sizeOf(elf.Elf64_Shdr)]);
    const names = bytes[headers[header.e_shstrndx].sh_offset..];
    var text: []const u8 = &.{};
    var types: std.ArrayList(elf.R_AARCH64) = .empty;
    for (headers) |h| {
        const name = std.mem.sliceTo(names[h.sh_name..], 0);
        const content = bytes[h.sh_offset..][0..h.sh_size];
        if (std.mem.eql(u8, name, ".text")) text = content;
        if (std.mem.eql(u8, name, ".rela.text")) for (std.mem.bytesAsSlice(elf.Elf64_Rela, content)) |r|
            try types.append(a, @fromBackingInt(@as(u32, @truncate(r.r_info))));
    }
    try std.testing.expectEqualSlices(elf.R_AARCH64, &.{ .ADR_GOT_PAGE, .LD64_GOT_LO12_NC, .ADR_PREL_PG_HI21, .ADD_ABS_LO12_NC, .ADR_GOT_PAGE, .LD64_GOT_LO12_NC, .CALL26 }, types.items);
    // `add x0, x0, #0` became `ldr x0, [x0]`, and x2's too; the rest is as written.
    try std.testing.expectEqualSlices(u8, word(&.{ code[0], 0xf9400000, code[2], code[3], code[4], 0xf9400042, code[6], code[7] }), text);
    // A load from another object's data is refused: its `adrp` would name the GOT slot.
    var load = body;
    load.fixups = &.{
        .{ .section = 0, .offset = 0, .symbol = 1, .kind = Arm64.adr_prel_pg_hi21.tag() },
        .{ .section = 0, .offset = 4, .symbol = 1, .kind = Arm64.ldst64_abs_lo12_nc.tag() },
    };
    var refused: std.Io.Writer.Allocating = .init(a);
    try std.testing.expectError(error.Unsupported, write(a, &.{load}, .{ .arch = .arm64, .context = undefined, .external = external }, &refused.writer));
}

test "ET_REL extends the count, names and symbol section indexes independently" {
    const t = std.testing;
    const reader = @import("elf_object.zig");
    const external = struct {
        fn of(_: *const anyopaque, _: Allocator, n: image.Name) image.Error!?[:0]const u8 {
            return n.spelling;
        }
    }.of;
    const reserve = elf.SHN_LORESERVE;
    for ([_]usize{ reserve - 5, reserve - 4, reserve - 3, 0x10000 }) |n| {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const sections = try a.alloc(image.Section, n);
        @memset(sections, .{ .permissions = .code, .bytes = &.{} });
        const symbols: []const image.Symbol = if (n >= reserve) &.{
            .{ .linkage = .{ .local = .{ .section = reserve - 2, .size = 0 } } },
            .{ .linkage = .{ .local = .{ .section = reserve - 1, .size = 0 } } },
            .{ .linkage = .{ .local = .{ .section = elf.SHN_ABS - 1, .size = 0 } } },
            .{ .linkage = .{ .local = .{ .section = elf.SHN_COMMON - 1, .size = 0 } } },
            .{ .linkage = .{ .local = .{ .section = n - 1, .size = 0 } } },
            .{ .linkage = .{ .imported = .init("C", "other") } },
        } else &.{};
        var object: std.Io.Writer.Allocating = .init(a);
        try write(a, &.{.{ .sections = sections, .symbols = symbols }}, .{ .context = undefined, .external = external }, &object.writer);
        const bytes = object.written();
        const p = try reader.parse(a, bytes);
        const count = n + @as(usize, if (symbols.len != 0) 6 else 5);
        try t.expectEqual(count, p.headers.len);
        try t.expectEqual(count - 1, p.shstrndx);
        try t.expectEqual(@as(u16, if (count >= reserve) 0 else @intCast(count)), std.mem.readInt(u16, p.header[60..62], .little));
        try t.expectEqual(@as(u16, if (count - 1 >= reserve) shn_xindex else @intCast(count - 1)), std.mem.readInt(u16, p.header[62..64], .little));
        try t.expectEqual(if (count >= reserve) count else 0, p.headers[0].size);
        try t.expectEqual(if (count - 1 >= reserve) count - 1 else 0, p.headers[0].link);
        if (symbols.len == 0) continue;
        const x = p.headers[n + 3];
        try t.expectEqual(elf.SHT_SYMTAB_SHNDX, x.kind);
        try t.expectEqual(p.symtab.?, x.link);
        try t.expectEqual(4, x.alignment);
        try t.expectEqual(4, x.entsize);
        try t.expectEqual(28, x.size);
        const o = try reader.read(a, bytes);
        for (o.fragment.symbols[1..][0..5], symbols[0..5]) |read, written| {
            try t.expectEqual(written.linkage.local.section, read.linkage.local.section);
        }
        const row = bytes[x.offset + 8 ..][0..4];
        for ([_]u32{ 0, @intCast(count) }) |bad| {
            std.mem.writeInt(u32, row, bad, .little);
            try t.expectError(error.InvalidObject, reader.parse(a, bytes));
        }
        std.mem.writeInt(u32, row, reserve, .little);
        std.mem.writeInt(u32, bytes[x.offset..][0..4], reserve, .little);
        try t.expectError(error.InvalidObject, reader.parse(a, bytes));
    }
}

test "a global without a name is refused, a local without one is written" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const external = struct {
        fn of(_: *const anyopaque, _: Allocator, n: image.Name) image.Error!?[:0]const u8 {
            return if (std.mem.eql(u8, n.scope, "C")) n.spelling else null;
        }
    }.of;
    const names: Names = .{ .context = undefined, .external = external };
    const nameless: image.Name = .init("C", "");
    const code = [_]u8{0xc3}; // ret
    const local: image.Symbol = .{ .linkage = .{ .local = .{ .section = 0, .size = 1 } } };
    var f: image.Fragment = .{
        .sections = &.{.{ .permissions = .code, .bytes = &code }},
        .symbols = &.{local},
    };
    var object: std.Io.Writer.Allocating = .init(a);
    try write(a, &.{f}, names, &object.writer);
    for ([_]image.Symbol{
        .{ .linkage = .{ .imported = nameless } },
        .{ .linkage = .{ .global = .{ .name = nameless, .range = .{ .section = 0, .size = 1 } } } },
    }) |global| {
        f.symbols = &.{ local, global };
        object.clearRetainingCapacity();
        try std.testing.expectError(error.InvalidImage, write(a, &.{f}, names, &object.writer));
    }
}

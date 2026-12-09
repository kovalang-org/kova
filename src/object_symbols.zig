//! The external symbols of a compiled object, ELF or Mach-O, by C name and what the object
//! does with each: what checks of the program's C names read, before the link.

const std = @import("std");
const Allocator = std.mem.Allocator;
const elf = std.elf;
const macho = std.macho;
const elf_object = @import("native/elf_object.zig");
const macho_object = @import("native/macho_object.zig");

pub const Error = error{InvalidObject} || Allocator.Error;

/// An external symbol of an object: what the object does with its name.
pub const Symbol = struct {
    name: []const u8,
    kind: Kind,

    pub const Kind = enum {
        /// A reference to a definition elsewhere.
        undefined,
        /// A tentative definition (C's `int x;` under `-fcommon`), merged with others.
        common,
        /// A definition another one replaces at the link.
        weak,
        strong,
    };
};

/// The external symbols of `bytes`, a relocatable ELF64 little-endian object or a 64-bit
/// Mach-O one; `error.InvalidObject` for anything else or a malformed one. Names point into
/// `bytes`.
pub fn object(a: Allocator, bytes: []const u8) Error![]const Symbol {
    if (bytes.len >= 4 and std.mem.readInt(u32, bytes[0..4], .little) == macho.MH_MAGIC_64) return machoObject(a, bytes);
    return elfObject(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.InvalidObject,
    };
}

/// A 64-bit Mach-O object's symbols with `N_EXT`, private externs (`N_PEXT`, hidden)
/// included, as the static link of an image binds them alike, read as the linker reads the
/// object (`macho_object.parse`). A C name is its symbol without the `_` Mach-O puts before
/// it; a symbol without one, as an assembler label, is no C name.
fn machoObject(a: Allocator, bytes: []const u8) Error![]const Symbol {
    const parsed = macho_object.parse(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.InvalidObject,
    };
    var out: std.ArrayList(Symbol) = .empty;
    for (parsed.nlists) |n| {
        if (n.type & macho.N_STAB != 0 or n.type & macho.N_EXT == 0) continue;
        const spelling = macho_object.spellingAt(parsed.strings, n.strx) catch return error.InvalidObject;
        const name = std.mem.cutPrefix(u8, spelling, "_") orelse continue;
        // An undefined symbol with a value is a common one of that size; a prebound one
        // (`N_PBUD`) is undefined too, its value an address.
        const kind: Symbol.Kind = switch (n.type & macho.N_TYPE) {
            macho.N_UNDF => if (n.value != 0) .common else .undefined,
            macho.N_PBUD => .undefined,
            else => if (n.desc & macho.N_WEAK_DEF != 0) .weak else .strong,
        };
        try out.append(a, .{ .name = name, .kind = kind });
    }
    return out.toOwnedSlice(a);
}

/// A relocatable ELF object's symbols that aren't local, read as the linker reads the object
/// (`elf_object.parse`).
fn elfObject(a: Allocator, bytes: []const u8) ![]const Symbol {
    const parsed = try elf_object.parse(a, bytes);
    var out: std.ArrayList(Symbol) = .empty;
    for (parsed.symbols) |s| {
        // Hidden and internal visibility leave a symbol global, as two definitions of one
        // still clash at the link.
        if (s.bind == elf.STB_LOCAL) continue;
        try out.append(a, .{
            .name = try elf_object.string(parsed.strings, s.name),
            .kind = switch (s.shndx) {
                elf.SHN_UNDEF => .undefined,
                elf.SHN_COMMON => .common,
                // `STB_GNU_UNIQUE`, which the link merges as it does a weak one.
                else => if (s.bind == elf.STB_GLOBAL) .strong else .weak,
            },
        });
    }
    return out.toOwnedSlice(a);
}

/// A relocatable object of `class` and `endian`: the header, the strings, the symbols, and
/// three section headers (none, `.strtab`, `.symtab`), each symbol a name in `strings`, its
/// binding, visibility and section.
fn testElf(a: Allocator, comptime is_64: bool, endian: std.lang.Endian, strings: []const u8, symbols: []const TestSym) ![]u8 {
    const Ehdr = if (is_64) elf.Elf64_Ehdr else elf.Elf32_Ehdr;
    const Shdr = if (is_64) elf.Elf64_Shdr else elf.Elf32_Shdr;
    const Sym = if (is_64) elf.Elf64_Sym else elf.Elf32_Sym;
    var file: std.Io.Writer.Allocating = .init(a);
    const w = &file.writer;
    const stroff = @sizeOf(Ehdr);
    const symoff = stroff + strings.len;
    const shoff = symoff + symbols.len * @sizeOf(Sym);
    var ident: [elf.EI.NIDENT]u8 = @splat(0);
    ident[0..4].* = elf.MAGIC.*;
    ident[elf.EI.CLASS] = if (is_64) elf.ELFCLASS64 else elf.ELFCLASS32;
    ident[elf.EI.DATA] = if (endian == .little) elf.ELFDATA2LSB else elf.ELFDATA2MSB;
    ident[elf.EI.VERSION] = 1;
    try w.writeStruct(Ehdr{
        .e_ident = ident,
        .e_type = .REL,
        .e_machine = .X86_64,
        .e_version = 1,
        .e_entry = 0,
        .e_phoff = 0,
        .e_shoff = @intCast(shoff),
        .e_flags = 0,
        .e_ehsize = @sizeOf(Ehdr),
        .e_phentsize = 0,
        .e_phnum = 0,
        .e_shentsize = @sizeOf(Shdr),
        .e_shnum = 3,
        .e_shstrndx = 0,
    }, endian);
    try w.writeAll(strings);
    for (symbols) |s| {
        var sym = std.mem.zeroes(Sym);
        sym.st_name = @intCast(std.mem.indexOf(u8, strings, s.name).?);
        sym.st_info = @as(u8, s.bind) << 4;
        sym.st_other = @backingInt(s.visibility);
        sym.st_shndx = s.section;
        try w.writeStruct(sym, endian);
    }
    var section = std.mem.zeroes(Shdr);
    try w.writeStruct(section, endian);
    section.sh_type = elf.SHT_STRTAB;
    section.sh_offset = @intCast(stroff);
    section.sh_size = @intCast(strings.len);
    try w.writeStruct(section, endian);
    section.sh_type = elf.SHT_SYMTAB;
    section.sh_offset = @intCast(symoff);
    section.sh_size = @intCast(symbols.len * @sizeOf(Sym));
    section.sh_link = 1;
    section.sh_entsize = @sizeOf(Sym);
    try w.writeStruct(section, endian);
    return file.toOwnedSlice();
}

const TestSym = struct { name: []const u8, bind: u4 = elf.STB_GLOBAL, visibility: elf.STV = .DEFAULT, section: u16 = 1 };

test elfObject {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = std.testing;
    const strings = "\x00local\x00strong\x00used\x00shared\x00weak\x00unique\x00hidden\x00internal\x00absolute\x00";
    const symbols = [_]TestSym{
        .{ .name = "\x00", .bind = elf.STB_LOCAL, .section = 0 },
        .{ .name = "local", .bind = elf.STB_LOCAL },
        .{ .name = "strong" },
        .{ .name = "used", .section = elf.SHN_UNDEF },
        .{ .name = "shared", .section = elf.SHN_COMMON },
        .{ .name = "weak", .bind = elf.STB_WEAK },
        .{ .name = "unique", .bind = elf.STB_GNU_UNIQUE },
        .{ .name = "hidden", .visibility = .HIDDEN },
        .{ .name = "internal", .visibility = .INTERNAL },
        .{ .name = "absolute", .section = elf.SHN_ABS },
    };
    const want = [_]Symbol{
        .{ .name = "strong", .kind = .strong },
        .{ .name = "used", .kind = .undefined },
        .{ .name = "shared", .kind = .common },
        .{ .name = "weak", .kind = .weak },
        .{ .name = "unique", .kind = .weak },
        .{ .name = "hidden", .kind = .strong },
        .{ .name = "internal", .kind = .strong },
        .{ .name = "absolute", .kind = .strong },
    };
    const bytes = try testElf(a, true, .little, strings, &symbols);
    const got = try object(a, bytes);
    try T.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try T.expectEqualStrings(w.name, g.name);
        try T.expectEqual(w.kind, g.kind);
    }
    // Each cut short fails without reading past it: the section headers come last.
    for (0..bytes.len) |end| try T.expectError(error.InvalidObject, object(a, bytes[0..end]));
    // A 32-bit or big-endian object is for a target kova doesn't build for.
    try T.expectError(error.InvalidObject, object(a, try testElf(a, false, .little, strings, &symbols)));
    try T.expectError(error.InvalidObject, object(a, try testElf(a, true, .big, strings, &symbols)));
    const shoff = bytes.len - 3 * 64;
    const symoff = 64 + strings.len;
    const Patch = struct { at: usize, value: u64, len: u8 = 8 };
    for ([_]Patch{
        .{ .at = 16, .value = @backingInt(elf.ET.EXEC), .len = 2 }, // not relocatable
        .{ .at = 40, .value = std.math.maxInt(u64) }, // `e_shoff` past the end
        .{ .at = 40, .value = shoff + 1 }, // the last section header past the end
        .{ .at = 60, .value = 4, .len = 2 }, // `e_shnum`, one section past the end
        .{ .at = shoff + 64 + 24, .value = bytes.len }, // the strings' offset
        .{ .at = shoff + 64 + 32, .value = std.math.maxInt(u64) }, // the strings' size
        .{ .at = shoff + 128 + 24, .value = std.math.maxInt(u64) - 4 }, // the symbols' offset
        .{ .at = shoff + 128 + 32, .value = symbols.len * 24 - 1 }, // a symbol cut short
        .{ .at = shoff + 128 + 40, .value = 3, .len = 4 }, // `sh_link` past the sections
        .{ .at = shoff + 128 + 40, .value = 0xffff_ffff, .len = 4 }, // `sh_link` at the end of `u32`
        .{ .at = symoff + 2 * 24, .value = strings.len, .len = 4 }, // a name past the strings
        .{ .at = 64 + strings.len - 1, .value = 'x', .len = 1 }, // the last name unterminated
    }) |p| {
        const bad = try a.dupe(u8, bytes);
        switch (p.len) {
            1 => bad[p.at] = @intCast(p.value),
            2 => std.mem.writeInt(u16, bad[p.at..][0..2], @intCast(p.value), .little),
            4 => std.mem.writeInt(u32, bad[p.at..][0..4], @intCast(p.value), .little),
            else => std.mem.writeInt(u64, bad[p.at..][0..8], p.value, .little),
        }
        try T.expectError(error.InvalidObject, object(a, bad));
    }
    // More sections than `e_shnum` holds: 0 there, the count in section 0's `sh_size`.
    const extended = try a.dupe(u8, bytes);
    std.mem.writeInt(u16, extended[60..62], 0, .little);
    std.mem.writeInt(u64, extended[shoff + 32 ..][0..8], 3, .little);
    try T.expectEqual(want.len, (try object(a, extended)).len);
    std.mem.writeInt(u64, extended[shoff + 32 ..][0..8], 4, .little);
    try T.expectError(error.InvalidObject, object(a, extended));
    // An object without sections has no symbols.
    const bare = try a.dupe(u8, bytes[0..64]);
    std.mem.writeInt(u64, bare[40..48], 0, .little);
    std.mem.writeInt(u16, bare[60..62], 0, .little);
    try T.expectEqual(0, (try object(a, bare)).len);
}

test machoObject {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const T = std.testing;
    // A header, a segment command of 16 bytes standing for the rest, `LC_SYMTAB`, the
    // symbols and the strings, as Clang writes an object.
    const strings = "\x00_kova_c_call_5_step\x00_used\x00_weak\x00_shared\x00ltmp0\x00_local\x00_hidden\x00_debug\x00_prebound\x00_maybe\x00";
    const Entry = struct { name: []const u8, n_type: u8, desc: u16 = 0, value: u64 = 0 };
    const entries = [_]Entry{
        .{ .name = "_kova_c_call_5_step", .n_type = 0x0f },
        .{ .name = "_used", .n_type = 0x01 },
        .{ .name = "_weak", .n_type = 0x0f, .desc = 0x80 },
        .{ .name = "_shared", .n_type = 0x01, .value = 4 },
        .{ .name = "ltmp0", .n_type = 0x0f },
        .{ .name = "_local", .n_type = 0x0e },
        .{ .name = "_hidden", .n_type = 0x1f },
        .{ .name = "_debug", .n_type = 0x24 },
        .{ .name = "_prebound", .n_type = 0x0d, .value = 0x1000 },
        .{ .name = "_maybe", .n_type = 0x01, .desc = 0x40 },
    };
    var file: std.ArrayList(u8) = .empty;
    const symoff = 32 + 16 + 24;
    const stroff = symoff + entries.len * 16;
    for ([_]u32{ std.macho.MH_MAGIC_64, 0x0100000c, 0, 1, 2, 16 + 24, 0x2000, 0, 0x99, 16, 0, 0, 0x2, 24, symoff, entries.len, stroff, strings.len }) |w|
        try file.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, w)));
    for (entries) |e| {
        const at: u32 = @intCast(std.mem.indexOf(u8, strings, e.name).?);
        try file.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u32, at)));
        try file.appendSlice(a, &.{ e.n_type, 1 });
        try file.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u16, e.desc)));
        try file.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u64, e.value)));
    }
    try file.appendSlice(a, strings);
    const bytes = file.items;
    const got = try machoObject(a, bytes);
    try T.expectEqual(7, got.len);
    const want = [_]Symbol{
        .{ .name = "kova_c_call_5_step", .kind = .strong },
        .{ .name = "used", .kind = .undefined },
        .{ .name = "weak", .kind = .weak },
        .{ .name = "shared", .kind = .common },
        .{ .name = "hidden", .kind = .strong },
        .{ .name = "prebound", .kind = .undefined },
        .{ .name = "maybe", .kind = .undefined },
    };
    for (want, got) |w, g| {
        try T.expectEqualStrings(w.name, g.name);
        try T.expectEqual(w.kind, g.kind);
    }
    // Each cut short fails without reading past it.
    for (4..bytes.len) |end| try T.expectError(error.InvalidObject, machoObject(a, bytes[0..end]));
    // A count or an offset past the end, or a load command too small.
    const Patch = struct { at: usize, value: u32 };
    for ([_]Patch{
        .{ .at = 20, .value = 16 }, // two commands in the bytes of one
        .{ .at = 20, .value = 0xffff_fff0 }, // the commands' bytes
        .{ .at = 32 + 4, .value = 4 }, // a command smaller than its own header
        .{ .at = 32 + 4, .value = 12 }, // a command not a multiple of 8 bytes
        .{ .at = 32 + 4, .value = 0xffff_fff0 }, // a command past the commands
        .{ .at = 48 + 4, .value = 16 }, // `LC_SYMTAB` smaller than its fields
        .{ .at = 48 + 8, .value = 0xffff_fff0 }, // the symbols' offset
        .{ .at = 48 + 12, .value = 0x1000_0000 }, // the symbols' count
        .{ .at = 48 + 12, .value = @intCast((bytes.len - symoff) / 16 + 1) }, // one symbol past the end
        .{ .at = 48 + 16, .value = 0xffff_fff0 }, // the strings' offset
        .{ .at = 48 + 20, .value = strings.len + 1 }, // the strings' bytes
        .{ .at = symoff, .value = strings.len }, // a name's offset
    }) |p| {
        const bad = try a.dupe(u8, bytes);
        std.mem.writeInt(u32, bad[p.at..][0..4], p.value, .little);
        try T.expectError(error.InvalidObject, machoObject(a, bad));
    }
    // An object without `LC_SYMTAB` has no symbols.
    const bare = try a.dupe(u8, bytes[0 .. 32 + 16]);
    std.mem.writeInt(u32, bare[16..20], 1, .little);
    std.mem.writeInt(u32, bare[20..24], 16, .little);
    try T.expectEqual(0, (try machoObject(a, bare)).len);
}

//! Reader for the ELF64 little-endian x86-64 and arm64 relocatable files in the pinned
//! bundles. File-format numbers and tables stop here; the binder sees Objects.
const std = @import("std");
const elf = std.elf;
const shn_xindex = 0xffff;
const image = @import("../image/image.zig");
const input = @import("static_input.zig");
const Kind = @import("x86_64/relocate.zig").Kind;
const arm64 = @import("arm64/relocate.zig");
const Allocator = std.mem.Allocator;

pub const Error = input.ReadError;
const Shdr = struct {
    name: u32,
    kind: u32,
    flags: u64,
    offset: u64,
    size: u64,
    link: u32,
    info: u32,
    alignment: u64,
    entsize: u64,
};

fn int(comptime T: type, bytes: []const u8, off: usize) T {
    return std.mem.readInt(T, bytes[off..][0..@sizeOf(T)], .little);
}

fn block(file: []const u8, off: u64, size: u64) Error![]const u8 {
    if (off > file.len or size > file.len - off) return error.InvalidObject;
    return file[@intCast(off)..][0..@intCast(size)];
}

/// The name at `off` of `table`, a string table.
pub fn string(table: []const u8, off: u32) Error![:0]const u8 {
    if (off >= table.len) return error.InvalidObject;
    const end = std.mem.indexOfScalarPos(u8, table, off, 0) orelse return error.InvalidObject;
    return table[off..end :0];
}

fn array(kind: u32, name: []const u8) Error!?input.Array {
    const result: input.Array = switch (kind) {
        14 => .{ .kind = .init },
        15 => .{ .kind = .fini },
        else => return null,
    };
    if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| if (dot != 0) {
        return .{ .kind = result.kind, .priority = std.fmt.parseInt(u16, name[dot + 1 ..], 10) catch return error.UnsupportedObject };
    };
    return result;
}

const Machine = enum(u16) { x86_64 = 62, aarch64 = 183 };

fn relocation(machine: Machine, kind: u32) error{Unsupported}!?image.Kind {
    if (machine == .aarch64) return if (try arm64.Kind.ofElf(kind)) |k| k.tag() else null;
    const k: Kind = switch (kind) {
        0 => return null, // NONE
        1 => .abs64,
        2, 4 => .rel32, // PC32, PLT32: resolved to a direct address in a static link
        10 => .abs32,
        11 => .abs32_signed,
        23, 22 => .thread_pointer32, // TPOFF32; GOTTPOFF, only the checked MOV relaxation below
        else => return error.Unsupported,
    };
    return k.tag();
}

/// `R_X86_64_GOTPCREL`, or `relocation <n>` for a number neither machine names.
fn relocationName(a: Allocator, machine: Machine, kind: u32) Allocator.Error![:0]const u8 {
    const name: ?[]const u8 = switch (machine) {
        .x86_64 => std.enums.tagName(std.elf.R_X86_64, @fromBackingInt(kind)),
        .aarch64 => std.enums.tagName(std.elf.R_AARCH64, @fromBackingInt(kind)),
    };
    if (name) |n| return std.fmt.allocPrintSentinel(a, "R_{s}_{s}", .{ if (machine == .x86_64) "X86_64" else "AARCH64", n }, 0);
    return std.fmt.allocPrintSentinel(a, "{t} relocation {d}", .{ machine, kind }, 0);
}

// Resolve an initial-exec TLS offset without a GOT: rewrite RIP-relative
// REX.W+8B /r to register REX.W+C7 /0 with a sign-extended immediate.
// Both encodings occupy seven bytes.
fn relaxTlsMov(inst: *[3]u8) Error!void {
    if ((inst[0] != 0x48 and inst[0] != 0x4c) or inst[1] != 0x8b or inst[2] & 0xc7 != 0x05) return error.UnsupportedObject;
    inst.* = .{ 0x48 | ((inst[0] >> 2) & 1), 0xc7, 0xc0 | ((inst[2] >> 3) & 7) };
}

/// A symbol table entry.
pub const Sym = struct {
    /// The offset of its name in the symbol strings.
    name: u32,
    bind: u4,
    type: u4,
    // Keep the wire tag: a resolved section index can equal SHN_ABS or SHN_COMMON.
    shndx: u16,
    section: u32,
    value: u64,
    size: u64,
};

/// What both `read` and the checks of a program's C names (`object_symbols.zig`) read of a
/// relocatable ELF64 little-endian object: its section headers and its symbol table, each
/// offset and count checked against the file. The machine is `read`'s to check.
pub const Parsed = struct {
    header: *const [64]u8,
    headers: []const Shdr,
    /// The section names' section, `e_shstrndx`.
    shstrndx: usize,
    /// The symbol table's section, null for an object without one.
    symtab: ?usize,
    symbols: []const Sym,
    strings: []const u8,
};

pub fn parse(a: Allocator, file: []const u8) Error!Parsed {
    const header = (try block(file, 0, 64))[0..64];
    if (!std.mem.eql(u8, header[0..7], "\x7fELF\x02\x01\x01") or
        int(u16, header, 16) != 1 or int(u32, header, 20) != 1 or
        int(u16, header, 52) != 64 or int(u16, header, 58) != 64) return error.InvalidObject;
    const shoff = int(u64, header, 40);
    // An object of more sections than `e_shnum` holds has 0 there and its count in the first
    // section's `sh_size`; of a section names' index past `e_shstrndx`, `SHN_XINDEX` there
    // and the index in its `sh_link`.
    const first = if (shoff == 0) null else try block(file, shoff, 64);
    const count = if (int(u16, header, 60) != 0) int(u16, header, 60) else if (first) |f| int(u64, f, 32) else 0;
    if (count > file.len / 64) return error.InvalidObject;
    const raw = try block(file, shoff, count * 64);
    const headers = try a.alloc(Shdr, @intCast(count));
    for (headers, 0..) |*h, i| {
        const b = raw[i * 64 ..][0..64];
        h.* = .{
            .name = int(u32, b, 0),
            .kind = int(u32, b, 4),
            .flags = int(u64, b, 8),
            .offset = int(u64, b, 24),
            .size = int(u64, b, 32),
            .link = int(u32, b, 40),
            .info = int(u32, b, 44),
            .alignment = int(u64, b, 48),
            .entsize = int(u64, b, 56),
        };
    }
    const shstrndx = if (int(u16, header, 62) == shn_xindex and headers.len != 0) headers[0].link else int(u16, header, 62);
    var symtab: ?usize = null;
    for (headers[@min(1, headers.len)..], 1..) |h, i| if (h.kind == 2) { // SYMTAB
        // One per object, as the ELF specification allows.
        if (symtab != null) return error.UnsupportedObject;
        symtab = i;
    };
    const sym_index = symtab orelse return .{ .header = header, .headers = headers, .shstrndx = shstrndx, .symtab = null, .symbols = &.{}, .strings = &.{} };
    const st = headers[sym_index];
    if (st.link >= headers.len or headers[st.link].kind != 3 or st.entsize != 24 or st.size % 24 != 0) return error.InvalidObject;
    const strings = try block(file, headers[st.link].offset, headers[st.link].size);
    const raw_symbols = try block(file, st.offset, st.size);
    const n = raw_symbols.len / 24;
    var extended: ?[]const u8 = null;
    for (headers[1..]) |h| {
        if (h.kind != elf.SHT_SYMTAB_SHNDX or h.link != sym_index) continue;
        if (extended != null or h.entsize != 4 or h.size != n * 4 or h.info != 0) return error.InvalidObject;
        extended = try block(file, h.offset, h.size);
    }
    const symbols = try a.alloc(Sym, n);
    for (symbols, 0..) |*sym, i| {
        const b = raw_symbols[i * 24 ..][0..24];
        const shndx = int(u16, b, 6);
        const index = if (extended) |words| int(u32, words, i * 4) else 0;
        if (shndx == shn_xindex) {
            if (index < elf.SHN_LORESERVE or index >= count) return error.InvalidObject;
        } else if (index != 0) return error.InvalidObject;
        sym.* = .{
            .name = int(u32, b, 0),
            .bind = @intCast(b[4] >> 4),
            .type = @truncate(b[4]),
            .shndx = shndx,
            .section = if (shndx < elf.SHN_LORESERVE) shndx else index,
            .value = int(u64, b, 8),
            .size = int(u64, b, 16),
        };
    }
    return .{ .header = header, .headers = headers, .shstrndx = shstrndx, .symtab = symtab, .symbols = symbols, .strings = strings };
}

/// Sections borrow file bytes; records are allocated in the link arena.
pub fn read(a: Allocator, file: []const u8) Error!input.Object {
    const parsed = try parse(a, file);
    const header = parsed.header;
    const machine = std.enums.fromInt(Machine, int(u16, header, 18)) orelse return error.InvalidObject;
    const headers = parsed.headers;
    const count = headers.len;
    const shstr = parsed.shstrndx;
    if (count == 0 or shstr == 0 or shstr >= count) return error.UnsupportedObject;
    if (headers[shstr].kind != 3) return error.InvalidObject;
    const shnames = try block(file, headers[shstr].offset, headers[shstr].size);
    const sections_by_index = try a.alloc(?usize, count);
    @memset(sections_by_index, null);
    var sections: std.ArrayList(image.Section) = .empty;
    var metadata: std.ArrayList(input.Section) = .empty;
    for (headers[1..], 1..) |h, i| {
        if (h.flags & 2 == 0) continue; // SHF_ALLOC
        switch (h.kind) {
            1, 8, 14, 15 => {}, // PROGBITS, NOBITS, arrays
            0x70000001 => if (machine != .x86_64) return error.UnsupportedObject, // X86_64_UNWIND
            else => return error.UnsupportedObject,
        }
        const w = h.flags & 1 != 0;
        const x = h.flags & 4 != 0;
        const tls = h.flags & 0x400 != 0;
        if ((w and x) or (tls and !w) or h.flags & 0x800 != 0) return error.UnsupportedObject;
        const alignment = std.math.cast(usize, @max(h.alignment, 1)) orelse return error.InvalidObject;
        if (!std.math.isPowerOfTwo(alignment)) return error.InvalidObject;
        sections_by_index[i] = sections.items.len;
        try sections.append(a, .{
            .permissions = if (x) .code else if (w) .writable else .read_only,
            .alignment = .fromByteUnits(alignment),
            .bytes = if (h.kind == 8) &.{} else try block(file, h.offset, h.size),
            .zero_fill = if (h.kind == 8) std.math.cast(usize, h.size) orelse return error.InvalidObject else 0,
            .storage = if (tls) .thread_local else .ordinary,
        });
        const ordered = try array(h.kind, try string(shnames, h.name));
        if (ordered != null and (!w or tls or h.size % 8 != 0)) return error.InvalidObject;
        const strings = h.kind == 1 and h.flags & 0x30 == 0x30; // SHF_MERGE | SHF_STRINGS
        try metadata.append(a, .{ .array = ordered, .string_unit = if (strings) std.math.cast(usize, h.entsize) else null });
    }
    const sym_index = parsed.symtab orelse return error.InvalidObject;
    const strings = parsed.strings;
    const symbols = try a.alloc(image.Symbol, parsed.symbols.len);
    const properties = try a.alloc(input.Symbol, symbols.len);
    for (symbols, properties, parsed.symbols, 0..) |*sym, *prop, s, i| {
        const name = input.cName(try string(strings, s.name));
        const bind = s.bind;
        const typ = s.type;
        const sh = s.shndx;
        if (bind > 2 or typ == 10 or sh == 0xfff2) return error.UnsupportedObject; // IFUNC, COMMON
        const value = std.math.cast(usize, s.value) orelse return error.InvalidObject;
        const size = std.math.cast(usize, s.size) orelse return error.InvalidObject;
        sym.* = .{ .storage = if (typ == 6) .thread_local else .ordinary, .linkage = .{ .imported = name } };
        const debug_kind: ?@FieldType(input.Symbol.Debug, "kind") = switch (typ) {
            0 => .unspecified,
            1 => .object,
            2 => .function,
            6 => .tls,
            else => null,
        };
        prop.* = .{
            .weak = bind == 2,
            .debug = if (name.spelling.len == 0 or debug_kind == null) null else .{ .name = name.spelling, .kind = debug_kind.? },
        };
        switch (sh) {
            0 => { // UNDEF
                if (bind == 0 and i != 0) return error.InvalidObject;
                if (i == 0) prop.value = .{ .absolute = 0 };
            },
            0xfff1 => prop.value = .{ .absolute = value }, // ABS
            else => {
                if (s.section == 0 or s.section >= count) return error.InvalidObject;
                if (sections_by_index[s.section]) |index| {
                    const r: image.Range = .{ .section = index, .offset = value, .size = size };
                    sym.storage = sections.items[index].storage; // includes local section symbols for TLS
                    sym.linkage = if (bind == 0) .{ .local = r } else .{ .global = .{ .name = name, .range = r } };
                } else prop.value = .omitted;
            },
        }
        // Local non-section symbols have no linker-namespace name.
        if (bind == 0 and sym.linkage == .imported) sym.linkage.imported = input.cName("");
    }
    const rewritten = try a.alloc(?[]u8, sections.items.len);
    @memset(rewritten, null);
    var fixups: std.ArrayList(image.Fixup) = .empty;
    var groups: std.ArrayList([]const u8) = .empty;
    var refused: ?[:0]const u8 = null;
    for (headers) |h| switch (h.kind) {
        4, 9 => { // RELA or REL; ignore non-allocated targets, including debug relocations
            if (h.info >= count) return error.InvalidObject;
            const dest = sections_by_index[h.info] orelse continue;
            if (h.kind == 9) return error.UnsupportedObject;
            if (h.link != sym_index or h.entsize != 24 or h.size % 24 != 0) return error.InvalidObject;
            const entries = try block(file, h.offset, h.size);
            var off: usize = 0;
            while (off < entries.len) : (off += 24) {
                const r = entries[off..][0..24];
                const typ = int(u32, r, 8);
                const kind = relocation(machine, typ) catch {
                    // Refused when the object is linked, by name.
                    if (refused == null) refused = try relocationName(a, machine, typ);
                    continue;
                } orelse continue;
                const sym = int(u32, r, 12);
                if (sym >= symbols.len) return error.InvalidObject;
                const offset = std.math.cast(usize, int(u64, r, 0)) orelse return error.InvalidObject;
                const dst = sections.items[dest];
                const width = (if (machine == .x86_64) @import("x86_64/relocate.zig").fileWidth(kind) else arm64.fileWidth(kind)).?;
                const size = std.math.add(usize, dst.bytes.len, dst.zero_fill) catch return error.InvalidObject;
                if (offset > size or width > size - offset) return error.InvalidObject;
                var addend = int(i64, r, 16);
                // An instruction that reads a GOT slot computes its address instead: no GOT.
                const rewrite: ?struct { start: usize, len: usize } = switch (machine) {
                    .x86_64 => if (typ == 22) .{ .start = 3, .len = 3 } else null, // GOTTPOFF
                    .aarch64 => if (typ == @backingInt(std.elf.R_AARCH64.LD64_GOT_LO12_NC)) .{ .start = 0, .len = 4 } else null,
                };
                if (rewrite) |at| {
                    if (dst.permissions != .code or offset < at.start or offset - at.start + at.len > dst.bytes.len) return error.UnsupportedObject;
                    const mutable = rewritten[dest] orelse try a.dupe(u8, dst.bytes);
                    const inst = mutable[offset - at.start ..][0..at.len];
                    switch (machine) {
                        .x86_64 => {
                            if (addend != -4) return error.UnsupportedObject;
                            try relaxTlsMov(inst[0..3]);
                            addend = 0;
                        },
                        .aarch64 => std.mem.writeInt(u32, inst[0..4], arm64.relaxGotLoad(std.mem.readInt(u32, inst[0..4], .little)) orelse
                            return error.UnsupportedObject, .little),
                    }
                    rewritten[dest] = mutable;
                    sections.items[dest].bytes = mutable;
                }
                try fixups.append(a, .{ .section = dest, .symbol = sym, .offset = offset, .kind = kind, .addend = addend });
            }
        },
        17 => { // GROUP
            if (h.link != sym_index or h.info >= symbols.len or h.entsize != 4 or h.size < 8 or h.size % 4 != 0) return error.InvalidObject;
            const entries = try block(file, h.offset, h.size);
            if (int(u32, entries, 0) != 1) return error.UnsupportedObject; // GRP_COMDAT
            const signature = try string(strings, parsed.symbols[h.info].name);
            if (signature.len == 0) return error.InvalidObject;
            const group = groups.items.len;
            try groups.append(a, signature);
            var off: usize = 4;
            while (off < entries.len) : (off += 4) {
                const index = int(u32, entries, off);
                if (index == 0 or index >= count or headers[index].flags & 0x200 == 0) return error.InvalidObject;
                const section = sections_by_index[index] orelse continue;
                if (metadata.items[section].group != null) return error.InvalidObject;
                metadata.items[section].group = group;
            }
        },
        else => {},
    };
    return .{
        .fragment = .{ .sections = sections.items, .symbols = symbols, .fixups = fixups.items },
        .sections = metadata.items,
        .symbols = properties,
        .groups = groups.items,
        .refused = refused,
    };
}

fn put(comptime T: type, dst: []u8, offset: usize, v: T) void {
    std.mem.writeInt(T, dst[offset..][0..@sizeOf(T)], v, .little);
}

fn fixture() [1024]u8 {
    var bytes: [1024]u8 = @splat(0);
    @memcpy(bytes[0..7], "\x7fELF\x02\x01\x01");
    put(u16, &bytes, 16, 1);
    put(u16, &bytes, 18, 62);
    put(u32, &bytes, 20, 1);
    put(u64, &bytes, 40, 64);
    put(u16, &bytes, 52, 64);
    put(u16, &bytes, 58, 64);
    put(u16, &bytes, 60, 9);
    put(u16, &bytes, 62, 1);
    const shnames = "\x00.init_array.00500\x00";
    @memcpy(bytes[640..][0..shnames.len], shnames);
    @memcpy(bytes[672..682], "\x00foo\x00weak\x00");
    const entries = [_][8]u32{
        // name, type, flags, offset, size, link, info, alignment
        .{ 0, 3, 0, 640, shnames.len, 0, 0, 1 }, // section strings
        .{ 0, 3, 0, 672, 10, 0, 0, 1 }, // symbol strings
        .{ 0, 1, 0x206, 688, 32, 0, 0, 16 }, // code in COMDAT
        .{ 0, 8, 0x403, 0, 32, 0, 0, 8 }, // .tbss
        .{ 1, 14, 3, 728, 8, 0, 0, 8 },
        .{ 0, 2, 0, 736, 96, 2, 2, 8 },
        .{ 0, 4, 0x200, 832, 144, 6, 3, 8 },
        .{ 0, 17, 0, 976, 12, 6, 2, 4 },
    };
    for (entries, 2..) |v, i| {
        const sh = bytes[i * 64 ..][0..64];
        put(u32, sh, 0, v[0]);
        put(u32, sh, 4, v[1]);
        put(u64, sh, 8, v[2]);
        put(u64, sh, 24, v[3]);
        put(u64, sh, 32, v[4]);
        put(u32, sh, 40, v[5]);
        put(u32, sh, 44, v[6]);
        put(u64, sh, 48, v[7]);
        put(u64, sh, 56, switch (v[1]) {
            2, 4 => 24,
            17 => 4,
            else => 0,
        });
    }
    bytes[688] = 0xcc;
    bytes[760 + 4] = 6; // local TLS symbol in .tbss
    put(u16, &bytes, 760 + 6, 4);
    put(u64, &bytes, 760 + 8, 8);
    put(u32, &bytes, 784, 1);
    bytes[784 + 4] = 0x12; // global function in code
    put(u16, &bytes, 784 + 6, 3);
    put(u64, &bytes, 784 + 16, 32);
    put(u32, &bytes, 808, 5);
    bytes[808 + 4] = 0x20; // undefined weak
    for ([_]u32{ 1, 2, 4, 10, 11, 23 }, [_]u32{ 2, 2, 2, 2, 3, 1 }, 0..) |kind, sym, i| {
        const r = bytes[832 + i * 24 ..][0..24];
        put(u64, r, 0, i * 4 + if (i == 0) @as(u64, 0) else 4);
        put(u32, r, 8, kind);
        put(u32, r, 12, sym);
        put(i64, r, 16, -4);
    }
    put(u32, &bytes, 976, 1);
    put(u32, &bytes, 980, 3);
    put(u32, &bytes, 984, 7);
    return bytes;
}

test "ET_REL bytes map to neutral sections, symbols and all six bundle relocations" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const bytes = fixture();
    const obj = try read(arena.allocator(), &bytes);
    const f = obj.fragment;
    try t.expectEqual(3, f.sections.len);
    try t.expectEqual(.code, f.sections[0].permissions);
    try t.expectEqual(0xcc, f.sections[0].bytes[0]);
    try t.expectEqual(16, f.sections[0].alignment.toByteUnits());
    try t.expectEqual(.thread_local, f.sections[1].storage);
    try t.expectEqual(0, f.sections[1].bytes.len);
    try t.expectEqual(32, f.sections[1].zero_fill);
    try t.expectEqual(500, obj.sections[2].array.?.priority.?);
    try t.expectEqual(0, obj.sections[0].group.?);
    try t.expectEqualStrings("foo", obj.groups[0]);
    try t.expectEqual(8, f.symbols[1].linkage.local.offset);
    try t.expectEqual(.thread_local, f.symbols[1].storage);
    try t.expectEqualStrings("foo", f.symbols[2].linkage.global.name.spelling);
    try t.expectEqualStrings("weak", f.symbols[3].linkage.imported.spelling);
    try t.expect(obj.symbols[3].weak);
    try t.expectEqual(6, f.fixups.len);
    for (f.fixups, [_]Kind{ .abs64, .rel32, .rel32, .abs32, .abs32_signed, .thread_pointer32 }, 0..) |r, kind, i| {
        try t.expectEqual(kind.tag(), r.kind);
        try t.expectEqual(-4, r.addend);
        try t.expectEqual(if (i == 0) 0 else i * 4 + 4, r.offset);
    }
}

test "ET_REL rejects truncated sections, unsupported relocations and out-of-range fields" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = fixture();
    try t.expectError(error.InvalidObject, read(a, bytes[0..975]));
    put(u32, &bytes, 840, 9); // GOTPCREL
    try t.expectEqualStrings("R_X86_64_GOTPCREL", (try read(a, &bytes)).refused.?);
    put(u32, &bytes, 840, 1);
    put(u64, &bytes, 832, 25);
    try t.expectError(error.InvalidObject, read(a, &bytes));
}

test "arm64 ET_REL relocations map to arm64 kinds, a GOT load to an address, an unknown one by name" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes = fixture();
    put(u16, &bytes, 18, 183);
    put(u32, &bytes, 688 + 12, 0xf9400043); // ldr x3, [x2, :got_lo12:foo]
    const R = std.elf.R_AARCH64;
    for ([_]R{ .ABS64, .CALL26, .LD64_GOT_LO12_NC, .ADR_GOT_PAGE, .TLSLE_ADD_TPREL_LO12_NC, .TLSLE_ADD_TPREL_HI12 }, 0..) |r, i| put(u32, &bytes, 832 + i * 24 + 8, @backingInt(r));
    const obj = try read(a, &bytes);
    const K = arm64.Kind;
    for (obj.fragment.fixups, [_]K{ .abs64, .call26, .add_abs_lo12_nc, .adr_prel_pg_hi21, .tlsle_add_tprel_lo12_nc, .tlsle_add_tprel_hi12 }) |r, kind| try t.expectEqual(kind.tag(), r.kind);
    try t.expectEqual(0x91000043, std.mem.readInt(u32, obj.fragment.sections[0].bytes[12..16], .little));
    try t.expectEqual(null, obj.refused);
    put(u32, &bytes, 832 + 8, @backingInt(R.TLSDESC_CALL));
    try t.expectEqualStrings("R_AARCH64_TLSDESC_CALL", (try read(a, &bytes)).refused.?);
    put(u32, &bytes, 832 + 8, 0xfffe);
    try t.expectEqualStrings("aarch64 relocation 65534", (try read(a, &bytes)).refused.?);
    put(u32, &bytes, 832 + 8, @backingInt(R.ABS64));
    put(u32, &bytes, 688 + 12, 0xb9400043); // a 32-bit load can't hold an address
    try t.expectError(error.UnsupportedObject, read(a, &bytes));
}

test "stand-in GOTTPOFF MOV relaxes to the same signed TPOFF32 field" {
    const t = std.testing;
    var insn = [3]u8{ 0x4c, 0x8b, 0x1d }; // mov r11, [rip+disp32]
    try relaxTlsMov(&insn);
    try t.expectEqualSlices(u8, &.{ 0x49, 0xc7, 0xc3 }, &insn);
    try t.expectError(error.UnsupportedObject, relaxTlsMov(&insn));
    for ([_][3]u8{
        .{ 0x4c, 0x03, 0x1d }, // add r11, [rip+disp32] must not become a mov
        .{ 0x44, 0x8b, 0x1d }, // 32-bit MOV
        .{ 0x48, 0x8b, 0x1c }, // SIB, not RIP-relative
    }) |bad| {
        insn = bad;
        try t.expectError(error.UnsupportedObject, relaxTlsMov(&insn));
        try t.expectEqual(bad, insn);
    }
    try t.expectEqual(null, (try array(14, ".init_array")).?.priority);
    try t.expectEqual(65535, (try array(15, ".fini_array.65535")).?.priority.?);
}
